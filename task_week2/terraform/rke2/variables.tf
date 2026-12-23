# All inputs have defaults: no terraform.tfvars needed.

variable "region" {
  type    = string
  default = "us-east-1"
}

variable "master_instance_type" {
  # RKE2 server needs at least 2 vCPU / 4 GB (etcd + API server + the system pods).
  # 8 GB because the master also runs pods: one database member + app pods (it has no taint).
  description = "m7i-flex.large = 2 vCPU, 8 GB RAM (free-plan eligible). Was c7i-flex.large (4 GB) before the databases"
  type        = string
  default     = "m7i-flex.large"
}

variable "worker_instance_type" {
  description = "Both workers: app + database pods and Longhorn's data. m7i-flex.large = 2 vCPU, 8 GB RAM"
  type        = string
  default     = "m7i-flex.large"
}

variable "master_disk_gb" {
  # Was 30 (hard-coded). 50 since phase 2 monitoring: Prometheus PVC (5Gi, longhorn-db) lives on the master
  # so it survives worker-down tests. Root volume can grow in place (no rebuild); it can never shrink.
  description = "Root disk of the master (OS + images + Longhorn volume data)"
  type        = number
  default     = 50
}

variable "worker_disk_gb" {
  description = "Root disk of each worker (OS + images + Longhorn volume data)"
  type        = number
  default     = 40
}

variable "ssh_public_key_path" {
  description = "Public key created on the bastion with: ssh-keygen -t ed25519 -f ~/.ssh/devops-rke2"
  type        = string
  default     = "~/.ssh/devops-rke2.pub"
}
