variable "region" { type = string }
variable "cluster_name" { type = string }

# Cluster-internal overlay range. Must not overlap the VPC, other clusters you may ever
# connect via ClusterMesh, or corporate ranges you masquerade towards. NOT changeable later.
variable "pod_cidr" {
  type    = string
  default = "10.244.0.0/16"
}
