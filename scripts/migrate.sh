#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
NAMESPACE="redpanda"

rpk_exec() {
  # Find a running, ready redpanda pod to exec into
  local pod
  for candidate in redpanda-0 redpanda-1 redpanda-2; do
    if kubectl get pod "$candidate" -n "$NAMESPACE" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q "True"; then
      pod="$candidate"
      break
    fi
  done
  if [ -z "${pod:-}" ]; then
    echo "ERROR: No ready Redpanda pod found" >&2
    return 1
  fi
  kubectl exec "$pod" -n "$NAMESPACE" -c redpanda -- rpk "$@"
}

verify_health() {
  echo ""
  echo "  --- Cluster Health ---"
  rpk_exec cluster health || true
  echo ""
  echo "  --- Pod Placement ---"
  kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda -o wide
  echo ""
}

wait_for_healthy() {
  echo "  Waiting for cluster to become healthy..."
  until rpk_exec cluster health 2>/dev/null | grep -q "Healthy:.*true"; do
    sleep 10
    echo "  Still waiting for health..."
  done
  echo "  Cluster healthy."
}

echo "============================================="
echo " Redpanda Node Pool Migration (Strategy B)"
echo " Networked PersistentVolumes"
echo "============================================="
echo ""

echo "=== Step 1: Verify current cluster health ==="
rpk_exec cluster health
rpk_exec cluster info
echo ""
echo "Current pod placement:"
kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda -o wide
echo ""

echo "=== Step 2: Verify PDB allows rolling one pod at a time ==="
kubectl get pdb -n "$NAMESPACE"
echo ""

echo "=== Step 3: Freeze operator and update StatefulSet ==="

echo "Freezing operator reconciliation first..."
kubectl annotate redpanda redpanda -n "$NAMESPACE" cluster.redpanda.com/managed="false" --overwrite
sleep 5

echo "Patching StatefulSet directly: OnDelete + pool 2 nodeSelector + pool 2 toleration..."
kubectl patch statefulset redpanda -n "$NAMESPACE" --type='json' -p='[
  {"op": "replace", "path": "/spec/updateStrategy/type", "value": "OnDelete"},
  {"op": "replace", "path": "/spec/template/spec/nodeSelector", "value": {"nodetype": "redpanda-pool2"}},
  {"op": "replace", "path": "/spec/template/spec/tolerations", "value": [
    {"key": "redpanda-pool2", "operator": "Equal", "value": "true", "effect": "NoSchedule"},
    {"key": "node.kubernetes.io/not-ready", "operator": "Exists", "effect": "NoExecute", "tolerationSeconds": 300},
    {"key": "node.kubernetes.io/unreachable", "operator": "Exists", "effect": "NoExecute", "tolerationSeconds": 300}
  ]}
]'

echo "Operator frozen. StatefulSet updated. Existing pods remain on pool 1."
echo ""
echo "Confirming pods are still on pool 1:"
kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda -o wide
echo ""
echo "StatefulSet nodeSelector:"
kubectl get statefulset redpanda -n "$NAMESPACE" -o jsonpath='{.spec.template.spec.nodeSelector}'
echo ""
echo ""

echo "=== Step 4: Migrate brokers one at a time ==="
echo ""

pool1_nodes=$(kubectl get nodes -l nodetype=redpanda-pool1 -o jsonpath='{.items[*].metadata.name}')

for node in $pool1_nodes; do
  pod_on_node=$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda \
    --field-selector=spec.nodeName="$node",status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)

  if [ -z "$pod_on_node" ]; then
    echo "--- No running Redpanda pod on $node, skipping ---"
    continue
  fi

  # Get broker ID from admin API
  broker_id=$(kubectl exec "$pod_on_node" -n "$NAMESPACE" -c redpanda -- \
    rpk redpanda admin brokers list 2>/dev/null | \
    grep "$pod_on_node" | awk '{print $1}')

  echo "--- Migrating $pod_on_node (broker $broker_id) on $node ---"

  echo "  Enabling maintenance mode on broker $broker_id..."
  rpk_exec cluster maintenance enable "$broker_id"

  echo "  Waiting for leadership to drain off broker $broker_id..."
  while true; do
    maint_output=$(rpk_exec cluster maintenance status 2>/dev/null || true)
    broker_line=$(echo "$maint_output" | grep -E "^\s*$broker_id\s" || true)
    finished=$(echo "$broker_line" | awk '{print $3}')
    eligible=$(echo "$broker_line" | awk '{print $6}')
    if [ "$finished" = "true" ] && [ "$eligible" = "0" ]; then
      echo "  Leadership drained (finished=$finished, eligible=$eligible)."
      break
    fi
    sleep 5
    echo "  Still draining leadership (finished=$finished, eligible=$eligible)..."
  done

  echo "  Cordoning node $node..."
  kubectl cordon "$node"

  echo "  Draining node (evicting pods)..."
  kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --force --timeout=120s

  echo "  Waiting for $pod_on_node to be rescheduled on pool 2..."
  kubectl wait --for=condition=Ready pod/"$pod_on_node" -n "$NAMESPACE" --timeout=300s

  new_node=$(kubectl get pod "$pod_on_node" -n "$NAMESPACE" -o jsonpath='{.spec.nodeName}')
  new_pool=$(kubectl get node "$new_node" -o jsonpath='{.metadata.labels.nodetype}')
  echo "  $pod_on_node now running on $new_node ($new_pool)"

  wait_for_healthy
  verify_health
done

echo "=== Step 5: Finalize — unfreeze operator, apply final CR ==="
kubectl annotate redpanda redpanda -n "$NAMESPACE" cluster.redpanda.com/managed- --overwrite 2>/dev/null || true
kubectl apply -f "$PROJECT_DIR/k8s/redpanda-cr-migrated.yaml"

echo "Waiting for cluster to stabilize..."
sleep 10
kubectl wait --for=condition=Ready pod/redpanda-0 -n "$NAMESPACE" --timeout=300s
kubectl wait --for=condition=Ready pod/redpanda-1 -n "$NAMESPACE" --timeout=300s
kubectl wait --for=condition=Ready pod/redpanda-2 -n "$NAMESPACE" --timeout=300s

wait_for_healthy

echo ""
echo "=== Migration complete ==="
verify_health
echo "Run scripts/verify.sh to confirm data integrity."
