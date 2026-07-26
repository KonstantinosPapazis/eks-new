variable "region" { type = string }

variable "cluster_name" {
  type    = string
  default = "prod-euw1"
}

# 1.35: highest version inside the tested matrices of Envoy Gateway v1.8 (K8s 1.32-1.35)
# and Kyverno 1.18 (1.33-1.35). Move to 1.36 only after both publish support.
variable "kubernetes_version" {
  type    = string
  default = "1.35"
}

variable "vpc_id" { type = string }

variable "private_subnet_ids" { type = list(string) }

variable "endpoint_public_access" {
  type    = bool
  default = false # private cluster; operate via VPN/DirectConnect or a bastion
}

# Cloud-team (ADFS-federated) role that gets cluster-admin via access entry
variable "cloud_team_role_arn" { type = string }

variable "route53_zone_arns" {
  type    = list(string)
  default = ["arn:aws:route53:::hostedzone/*"] # tighten to your zones
}
