locals {
  # teams/<name>.yaml — single source of truth (also read by the namespace-vending ApplicationSet)
  teams = {
    for f in fileset("${path.module}/../teams", "*.yaml") :
    trimsuffix(f, ".yaml") => yamldecode(file("${path.module}/../teams/${f}"))
  }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.24.0"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnet_ids

  endpoint_private_access = true
  endpoint_public_access  = var.endpoint_public_access

  # v21 always creates the cluster WITHOUT self-managed add-ons (no aws-node / kube-proxy /
  # CoreDNS) — exactly what a Cilium-first cluster needs. Add-ons arrive in step 30.
  addons = {}

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true # pipeline role keeps admin

  access_entries = merge(
    {
      cloud-team = {
        principal_arn = var.cloud_team_role_arn
        policy_associations = {
          admin = {
            policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"
            access_scope = { type = "cluster" }
          }
        }
      }
    },
    # One entry per team: federated (ADFS) role -> RBAC group "<team>" (RoleBindings come
    # from namespace vending) + cluster-wide read-only so teams can see nodes/events.
    {
      for name, t in local.teams : "team-${name}" => {
        principal_arn     = t.accessRoleArn
        kubernetes_groups = [name]
        policy_associations = {
          view = {
            policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSViewPolicy"
            access_scope = { type = "cluster" }
          }
        }
      }
    }
  )

  # Karpenter discovery tags (subnets are tagged outside this module, on the VPC)
  node_security_group_tags = { "karpenter.sh/discovery" = var.cluster_name }

  create_kms_key                = true
  enable_irsa                   = false # Pod Identity everywhere; no OIDC provider needed
  kms_key_enable_default_policy = true

  tags = { environment = var.cluster_name, managed-by = "terraform" }
}
