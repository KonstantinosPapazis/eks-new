# ── Team workload identity ─────────────────────────────────────────────────────
# One IAM role per TEAM (not per service). Any number of Pod Identity associations
# can point at the same role; ABAC session tags scope effective permissions.

data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    sid     = "AllowEksAuthToAssumeRoleForPodIdentity"
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "team_app" {
  for_each           = local.teams
  name               = "${each.value.appRoleName}-${var.cluster_name}"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
  tags               = { team = each.key, cost-center = each.value.costCenter }
}

# Example ABAC policy: one shared role, S3 access auto-scoped per namespace.
# Replace/extend per team; adding a permission = editing ONE policy.
resource "aws_iam_role_policy" "team_app_baseline" {
  for_each = local.teams
  name     = "baseline-abac"
  role     = aws_iam_role.team_app[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = ["s3:GetObject", "s3:PutObject", "s3:ListBucket"]
      Resource = [
        "arn:aws:s3:::app-data-${var.cluster_name}",
        "arn:aws:s3:::app-data-${var.cluster_name}/$${aws:PrincipalTag/kubernetes-namespace}/*",
      ]
    }]
  })
}

# (cluster, namespace, service account) -> team role, for every SA the team declared
resource "aws_eks_pod_identity_association" "team" {
  for_each = {
    for assoc in flatten([
      for name, t in local.teams : [
        for ns in t.namespaces : [
          for sa in t.serviceAccounts : {
            key = "${name}/${ns}/${sa}", team = name, namespace = ns, service_account = sa
          }
        ]
      ]
    ]) : assoc.key => assoc
  }

  cluster_name    = module.eks.cluster_name
  namespace       = each.value.namespace
  service_account = each.value.service_account
  role_arn        = aws_iam_role.team_app[each.value.team].arn
}

# ── Platform component identities (prebuilt policies) ─────────────────────────

module "aws_lbc_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.8.1"

  name                            = "aws-lbc-${var.cluster_name}"
  attach_aws_lb_controller_policy = true
  associations = {
    main = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}

module "external_dns_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "2.8.1"

  name                          = "external-dns-${var.cluster_name}"
  attach_external_dns_policy    = true
  external_dns_hosted_zone_arns = var.route53_zone_arns
  associations = {
    main = {
      cluster_name    = module.eks.cluster_name
      namespace       = "external-dns"
      service_account = "external-dns"
    }
  }
}
