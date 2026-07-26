# Pinned versions — verified against upstream releases on 2026-07-25

| Component | App version | Chart / module version | Source |
|---|---|---|---|
| EKS Kubernetes | **1.35** | — | 1.36 is latest, but Envoy Gateway v1.8 (K8s 1.32–1.35) and Kyverno 1.18 (1.33–1.35) are not yet tested on 1.36; 1.33 leaves standard support 2026-07-29 |
| terraform-aws-modules/eks | — | 21.24.0 | registry.terraform.io (requires AWS provider ≥ 6.x; creates clusters **without** self-managed add-ons by design in v21) |
| terraform-aws-modules/eks-pod-identity | — | 2.8.1 | prebuilt policies for AWS LBC / external-dns |
| Terraform provider: aws / helm / kubernetes | 6.56.x / 3.2.x / 3.2.x | — | helm 3.x uses attribute syntax (`kubernetes = {}`, `set = []`) |
| Cilium | 1.19.6 | 1.19.6 (helm.cilium.io) | stable.txt = v1.19.6; 1.20.0-rc.1 is prerelease — do not use |
| Karpenter | 1.14.0 | 1.14.0 (oci://public.ecr.aws/karpenter/karpenter) | chart version without "v" |
| Argo CD | v3.4.5 | argo-cd 10.2.1; argocd-apps 2.0.5 (argoproj.github.io/argo-helm) | |
| Envoy Gateway | v1.8.3 | v1.8.3 (oci://docker.io/envoyproxy/gateway-helm) | bundles Gateway API CRDs **v1.5.1**; chart tag keeps "v" |
| Gateway API | v1.6.1 upstream | — | we run the v1.5.1 CRDs shipped by Envoy Gateway (its supported version) |
| cert-manager | v1.21.0 | 1.21.0 (charts.jetstack.io) | Vault issuer + gateway-shim |
| AWS Load Balancer Controller | v3.4.2 | 3.4.2 (aws.github.io/eks-charts) | used for the NLB Service only (not its Gateway API) |
| external-dns | v0.21.0 | 1.21.1 (kubernetes-sigs.github.io/external-dns) | gateway-httproute/grpcroute sources |
| external-secrets | v2.8.0 | 2.8.0 (charts.external-secrets.io) | |
| Kyverno | v1.18.2 | 3.8.2 (kyverno.github.io/kyverno) | |
| Datadog | agent 7.81.x | datadog 3.231.7 (helm.datadoghq.com) | Datadog recommends the Operator; Helm chart kept for single-toolchain GitOps |

Rules:
- Never `latest` / `@latest` — AMI aliases in `EC2NodeClass` are date-pinned; bumps roll via Karpenter drift.
- Version bumps are PRs (Renovate recommended), promoted dev → staging → prod.
- Re-verify this table at implementation time; it is a snapshot of 2026-07-25.
