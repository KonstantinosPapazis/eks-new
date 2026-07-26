resource "helm_release" "cilium" {
  name       = "cilium"
  repository = "https://helm.cilium.io/"
  chart      = "cilium"
  version    = "1.19.6" # latest stable, verified 2026-07-25 (stable.txt)
  namespace  = "kube-system"

  values = [templatefile("${path.module}/values/cilium-values.yaml", {
    cluster_name     = var.cluster_name
    pod_cidr         = var.pod_cidr
    k8s_service_host = replace(data.aws_eks_cluster.this.endpoint, "https://", "")
  })]

  # Everything stays Pending until the first nodes join in step 30 — expected.
  wait = false
}
