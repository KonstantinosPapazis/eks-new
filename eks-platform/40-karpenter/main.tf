# Controller IAM role (+ Pod Identity association), node IAM role + access entry,
# SQS interruption queue + EventBridge rules — all from the well-maintained submodule.
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.24.0"

  cluster_name = var.cluster_name

  create_pod_identity_association = true
  namespace                       = "karpenter"
  service_account                 = "karpenter"

  enable_spot_termination = true # SQS interruption queue (do NOT also run node-termination-handler)

  node_iam_role_name              = "KarpenterNodeRole-${var.cluster_name}" # referenced by EC2NodeClass (step 50)
  node_iam_role_use_name_prefix   = false
  node_iam_role_attach_cni_policy = false # no VPC CNI on any node
  node_iam_role_additional_policies = {
    ssm = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  }

  tags = { environment = var.cluster_name, managed-by = "terraform" }
}

resource "helm_release" "karpenter" {
  name             = "karpenter"
  repository       = "oci://public.ecr.aws/karpenter"
  chart            = "karpenter"
  version          = "1.14.0" # latest, verified 2026-07-25
  namespace        = "karpenter"
  create_namespace = true

  values = [yamlencode({
    settings = {
      clusterName       = var.cluster_name
      interruptionQueue = module.karpenter.queue_name
    }
    replicas = 2
    # Pin to the static system MNG — never on Karpenter-managed capacity
    nodeSelector      = { "node-role" = "system" }
    priorityClassName = "system-cluster-critical"
    controller = {
      resources = {
        requests = { cpu = "500m", memory = "512Mi" }
        limits   = { cpu = "1", memory = "1Gi" }
      }
    }
  })]

  depends_on = [module.karpenter]
}
