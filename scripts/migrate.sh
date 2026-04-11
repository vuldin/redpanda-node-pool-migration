#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
NAMESPACE="redpanda"

rpk_exec() {
  local pod
  pod=$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  if [ -z "$pod" ]; then
    echo "ERROR: No running Redpanda pod found" >&2
    return 1
  fi
  kubectl exec "$pod" -n "$NAMESPACE" -c redpanda -- rpk "$@"
}

echo "============================================="
echo " Redpanda Node Pool Migration (NodePool CR)"
echo "============================================="
echo ""

echo "=== Step 1: Verify current cluster health ==="
rpk_exec cluster health
rpk_exec cluster info
echo ""
echo "Current NodePool status:"
kubectl get nodepools -n "$NAMESPACE"
echo ""
echo "Current pod placement:"
kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda -o wide
echo ""

echo "=== Step 2: Create pool2 NodePool (3 new brokers on pool 2) ==="
echo ""
echo "  IMPORTANT: This adds 3 new brokers to the cluster."
echo "  The cluster will temporarily run 6 brokers while data"
echo "  replicates to the new nodes."
echo ""
kubectl apply -f "$PROJECT_DIR/k8s/nodepool-pool2.yaml"

echo "Waiting for pool2 NodePool to be bound..."
until kubectl get nodepool pool2 -n "$NAMESPACE" -o jsonpath='{.status.conditions[?(@.type=="Bound")].status}' 2>/dev/null | grep -q "True"; do
  sleep 5
  echo "  Waiting for pool2 to bind..."
done
echo "  pool2 bound to cluster."

echo ""
echo "Waiting for pool2 brokers to come online..."
until kubectl get nodepool pool2 -n "$NAMESPACE" -o jsonpath='{.status.readyReplicas}' 2>/dev/null | grep -q "3"; do
  sleep 10
  echo "  pool2 ready replicas: $(kubectl get nodepool pool2 -n "$NAMESPACE" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo '0')/3"
done
echo "  pool2 fully deployed (3/3 ready)."

echo ""
echo "=== Step 3: Verify expanded cluster (6 brokers) ==="
echo "Waiting for cluster health with 6 brokers..."
until rpk_exec cluster health 2>/dev/null | grep -q "Healthy:.*true"; do
  sleep 10
  echo "  Waiting for healthy state..."
done
rpk_exec cluster health
rpk_exec cluster info
echo ""
echo "NodePool status:"
kubectl get nodepools -n "$NAMESPACE"
echo ""
echo "All pods:"
kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda -o wide
echo ""

echo "=== Step 4: Scale down pool1 (decommission old brokers) ==="
echo ""
echo "  WARNING: Do NOT proceed unless pool2 is fully stable."
echo "  The operator will decommission pool1 brokers, moving"
echo "  partition data to pool2 brokers before removing them."
echo ""
kubectl patch nodepool pool1 -n "$NAMESPACE" --type merge -p '{"spec":{"replicas":0}}'
echo "  pool1 scaled to 0 replicas. Decommissioning in progress..."

echo ""
echo "Waiting for pool1 brokers to be decommissioned..."
while true; do
  pool1_replicas=$(kubectl get nodepool pool1 -n "$NAMESPACE" -o jsonpath='{.status.replicas}' 2>/dev/null || echo "unknown")
  condemned=$(kubectl get nodepool pool1 -n "$NAMESPACE" -o jsonpath='{.status.condemnedReplicas}' 2>/dev/null || echo "0")
  deployed_status=$(kubectl get nodepool pool1 -n "$NAMESPACE" -o jsonpath='{.status.conditions[?(@.type=="Deployed")].status}' 2>/dev/null || echo "unknown")

  if [ "$pool1_replicas" = "0" ] || [ "$pool1_replicas" = "" ]; then
    echo "  pool1 decommissioning complete (replicas: 0)."
    break
  fi
  echo "  pool1 replicas: $pool1_replicas, condemned: $condemned, deployed: $deployed_status"
  sleep 15
done

echo ""
echo "=== Step 5: Verify final cluster state (3 brokers on pool 2) ==="
echo "Waiting for cluster health..."
until rpk_exec cluster health 2>/dev/null | grep -q "Healthy:.*true"; do
  sleep 10
  echo "  Waiting for healthy state..."
done
rpk_exec cluster health
rpk_exec cluster info
echo ""

echo "=== Step 6: Clean up pool1 NodePool ==="
kubectl delete nodepool pool1 -n "$NAMESPACE"
echo "  pool1 NodePool deleted."

echo ""
echo "Final NodePool status:"
kubectl get nodepools -n "$NAMESPACE"
echo ""
echo "Final pod placement:"
kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda -o wide

echo ""
echo "=== Migration complete ==="
echo "All brokers are now on pool 2 via NodePool CR."
echo "Run scripts/verify.sh to confirm data integrity."
