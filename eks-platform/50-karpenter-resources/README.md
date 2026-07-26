# 50 — Karpenter capacity resources

Apply after `40-karpenter` (controller Running on the system MNG):

```bash
kubectl apply -f .
```

Smoke test:

```bash
kubectl create deployment inflate --image=public.ecr.aws/eks-distro/kubernetes/pause:3.9 --replicas=5
kubectl set resources deployment inflate --requests=cpu=1
kubectl get nodeclaims -w      # claim -> node joins tainted -> Cilium readies it -> pods Running
kubectl delete deployment inflate   # consolidation reclaims the node
```

Day-2: these manifests move into `70-platform-apps/` (Argo CD app `karpenter-resources`)
so NodePool/AMI changes go through GitOps review. Terraform applies them only at first boot.
Add team-dedicated pools here only for teams flagged `dedicatedNodePool: true` in `teams/*.yaml`
(copy `nodepool-general`, add a `team: <name>` taint + label).
