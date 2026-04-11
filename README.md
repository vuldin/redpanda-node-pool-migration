# Redpanda node pool migration with networked PersistentVolumes on Kubernetes

A demo showing how to migrate a Redpanda cluster from one Kubernetes node pool to another with zero downtime using networked PersistentVolumes. This is based on the [official Redpanda node pool migration guide](https://docs.redpanda.com/current/manage/kubernetes/upgrade-kubernetes/), but adds maintenance mode and manual operator control to guarantee zero leaderless partitions during the migration.

This runs on GKE with pd-ssd PersistentDisks (PDs), but the same procedure applies to EKS (EBS) or AKS (Azure Disk).

## Core approach

1. **Freeze the Redpanda operator** (`managed: "false"`) to prevent it from automatically rolling pods
2. **Patch the StatefulSet directly** with the new node pool's `nodeSelector` and tolerations, using `OnDelete` update strategy
3. **For each broker**, one at a time:
   - Enable maintenance mode (gracefully drains partition leadership)
   - Wait for leadership transfer to complete
   - Cordon and drain the node (evicts the pod)
   - The StatefulSet controller recreates the pod on the new pool, remounting the same PersistentDisk
   - Verify cluster health before proceeding to the next broker
4. **Unfreeze the operator** and apply the final Redpanda CR to restore normal management

## Architecture

```
Pool 1 (K8s v1.31)         Pool 2 (K8s v1.32)
┌─────────────────┐        ┌─────────────────┐
│  node-1         │        │  node-4         │
│  (redpanda-0)   │  ───►  │  (redpanda-0)   │
├─────────────────┤        ├─────────────────┤
│  node-2         │        │  node-5         │
│  (redpanda-1)   │  ───►  │  (redpanda-1)   │
├─────────────────┤        ├─────────────────┤
│  node-3         │        │  node-6         │
│  (redpanda-2)   │  ───►  │  (redpanda-2)   │
└─────────────────┘        └─────────────────┘
```

## No decommission needed

A Redpanda broker's identity is tied to its data directory on the PersistentVolume. The following occurs for each broker:

1. Maintenance mode is enabled on the broker, which gracefully transfers partition leadership to other brokers
2. Once leadership has drained, the node is cordoned and drained, evicting the pod
3. The PersistentDisk detaches from the old node
4. The pod is recreated on a new node in the target pool
5. The PersistentDisk attaches to the new node
6. Redpanda starts, reads its existing state from the PV, and rejoins the cluster with the same broker ID
7. Maintenance mode clears automatically when the broker rejoins

The broker is not decommissioned during this process. From the cluster's perspective the broker briefly went offline and came back, which is identical to a restart. No partitions need to be reassigned, no data needs to be migrated, and no broker identity changes occur. And because maintenance mode drains partition leadership before the broker goes down, clients see no disruption.

### Zero downtime guarantees

Three mechanisms work together to ensure all partitions remain accessible throughout the migration:

- **PodDisruptionBudget** (`maxUnavailable: 1`): This only allows one Redpanda pod to be disrupted at a time (default for the operator).
- **Replication factor >= 3**: With 3 replicas per partition across 3 brokers, losing 1 broker still leaves 2 replicas available to serve reads and writes. And maintenance mode ensures partition leadership gets transferred off nodes before they are disrupted.
- **Sequential rolling**: The operator rolls pods one at a time, waiting for each to become ready before proceeding to the next.

### When decommissioning is required

Decommissioning is needed when the broker's data directory is lost or cannot be remounted. In these scenarios, the broker cannot recover its identity and must be formally removed from the cluster before a replacement can join:

| Scenario | Why decommission is needed |
|---|---|
| **Scaling down** (permanently removing a broker) | The broker won't come back. Its partitions must be reassigned to remaining brokers. |
| **Lost or corrupted storage** (PV destroyed) | The broker can't recover its identity. A new pod gets a new broker ID, while the cluster still expects the old one. |
| **Ephemeral or local storage** (hostPath, emptyDir, local PVs) | The PV is bound to the old node and can't remount on a different node. The data is effectively lost when the pod moves. |
| **Changing storage class** (e.g., migrating from local PVs to networked PVs) | New PVC means a new empty PV — same as lost storage. |

If any of these apply, use the [ephemeral storage](https://docs.redpanda.com/current/manage/kubernetes/upgrade-kubernetes/) strategy instead, which involves decommissioning each broker before deleting its pod, adding a temporary buffer broker to maintain replication factor, and explicitly managing PVC lifecycle.

### When decommissioning is not required

| Scenario | Why decommission is not needed |
|---|---|
| **Node pool migration with networked PVs** (this demo) | Same PV remounts on the new node. Same broker ID, same data. |
| **Node maintenance or restart** | Pod restarts and mounts the same PV. |
| **K8s version upgrade via node replacement** (networked PVs) | Same as node pool migration. |
| **AZ migration** (same zone or regional PDs) | PV remounts in the new location. |

## Prerequisites

- GCP project with GKE API enabled
- [gcloud](https://cloud.google.com/sdk/docs/install) CLI authenticated with `gke-gcloud-auth-plugin` installed
- [terraform](https://developer.hashicorp.com/terraform/install) v1.0+
- [kubectl](https://kubernetes.io/docs/tasks/tools/)
- [helm](https://helm.sh/docs/intro/install/) v3

## Quick Start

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
   - `system` (1x `e2-standard-2`, untainted) — runs cert-manager, operator, and other system pods. On GKE the control plane is managed, so system workloads need an untainted node pool.
   - `redpanda-pool1` (3x `e2-standard-4`, tainted + labeled) — the "old" pool running K8s v1.31
   - `redpanda-pool2` (3x `e2-standard-4`, tainted + labeled) — the "new" pool running K8s v1.32
2. **cert-manager**: Installed from the latest release manifest (required by the operator for TLS certificate management)
3. **Redpanda operator**: Installed via Helm with CRDs enabled
4. **Redpanda cluster**: 3 brokers deployed on pool 1 using `premium-rwo` (pd-ssd) StorageClass (see note below)
5. **Test data**: Creates a topic (`test-topic`, 6 partitions, RF=3) and produces 100 messages for post-migration data integrity verification

### Why `premium-rwo`?

The entire no-decommission migration approach depends on using networked PersistentVolumes. These are block devices that can detach from one node and reattach to another. This is what allows the broker's data directory (and identity) to follow the pod to the new node pool, and is determined by the StorageClass:

| StorageClass | Storage type | PV follows pod? | Migration approach |
|---|---|---|---|
| `premium-rwo` (GKE) | GCP Persistent Disk | Yes | Maintenance mode + drain (this demo) |
| `gp3` (EKS) | AWS EBS | Yes | Maintenance mode + drain |
| `managed-premium` (AKS) | Azure Managed Disk | Yes | Maintenance mode + drain |
| `local-path` / `hostPath` | Local node disk | No | Full decommission required (see [Ephemeral local storage](https://docs.redpanda.com/current/manage/kubernetes/upgrade-kubernetes/)) |

Using local disks will give you much better performance, but the PV will be physically tied to the node and cannot be remounted elsewhere. In that case you must decommission each broker before moving it, add a temporary buffer broker to maintain replication factor, and manage the PVC lifecycle manually.

## Migration procedure

The migration script (`scripts/migrate.sh`) follows these steps:

### Step 1: Verify cluster health and PDB

Confirm the cluster is healthy and the PodDisruptionBudget allows one disruption at a time:

```bash
rpk cluster health
kubectl get pdb -n redpanda
```

Ensure `maxUnavailable: 1` and all topics have RF >= 3.

### Step 2: Freeze the operator, then update the StatefulSet

Freeze the operator **first**, then patch the StatefulSet directly. This gives us explicit control over when each broker moves.

The operator does internally use `OnDelete` and handles maintenance mode via pod lifecycle hooks (preStop enables maintenance mode, postStart disables it). However, when the operator detects a template mismatch, it will start deleting pods to trigger replacement — and in our testing, this resulted in leaderless partitions during the transition. By freezing the operator and driving the migration manually, we can verify cluster health between each broker move and ensure zero disruption.

```bash
# Freeze operator reconciliation FIRST
kubectl annotate redpanda redpanda -n redpanda cluster.redpanda.com/managed="false" --overwrite

# Patch the StatefulSet directly (not the CR)
kubectl patch statefulset redpanda -n redpanda --type='json' -p='[
  {"op": "replace", "path": "/spec/updateStrategy/type", "value": "OnDelete"},
  {"op": "replace", "path": "/spec/template/spec/nodeSelector",
   "value": {"nodetype": "redpanda-pool2"}},
  {"op": "replace", "path": "/spec/template/spec/tolerations", "value": [
    {"key": "redpanda-pool2", "operator": "Equal", "value": "true", "effect": "NoSchedule"},
    {"key": "node.kubernetes.io/not-ready", "operator": "Exists", "effect": "NoExecute",
     "tolerationSeconds": 300},
    {"key": "node.kubernetes.io/unreachable", "operator": "Exists", "effect": "NoExecute",
     "tolerationSeconds": 300}
  ]}
]'

# Confirm existing pods are still on pool 1
kubectl get pods -n redpanda -l app.kubernetes.io/name=redpanda -o wide
```

The StatefulSet patch does three things:
- **`updateStrategy: OnDelete`**: The StatefulSet controller will not restart existing pods when the template changes.
- **Pool 2 toleration**: Allows recreated pods to schedule on the tainted pool 2 nodes.
- **`nodeSelector: redpanda-pool2`**: When a pod is recreated (after eviction), it lands on a pool 2 node.

**Why we patch the StatefulSet directly instead of the CR:** When the operator is unfrozen and sees a CR change, it will start rolling pods immediately — even though it uses `OnDelete` internally, it manages pod deletion itself rather than waiting for external eviction. By freezing the operator and patching the StatefulSet directly, we let the Kubernetes StatefulSet controller manage pod lifecycle, giving us full control over when each pod is evicted via `kubectl drain`.

### Step 3: Migrate brokers one at a time

For each broker on a pool 1 node:

```bash
# Run rpk commands inside a Redpanda pod (or use a locally configured rpk profile)
alias rpk="kubectl exec redpanda-0 -n redpanda -c redpanda -- rpk"

# 1. Get the broker ID for the pod on this node
rpk cluster info

# 2. Enable maintenance mode — transfers leadership off this broker
#    so clients don't experience latency spikes during the move
rpk cluster maintenance enable <broker-id>

# 3. Wait for leadership to fully drain
rpk cluster maintenance status
# Look for: the broker's row shows "finished" = true and "eligible" = 0

# 4. Cordon and drain the node
kubectl cordon <node>
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data --force

# 5. Wait for the pod to be rescheduled and ready on pool 2.
#    The StatefulSet controller recreates the pod automatically using the
#    updated template (pool 2 nodeSelector). The operator does not need
#    to be unfrozen — the StatefulSet controller runs independently.
kubectl wait --for=condition=Ready pod/<pod> -n redpanda --timeout=300s

# 6. Wait for cluster health to recover before proceeding to the next broker.
rpk cluster health
```

**Why maintenance mode matters:** Without it, the broker goes down while still holding partition leadership. The cluster must elect new leaders reactively, which causes leaderless partitions and client-visible errors. With maintenance mode, leadership transfers gracefully *before* the broker goes down — clients see no disruption.

When the pod is evicted:
1. The PersistentDisk detaches from the pool 1 node
2. The StatefulSet controller recreates the pod using the updated template
3. The pod schedules on pool 2 (per the updated `nodeSelector`)
4. The PersistentDisk attaches to the pool 2 node
5. Redpanda starts with the same broker ID and data, maintenance mode clears automatically

The operator stays frozen throughout the entire migration. It is only unfrozen at the end when applying the final CR.

Repeat for each pool 1 node.

### Step 4: Apply the final CR

Once all brokers are on pool 2, apply the final CR to clean up the migration state:

```bash
kubectl apply -f k8s/redpanda-cr-migrated.yaml
```

This reverts `updateStrategy` to `RollingUpdate`, removes the pool 1 toleration, and sets `nodeSelector` to pool 2 only — restoring normal operator management.

### Step 5: Verify

Run `scripts/verify.sh` to confirm:
- All brokers are healthy
- All pods are on pool 2 nodes
- All 100 test messages are intact

## Teardown

The teardown script (`scripts/teardown.sh`) destroys the entire GKE cluster and all associated resources:

```bash
./scripts/teardown.sh
```

This runs `terraform destroy` which removes:
- All 3 node pools (system, pool1, pool2)
- The GKE cluster
- Associated PersistentDisks (automatically deleted with the cluster)

To remove only the old node pool while keeping the cluster running (production scenario):

```bash
# After verifying all brokers are on pool 2
gcloud container node-pools delete redpanda-pool1 \
  --cluster <cluster-name> \
  --zone <zone> \
  --project <project>
```

Or remove the `google_container_node_pool.pool1` resource from `terraform/main.tf` and run `terraform apply`.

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

- **Maintenance mode before drain**: Always enable maintenance mode on the broker before draining its node. This transfers leadership gracefully so clients see no disruption. Maintenance mode clears automatically when the broker rejoins.
- **One broker at a time**: The PDB enforces this. Whether you drain manually or let the operator roll pods, only one broker is ever down at a time.
- **Networked PVs required**: This approach relies on PDs/EBS/Azure Disks that can detach and reattach across nodes. Local storage (hostPath, local PVs) requires the [ephemeral local storage](https://docs.redpanda.com/current/manage/kubernetes/upgrade-kubernetes/) approach with decommissioning.
- **Same-zone PVs**: GCP PDs are zonal. New pool nodes must be in the same zone as existing PVs. For multi-zone clusters, use regional PDs or ensure zone alignment per broker.
- **OnDelete is temporary**: Revert to `RollingUpdate` after migration so the operator can manage normal rolling restarts.
- **No buffer nodes needed**: The cluster operates with one fewer broker during each transition, which is safe with RF >= 3.
- **System node pool**: On GKE (managed control plane), cert-manager and the operator need an untainted node pool to schedule on. The Terraform config creates a small `system` pool for this purpose.

## Files

| File | Description |
|------|-------------|
| `terraform/main.tf` | GKE cluster with 3 node pools (system + 2 Redpanda pools at different K8s versions) |
| `k8s/operator-values.yaml` | Redpanda operator Helm values (CRDs enabled) |
| `k8s/redpanda-cr.yaml` | Initial Redpanda CR targeting pool 1 |
| `k8s/redpanda-cr-migrated.yaml` | Final Redpanda CR targeting pool 2 |
| `scripts/setup.sh` | Provision GKE + deploy cert-manager + operator + Redpanda + test data |
| `scripts/migrate.sh` | Migration procedure (patch CR, drain nodes, verify health) |
| `scripts/verify.sh` | Health, placement, and data integrity verification |
| `scripts/teardown.sh` | Destroy GKE cluster via Terraform |

## Adapting for other cloud providers

| | GKE | EKS | AKS |
|---|-----|-----|-----|
| **Storage class** | `premium-rwo` (pd-ssd) | `gp3` | `managed-premium` |
| **Node pool resource** | `google_container_node_pool` | `aws_eks_node_group` | `azurerm_kubernetes_cluster_node_pool` |
| **PV zone behavior** | Zonal PDs (same-zone required) | AZ-specific EBS (same-AZ required) | Zone-redundant managed disks available |
| **System workloads** | Needs untainted system node pool | Can use Fargate profile or untainted group | System node pool is default |
