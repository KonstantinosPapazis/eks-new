# eks-platform — production bootstrap, in apply order

One folder per step; the number prefix is the apply order. Steps 10–60 are Terraform
root modules (each with its own state), 50 is `kubectl apply` (day-2: moves to Argo CD),
70 is the content of the GitOps platform repo that Argo CD syncs.

| Step | Folder | Tool | What it creates |
|------|--------|------|-----------------|
| 10 | `10-cluster/` | Terraform | EKS control plane (**no** aws-node / kube-proxy / CoreDNS), access entries from `teams/*.yaml`, team IAM roles + Pod Identity associations |
| 20 | `20-cilium/` | Terraform (Helm) | Cilium — overlay (cluster-pool IPAM), kube-proxy replacement, Hubble. Pods stay Pending until step 30: **expected** |
| 30 | `30-addons-and-system-nodes/` | Terraform | CoreDNS + eks-pod-identity-agent EKS add-ons, and the 2-node **system managed node group** (Cilium bootstrap taint) |
| 40 | `40-karpenter/` | Terraform (Helm) | Karpenter controller on the system nodes + its IAM role, SQS interruption queue, Pod Identity association |
| 50 | `50-karpenter-resources/` | kubectl | `EC2NodeClass` + `NodePool`s — first dynamically provisioned capacity |
| 60 | `60-argocd/` | Terraform (Helm) | Argo CD + the root app-of-apps pointing at `70-platform-apps/` |
| 70 | `70-platform-apps/` | Argo CD | Gateway API CRDs, Envoy Gateway + shared Gateway/NLB, AWS LBC, cert-manager + Vault issuer, external-dns, external-secrets, Kyverno + policies, Datadog, **namespace vending** from `teams/*.yaml` |

## Prerequisites

- VPC with private subnets tagged `karpenter.sh/discovery = <cluster_name>` (also tag the
  cluster security group). Subnets need free IPs for **nodes only** — pods are on the overlay.
- S3 backend + DynamoDB lock table for the six Terraform states (`backend.tf` in each step
  is a placeholder — fill in your bucket/keys).
- Vault reachable from the cluster; a PKI role (or KV path) for cluster certificates.
- Datadog API key available (Vault/Secrets Manager) for step 70.
- `teams/<name>.yaml` filled in (one file per team) — drives access entries + team IAM
  (step 10) and namespace vending (step 70). Quota tier conventions:
  S = 10/40Gi req · M = 40/160Gi · L = 80/320Gi (limits 2× requests).

## Apply

```bash
for d in 10-cluster 20-cilium 30-addons-and-system-nodes 40-karpenter; do
  terraform -chdir=$d init && terraform -chdir=$d apply
done

aws eks update-kubeconfig --name <cluster_name> --region <region>
cilium status --wait                                  # gate: CNI healthy before Karpenter capacity
kubectl apply -f 50-karpenter-resources/

terraform -chdir=60-argocd init && terraform -chdir=60-argocd apply
# Argo CD now reconciles 70-platform-apps/ — watch: kubectl -n argocd get applications
```

Verification gates between steps are listed in each folder's README / the proposal Appendix B.

## Version policy

Every chart/AMI is pinned to an exact version (checked against upstream releases on
2026-07-25 — see `VERSIONS.md`). Renovate/CI should own bumps; never use `latest`/`@latest`.
