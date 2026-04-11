#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
NAMESPACE="redpanda"

echo "=== Step 1: Provision GKE cluster ==="
cd "$PROJECT_DIR/terraform"
terraform init -input=false
terraform apply -auto-approve
eval "$(terraform output -raw get_credentials_command)"
cd "$PROJECT_DIR"

echo ""
echo "=== Step 2: Verify node pools ==="
echo "Pool 1 (K8s v1.31):"
kubectl get nodes -l nodetype=redpanda-pool1 -o wide
echo ""
echo "Pool 2 (K8s v1.32):"
kubectl get nodes -l nodetype=redpanda-pool2 -o wide

echo ""
echo "=== Step 3: Install cert-manager ==="
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/latest/download/cert-manager.yaml
echo "Waiting for cert-manager..."
kubectl wait --for=condition=Available deployment/cert-manager -n cert-manager --timeout=300s
kubectl wait --for=condition=Available deployment/cert-manager-webhook -n cert-manager --timeout=300s
kubectl wait --for=condition=Available deployment/cert-manager-cainjector -n cert-manager --timeout=300s

echo ""
echo "=== Step 4: Install Redpanda operator (with NodePool support) ==="
helm repo add redpanda https://charts.redpanda.com 2>/dev/null || true
helm repo update redpanda
kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
helm install redpanda-operator redpanda/operator \
  --version 26.1.2 \
  --namespace "$NAMESPACE" \
  --values "$PROJECT_DIR/k8s/operator-values.yaml" \
  --wait --timeout 5m

echo ""
echo "=== Step 5: Deploy Redpanda cluster ==="
kubectl apply -f "$PROJECT_DIR/k8s/redpanda-cr.yaml"
sleep 5

echo ""
echo "=== Step 6: Deploy pool1 NodePool (3 brokers on pool 1) ==="
kubectl apply -f "$PROJECT_DIR/k8s/nodepool-pool1.yaml"

echo "Waiting for NodePool to be bound..."
until kubectl get nodepool pool1 -n "$NAMESPACE" -o jsonpath='{.status.conditions[?(@.type=="Bound")].status}' 2>/dev/null | grep -q "True"; do
  sleep 5
  echo "  Waiting for pool1 to bind to cluster..."
done

echo "Waiting for pods to be created..."
until kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda 2>/dev/null | grep -c "Running" | grep -q "3"; do
  sleep 10
  echo "  Waiting for 3 running pods..."
  kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda 2>/dev/null || true
done

echo "Waiting for all pods to be ready..."
kubectl wait --for=condition=Ready pods -l app.kubernetes.io/name=redpanda -n "$NAMESPACE" --timeout=600s

echo ""
echo "=== Step 7: Create test data ==="
# Find a running pod
rpk_pod=$(kubectl get pods -n "$NAMESPACE" -l app.kubernetes.io/name=redpanda \
  --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
kubectl exec "$rpk_pod" -n "$NAMESPACE" -c redpanda -- rpk topic create test-topic -p 6 -r 3
echo "Producing test messages..."
for i in $(seq 1 100); do
  echo "message-$i"
done | kubectl exec -i "$rpk_pod" -n "$NAMESPACE" -c redpanda -- rpk topic produce test-topic

echo ""
echo "=== Step 8: Verify cluster health ==="
echo "Waiting for cluster to be fully healthy..."
until kubectl exec "$rpk_pod" -n "$NAMESPACE" -c redpanda -- rpk cluster health 2>/dev/null | grep -q "Healthy:.*true"; do
  sleep 5
done
kubectl exec "$rpk_pod" -n "$NAMESPACE" -c redpanda -- rpk cluster health
kubectl exec "$rpk_pod" -n "$NAMESPACE" -c redpanda -- rpk cluster info

echo ""
echo "=== Step 9: Verify NodePool status ==="
kubectl get nodepools -n "$NAMESPACE"

echo ""
echo "=== Setup complete ==="
echo "Redpanda cluster running on pool 1 (K8s v1.31) via NodePool CR."
echo "Run scripts/migrate.sh to begin the node pool migration."
