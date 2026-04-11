#!/usr/bin/env bash
set -euo pipefail

NAMESPACE="redpanda"

rpk_exec() {
  local pod
  pod=$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda \
    --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
  kubectl exec "$pod" -n "$NAMESPACE" -c redpanda -- rpk "$@"
}

echo "=== Cluster Health ==="
rpk_exec cluster health
echo ""

echo "=== Cluster Info ==="
rpk_exec cluster info
echo ""

echo "=== NodePool Status ==="
kubectl get nodepools -n "$NAMESPACE"
echo ""

echo "=== Pod Placement ==="
kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda -o wide
echo ""

echo "=== Node Pool Verification ==="
echo "Checking which pool each Redpanda pod is on..."
all_on_pool2=true
for pod in $(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda -o jsonpath='{.items[*].metadata.name}'); do
  node=$(kubectl get pod "$pod" -n "$NAMESPACE" -o jsonpath='{.spec.nodeName}')
  pool=$(kubectl get node "$node" -o jsonpath='{.metadata.labels.nodetype}' 2>/dev/null || echo "unknown")
  k8s_version=$(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.kubeletVersion}')
  echo "  $pod -> $node (pool: $pool, K8s: $k8s_version)"
  if [ "$pool" != "redpanda-pool2" ]; then
    all_on_pool2=false
  fi
done

echo ""
if $all_on_pool2; then
  echo "All brokers are on the new node pool."
else
  echo "WARNING: Not all brokers are on the new pool yet."
fi

echo ""
echo "=== Data Integrity ==="
echo "Consuming test messages (expecting 100)..."
count=$(rpk_exec topic consume test-topic -f '%v\n' -n 100 2>/dev/null | wc -l)
echo "Messages consumed: $count"
if [ "$count" -ge 100 ]; then
  echo "Data integrity verified."
else
  echo "WARNING: Expected 100 messages, got $count"
fi
