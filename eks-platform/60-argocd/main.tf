# Terraform's LAST act in-cluster: install Argo CD and hand it the platform repo.
# Day-2 changes to anything in-cluster happen in Git, not here.

resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "10.2.1" # app v3.4.5, verified 2026-07-25
  namespace        = "argocd"
  create_namespace = true

  values = [yamlencode({
    global = {
      # Argo CD is cluster-critical; keep it on stable on-demand capacity
      nodeSelector = { "node-pool" = "system" }
      tolerations  = [{ key = "dedicated", value = "system", effect = "NoSchedule" }]
    }
    configs = {
      params = { "server.insecure" = true } # TLS terminates at the Gateway; expose via HTTPRoute later
    }
    controller = { resources = { requests = { cpu = "500m", memory = "1Gi" } } }
    repoServer = { replicas = 2 }
  })]
}

# Root app-of-apps + the "platform" AppProject, via the argocd-apps chart
resource "helm_release" "argocd_apps" {
  name       = "argocd-apps"
  repository = "https://argoproj.github.io/argo-helm"
  chart      = "argocd-apps"
  version    = "2.0.5" # verified 2026-07-25
  namespace  = "argocd"

  values = [yamlencode({
    projects = {
      platform = {
        namespace                = "argocd"
        description              = "Cloud-team platform components"
        sourceRepos              = ["*"]
        destinations             = [{ server = "https://kubernetes.default.svc", namespace = "*" }]
        clusterResourceWhitelist = [{ group = "*", kind = "*" }]
      }
    }
    applications = {
      root = {
        namespace = "argocd"
        project   = "platform"
        source = {
          repoURL        = var.platform_repo_url
          targetRevision = var.platform_repo_revision
          path           = "70-platform-apps/apps"
        }
        destination = { server = "https://kubernetes.default.svc", namespace = "argocd" }
        syncPolicy = {
          automated   = { prune = true, selfHeal = true }
          syncOptions = ["CreateNamespace=true"]
        }
      }
    }
  })]

  depends_on = [helm_release.argocd]
}
