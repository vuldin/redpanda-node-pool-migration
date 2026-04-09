variable "project" {
  default = "sandbox-customer-success"
}

variable "region" {
  default = "us-central1"
}

variable "zone" {
  default = "us-central1-a"
}

variable "cluster_name" {
  default = "rp-node-pool-migration"
}

variable "pool1_k8s_version" {
  default = "1.31.14-gke.1681000"
}

variable "pool2_k8s_version" {
  default = "1.32.13-gke.1090000"
}

provider "google" {
  project = var.project
  region  = var.region
}

resource "google_container_cluster" "primary" {
  name     = var.cluster_name
  location = var.zone

  # Use the older K8s version for the control plane (must be >= all node pool versions)
  min_master_version = var.pool2_k8s_version

  # Remove default node pool after creation
  remove_default_node_pool = true
  initial_node_count       = 1

  deletion_protection = false
}

# System pool: small untainted nodes for cert-manager, operator, etc.
resource "google_container_node_pool" "system" {
  name     = "system"
  cluster  = google_container_cluster.primary.name
  location = var.zone

  node_count = 1

  node_config {
    machine_type = "e2-standard-2"
    disk_size_gb = 20

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform",
    ]
  }
}

# Pool 1: "old" node pool (K8s v1.31)
resource "google_container_node_pool" "pool1" {
  name     = "redpanda-pool1"
  cluster  = google_container_cluster.primary.name
  location = var.zone
  version  = var.pool1_k8s_version

  node_count = 3

  node_config {
    machine_type = "e2-standard-4"
    disk_size_gb = 50
    disk_type    = "pd-ssd"

    labels = {
      nodetype = "redpanda-pool1"
    }

    taint {
      key    = "redpanda-pool1"
      value  = "true"
      effect = "NO_SCHEDULE"
    }

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform",
    ]
  }
}

# Pool 2: "new" node pool (K8s v1.32)
resource "google_container_node_pool" "pool2" {
  name     = "redpanda-pool2"
  cluster  = google_container_cluster.primary.name
  location = var.zone
  version  = var.pool2_k8s_version

  node_count = 3

  node_config {
    machine_type = "e2-standard-4"
    disk_size_gb = 50
    disk_type    = "pd-ssd"

    labels = {
      nodetype = "redpanda-pool2"
    }

    taint {
      key    = "redpanda-pool2"
      value  = "true"
      effect = "NO_SCHEDULE"
    }

    oauth_scopes = [
      "https://www.googleapis.com/auth/cloud-platform",
    ]
  }
}

output "cluster_name" {
  value = google_container_cluster.primary.name
}

output "cluster_endpoint" {
  value     = google_container_cluster.primary.endpoint
  sensitive = true
}

output "get_credentials_command" {
  value = "gcloud container clusters get-credentials ${var.cluster_name} --zone ${var.zone} --project ${var.project}"
}
