# Redpanda node pool migration on Kubernetes

A demo showing how to migrate a Redpanda cluster from one Kubernetes node pool to another with zero downtime. This runs on GKE with pd-ssd PersistentDisks, but the same procedure applies to EKS (EBS) or AKS (Azure Disk).

## Two approaches

This repo contains two approaches to node pool migration. Choose based on your environment:

| | NodePool CR (default branch) | PV-follow ([`pv-follow-approach`](https://github.com/vuldin/redpanda-node-pool-migration/tree/pv-follow-approach)) |
|---|---|---|
| **How it works** | Creates new brokers on the target pool, replicates data, then decommissions old brokers (blue/green) | Moves existing brokers to the target pool by reattaching their PersistentVolumes |
| **Operator involvement** | Fully managed — no manual intervention | Must freeze operator, patch StatefulSet, manually drain nodes |
| **Maintenance mode** | Handled automatically during decommission | Manual per-broker before each drain |
| **Broker identity** | New broker IDs | Same broker IDs preserved |
| **Temporary resources** | 2x brokers during migration | Same broker count throughout |
| **Data movement** | Internal replication (time proportional to data volume) | PV detach/reattach (near-instant, no data copying) |
| **Storage requirement** | Any (local or networked PVs) | Networked PVs only (PDs, EBS, Azure Disk) |
| **Best for** | Production environments where operator automation and simplicity matter | Resource-constrained environments or when data volume makes replication impractical |

To use the PV-follow approach, check out the [`pv-follow-approach`](https://github.com/vuldin/redpanda-node-pool-migration/tree/pv-follow-approach) tag.

---

## NodePool CR approach

> **Experimental feature.** The NodePool CR requires the `--enable-v2-nodepools` operator flag and experimental CRDs. It is not yet documented by Redpanda. The API may change in future releases.

This is the same mechanism Redpanda Cloud uses for tier and node pool migrations. The NodePool CR gives each pool its own StatefulSet and lets the operator manage the full lifecycle: scaling up new brokers, replicating data, and decommissioning old brokers. No manual operator freezing, StatefulSet patching, or maintenance mode commands.

## How it works

Each `NodePool` CR references a Redpanda cluster and controls a separate StatefulSet. Migration is a blue/green operation:

1. **Create a new NodePool** targeting pool 2 nodes — new brokers join the cluster
2. **Wait for the new pool to stabilize** — data replicates to the new brokers
3. **Scale the old NodePool to 0** — the operator decommissions the old brokers, draining partitions before removal
4. **Delete the old NodePool CR** — cleanup

> **CRITICAL: Never scale down the old pool before the new pool is fully stable.** If you remove old brokers before new ones are ready and data has replicated, you will lose data or wipe your cluster. Always verify cluster health and that all new brokers are ready before proceeding.

```
Phase 1: Initial               Phase 2: Expanded              Phase 3: Migrated

Pool 1 (K8s v1.31)             Pool 1          Pool 2         Pool 2 (K8s v1.32)
┌─────────────────┐            ┌──────┐  ┌──────────────┐     ┌─────────────────┐
│ broker 0        │            │ br 0 │  │ br 3         │     │ broker 3        │
│ broker 1        │   ──────>  │ br 1 │  │ br 4         │ ──> │ broker 4        │
│ broker 2        │            │ br 2 │  │ br 5         │     │ broker 5        │
└─────────────────┘            └──────┘  └──────────────┘     └─────────────────┘
3 brokers                      6 brokers (temporary)           3 brokers
```

## Prerequisites

- GCP project with GKE API enabled
- [gcloud](https://cloud.google.com/sdk/docs/install) CLI authenticated with `gke-gcloud-auth-plugin` installed
- [terraform](https://developer.hashicorp.com/terraform/install) v1.0+
- [kubectl](https://kubernetes.io/docs/tasks/tools/)
- [helm](https://helm.sh/docs/intro/install/) v3

## Quick start

```bash
# 1. Provision GKE cluster + deploy Redpanda on pool 1
./scripts/setup.sh

# 2. Migrate brokers from pool 1 to pool 2
./scripts/migrate.sh

# 3. Verify all brokers on pool 2 with data intact
./scripts/verify.sh

# 4. Tear down
./scripts/teardown.sh
```

## Setup

The setup script (`scripts/setup.sh`) provisions the full environment:

1. **Terraform apply**: Creates a GKE cluster with 3 node pools:
   - `system` (1x `e2-standard-2`, untainted) — runs cert-manager, operator, and system pods
   - `redpanda-pool1` (3x `e2-standard-4`, tainted + labeled) — K8s v1.31
   - `redpanda-pool2` (3x `e2-standard-4`, tainted + labeled) — K8s v1.32
2. **cert-manager**: Required by the operator for internal TLS
3. **Redpanda operator**: Installed with experimental CRDs and `--enable-v2-nodepools` flag
4. **Redpanda cluster**: CR with `replicas: 0` (NodePool controls replicas)
5. **pool1 NodePool**: 3 brokers targeting pool 1 nodes
6. **Test data**: Topic with 6 partitions (RF=3) and 100 messages

### Enabling NodePool support

The operator Helm values enable NodePool:

```yaml
crds:
  enabled: true
  experimental: true    # Installs the NodePool CRD
additionalCmdFlags:
  - "--enable-v2-nodepools"  # Enables the NodePool controller
```

The Redpanda CR sets `statefulset.replicas: 0` so that only NodePool CRs control broker count:

```yaml
spec:
  clusterSpec:
    statefulset:
      replicas: 0
```

### NodePool CR structure

```yaml
apiVersion: cluster.redpanda.com/v1alpha2
kind: NodePool
metadata:
  name: pool1
  namespace: redpanda
spec:
  clusterRef:
    name: redpanda       # References the Redpanda CR
  replicas: 3
  podTemplate:
    spec:
      nodeSelector:
        nodetype: redpanda-pool1
      tolerations:
        - key: redpanda-pool1
          operator: Equal
          value: "true"
          effect: NoSchedule
```

Each NodePool creates its own StatefulSet. Storage configuration (size, storageClass) is inherited from the Redpanda CR. Pods are named after the NodePool: `redpanda-pool1-0`, `redpanda-pool2-0`, etc. (not `redpanda-0`). Keep this in mind when running `rpk` commands via `kubectl exec`.

## Migration procedure

The migration script (`scripts/migrate.sh`) follows these steps:

### Step 1: Verify cluster health

Confirm the cluster is healthy and pool1 is stable:

```bash
rpk cluster health
kubectl get nodepools -n redpanda
```

### Step 2: Create pool2 NodePool

Apply the pool2 NodePool CR. The operator creates a new StatefulSet targeting pool 2 nodes and the new brokers join the cluster:

```bash
kubectl apply -f k8s/nodepool-pool2.yaml
```

Wait for pool2 to stabilize:

```bash
# Watch NodePool status
kubectl get nodepools -n redpanda -w

# Wait for all 6 brokers to be healthy
rpk cluster health
rpk cluster info
```

The cluster now has 6 brokers. Data replicates automatically to the new brokers per the configured replication factor.

### Step 3: Scale down pool1

> **WARNING:** Only proceed once pool2 is fully stable and the cluster is healthy with all 6 brokers. Scaling down prematurely will cause data loss.

```bash
kubectl patch nodepool pool1 -n redpanda --type merge -p '{"spec":{"replicas":0}}'
```

The operator decommissions pool1 brokers one at a time, draining partition data to the remaining brokers before removing each one. This process is automatic — no manual maintenance mode needed. In testing with a small dataset (100 messages, 6 partitions), the full decommission of 3 brokers took about 3.5 minutes. With production data volumes, expect this to take significantly longer as partition data must fully replicate before each broker is removed.

Monitor progress:

```bash
# Watch decommissioning
kubectl get nodepools -n redpanda -w

# Check cluster health
rpk cluster health
```

### Step 4: Clean up

Once pool1 has 0 replicas and the cluster is healthy with 3 brokers:

```bash
kubectl delete nodepool pool1 -n redpanda
```

### Step 5: Verify

Run `scripts/verify.sh` to confirm:
- All brokers are healthy on pool 2 nodes
- NodePool status shows only pool2
- All 100 test messages are intact

## Teardown

```bash
./scripts/teardown.sh
```

This runs `terraform destroy` which removes the GKE cluster, all node pools, and associated PersistentDisks.

To remove only the old GKE node pool while keeping the cluster running (production scenario):

```bash
gcloud container node-pools delete redpanda-pool1 \
  --cluster <cluster-name> \
  --zone <zone> \
  --project <project>
```

## Versions

| Component | Version |
|-----------|---------|
| Redpanda | v26.1.2 |
| Redpanda Operator | v26.1.2 |
| GKE Pool 1 | v1.31.14 |
| GKE Pool 2 | v1.32.13 |
| Machine type | e2-standard-4 |
| Storage | pd-ssd (premium-rwo) |

## Key considerations

- **NodePool CR is experimental**: Requires `--enable-v2-nodepools` flag and experimental CRDs. The API may change.
- **Temporary 2x resources**: During migration, 6 brokers run simultaneously. Plan for the additional compute and storage capacity.
- **Data replication time**: Data must replicate to new brokers before old ones are removed. With large datasets, this takes time proportional to data volume.
- **Never scale down prematurely**: The new pool must be fully stable before scaling down the old pool. The operator will decommission brokers, but if there aren't enough replicas to maintain replication factor, data is lost.
- **Works with any storage**: Unlike the PV-follow approach, this doesn't require networked PVs. Since new brokers get new PVCs, local storage (hostPath, local PVs) works fine.
- **Zonal storage**: Since new brokers get fresh PVCs (no PV reattachment), the old pool's zone doesn't matter. Just ensure the new pool's nodes are in a zone where the storage class can provision volumes.

## Files

| File | Description |
|------|-------------|
| `terraform/main.tf` | GKE cluster with 3 node pools (system + 2 Redpanda pools at different K8s versions) |
| `k8s/operator-values.yaml` | Operator Helm values with experimental CRDs and NodePool flag |
| `k8s/redpanda-cr.yaml` | Redpanda CR with `replicas: 0` (NodePool controls replicas) |
| `k8s/nodepool-pool1.yaml` | NodePool CR for pool 1 (initial, 3 replicas) |
| `k8s/nodepool-pool2.yaml` | NodePool CR for pool 2 (migration target, 3 replicas) |
| `scripts/setup.sh` | Provision GKE + deploy operator + Redpanda + pool1 NodePool + test data |
| `scripts/migrate.sh` | Create pool2, wait for stability, scale down pool1, clean up |
| `scripts/verify.sh` | Health, NodePool status, pod placement, and data integrity checks |
| `scripts/teardown.sh` | Destroy GKE cluster via Terraform |

## Adapting for other cloud providers

| | GKE | EKS | AKS |
|---|-----|-----|-----|
| **Storage class** | `premium-rwo` (pd-ssd) | `gp3` | `managed-premium` |
| **Node pool resource** | `google_container_node_pool` | `aws_eks_node_group` | `azurerm_kubernetes_cluster_node_pool` |
| **PV zone behavior** | Zonal PDs | AZ-specific EBS | Zone-redundant managed disks available |
| **System workloads** | Needs untainted system node pool | Can use Fargate profile or untainted group | System node pool is default |
