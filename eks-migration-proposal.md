# ECS → EKS Migration Proposal

**Status:** Draft for review · **Date:** 2026-07-25 · **Author:** Cloud Platform Team
**Scope:** Migration of all containerized workloads from Amazon ECS to Amazon EKS across 4 regions, dev + staging + prod.

---

## 1. Executive summary

Today the company runs **25+ ECS clusters per region** (one per team), each with its own load balancer, one IAM role per service, and a custom Lambda that rotates ALB certificates daily from Vault. This model has reached its scaling limits: IAM role sprawl makes permission changes painful for the Cloud team, per-team clusters multiply load balancers and operational surface, and the certificate Lambda is bespoke infrastructure that must be maintained forever.

This proposal consolidates to **one EKS cluster per environment per region — 12 clusters total** (4 regions × dev/staging/prod), with:

| Concern | Today (ECS) | Target (EKS) |
|---|---|---|
| Tenancy | 1 cluster + 1 ALB per team (100+ clusters) | 1 cluster per env/region; teams isolated by **namespaces** with quotas, RBAC, and network policy |
| Networking / IP exhaustion | VPC IPs per task | **Cilium CNI, overlay mode** — pods on a cluster-internal CIDR, zero VPC IP consumption; egress to S3/RDS/on-prem via node-IP masquerade (see D1) |
| North-south traffic | ALB per team | **One NLB + Envoy Gateway (Gateway API)** per cluster; teams self-manage `HTTPRoute`/`GRPCRoute` |
| Certificates | Daily Lambda: Vault → ACM → ALB | **cert-manager (Vault issuer)** issues/renews directly into Gateway TLS secrets — Lambda and ACM import removed entirely |
| Compute scaling | Per-cluster capacity | **Karpenter** (v1 GA) — right-sized nodes, consolidation, native Spot handling |
| Workload IAM | One role per service (sprawl) | **EKS Pod Identity** — one role per **team**, reused across service accounts, scoped by ABAC session tags |
| Human access | Per-cluster | Federated IdP role per team → **EKS access entry** → RBAC group → own namespace only |
| Provisioning | Manual / per-team | **Terraform** (clusters + AWS resources) + **Argo CD GitOps** (everything in-cluster); new team onboarding = 1 PR |

Estimated platform outcomes: ~90% fewer clusters and load balancers to operate, IAM permission changes reduced from "per service role" to "per team role + policy", zero bespoke certificate automation, and a self-service model where product teams never file tickets for deploys, routes, or namespace changes.

---

## 2. Current state and migration drivers

- **25+ ECS clusters per region**, one per team, each with a dedicated ALB. Multiplied across 4 regions and environments this is 100+ clusters and load balancers.
- **IAM:** every ECS service has its own task role. Adding a permission means locating and editing the right role among hundreds; the Cloud team is the bottleneck.
- **Certificates:** private certificates live in **HashiCorp Vault**. A custom Lambda runs daily, reads the cert from Vault, imports it into ACM, and attaches it to ALBs. It is unowned "glue" infrastructure with failure modes (expiry race, ACM import limits, per-region duplication).
- **Accounts:** a **dev account** (dev clusters) and a **prod account** (staging + prod clusters). 4 regions in use.
- **Authentication:** engineers assume **federated IdP IAM roles** (SAML/OIDC).

Drivers, in priority order: (1) operational consolidation, (2) IAM simplification, (3) removal of custom components (cert Lambda), (4) IP-exhaustion-proof networking, (5) team self-service without Cloud-team tickets.

---

## 3. Target architecture

### 3.1 Topology

```
Dev account                          Prod account
└── per region (×4):                 └── per region (×4):
    └── VPC ── EKS "dev"                 ├── VPC ── EKS "staging"
                                         └── VPC ── EKS "prod"
```

- **12 clusters total.** Each environment gets its own cluster and VPC — upgrade blast radius and incident isolation never cross environments.
- Every cluster hosts **all teams of that environment**, one namespace (or a small set of namespaces) per team.
- Kubernetes version: **1.35** at first build (1.36 is the newest EKS release, but Envoy Gateway v1.8 and Kyverno 1.18 are tested only through 1.35); upgrade cadence dev → staging → prod.
- Diagrams: `eks-target-architecture.drawio` — page 1 (global topology), page 2 (in-cluster), page 3 (provisioning/GitOps).

### 3.2 Per-cluster platform stack

| Layer | Component | Role |
|---|---|---|
| CNI | **Cilium** (≥1.19) | Pod networking, kube-proxy replacement, NetworkPolicy, Hubble observability |
| Ingress | **NLB** (AWS LBC-provisioned) + **Envoy Gateway** (≥1.8) | Gateway API: TLS termination, host-header + gRPC routing |
| Certificates | **cert-manager** (≥1.21) + Vault issuer | Issue/renew TLS from Vault PKI into Gateway secrets |
| DNS | **external-dns** | Route 53 records for Gateway hostnames |
| Compute | **Karpenter** (v1.x) | Node provisioning, consolidation, Spot |
| Identity | **EKS Pod Identity Agent** (EKS add-on) | Workload AWS credentials |
| GitOps | **Argo CD** (one per cluster) | All in-cluster resources |
| Policy | **Kyverno** (or Gatekeeper) | Guardrails: quota presence, labels, image sources |
| Observability | **Datadog** (node-agent DaemonSet + Cluster Agent) + Hubble | Metrics/APM/logs (existing company standard), network flows |

---

## 4. Design decisions

### D1 — CNI and IP exhaustion: Cilium overlay, verified and reference-proven

**Requirement:** avoid VPC IPv4 exhaustion, while pods must reach internal (on-prem/corporate) systems and AWS services (S3, RDS, …). **Proposed input:** Cilium in overlay mode. **Verification result: the claim is true, and the connectivity requirement is fully satisfied — overlay is the recommended mode.**

**How the requirement decomposes — egress vs ingress.** The workload requirement ("pods access S3, RDS, internal systems") is **egress**: the pod initiates the connection. Overlay's only structural limitation concerns **ingress to pod IPs** (something *outside* initiating a connection *to* a pod). These must not be conflated:

- **Egress works out of the box in overlay.** Traffic leaving the cluster is **masqueraded (SNAT) to the node's VPC IP**. To S3 (via the VPC gateway endpoint), RDS, ElastiCache, or on-prem systems over TGW/Direct Connect, connections appear to originate from the node — a normal, routable VPC address. Nothing special to configure.
  - *Security-group consequence:* RDS/internal security groups and on-prem firewalls are opened to the **node security group / node subnets**, not to individual pods (all pods on a node share its egress IP). Per-workload egress control moves up a layer: **CiliumNetworkPolicy** (CIDR and FQDN rules — e.g. "only team-a's pods may open 5432 to the RDS endpoint") plus IAM/DB-level auth. If a stable, small set of source IPs is needed for strict on-prem firewall allowlisting, **Cilium Egress Gateway** pins selected pods' egress through designated gateway nodes with fixed IPs.
  - IAM-side access to S3/DynamoDB/etc. is untouched by CNI choice — that's Pod Identity (D7).
- **Ingress to pods** always enters via the NLB → Envoy Gateway path (D2), which works on overlay with **instance (NodePort) targets**. Only a *direct-to-pod-IP* consumer (e.g. an external system dialing pods directly, cross-VPC service mesh) would be incompatible — no such requirement exists.

**Verified overlay caveats (the honest cost list):**

1. **Pod IPs are not routable from the VPC.** The EKS control plane cannot reach pods directly, so admission/conversion **webhooks** (AWS LBC, cert-manager, Kyverno, Datadog Cluster Agent admission controller…) must run `hostNetwork: true` — a known, scriptable pattern, but a permanent install-time convention for every webhook-bearing add-on.
2. **Load balancers use instance/NodePort targets, not IP targets** — losing pod readiness gates; mitigated with `externalTrafficPolicy: Local` on the Envoy service (also preserves client IP by default on NLB instance targets, no PROXY protocol needed) and standard rolling-update tuning.
3. **Security groups per pod** (a VPC CNI feature) is unavailable — compensated by CiliumNetworkPolicy as above — and VXLAN adds ~50 B/packet MTU overhead.
4. **Irreversibility:** Cilium's IPAM mode is fixed at install — switching overlay ↔ ENI later means blue/green cluster replacement, so this decision is ratified before the first cluster is built.

**Reference implementation (sister-company production, reviewed):** an internal reference EKS platform (banking sector) runs exactly this design in production and confirms the pattern end-to-end:

- Cilium OSS (1.17.x) via a Terraform-wrapped Helm release; `ipam.mode: cluster-pool` with `clusterPoolIPv4PodCIDRList: 10.244.0.0/16`, explicitly commented as a *"non-routable range in the corporate network"* — VXLAN overlay, zero VPC/corporate IP consumption by pods.
- `cni.exclusive: true` (fully replaces VPC CNI); live-migrated from VPC CNI using `operator.unmanagedPodWatcher.restart: true`.
- Pods reach internal systems and AWS services via default node-IP masquerade — the exact requirement in question, proven in production.
- Egress/network control via a dedicated Cilium network-policies repo, with **FQDN policies** in use (their Prometheus config exports `fqdn_active_names/ips` metrics); Hubble + UI (OIDC-protected) for flow observability.
- Conservative choices we deliberately modernise: they kept **kube-proxy** (hybrid mode — valid, lower-risk; we propose `kubeProxyReplacement=true` for eBPF service routing and one less component, and it can be phased) and kept **ingress-nginx** (now retired upstream — our Gateway API design avoids inheriting that liability). Before Cilium, they also applied the VPC CNI first-aid of warm-pool tuning (`WARM_IP_TARGET: 1`, `MINIMUM_IP_TARGET: 4`) — worth knowing as an interim measure for any cluster awaiting migration, but not a structural fix.

**Documented alternative — Cilium ENI mode with a `100.64.0.0/10` (RFC 6598) secondary VPC CIDR + prefix delegation:** pods get real, VPC-routable addresses from CG-NAT subnets (`subnet-tags` selector, `first-interface-index: 1`), preserving IP targets, readiness gates, and clean webhooks at zero RFC 1918 cost. Choose this **only if** a hard requirement emerges (before build) for external systems to initiate connections directly to pod IPs. Note its own egress caveat: to on-prem destinations, 100.64/10 sources are typically *not* routed on corporate networks, so an ip-masq-agent masquerade policy (SNAT to node IP for non-VPC destinations) is required — i.e. for this company's stated needs it is strictly more configuration than overlay, which is a further reason overlay wins here.

**Support posture (important, honest caveat):** AWS supports Cilium officially only on EKS *Hybrid Nodes*; on EC2 nodes the VPC CNI is the only AWS-supported CNI. Running Cilium on EKS/EC2 is widespread and works, but CNI-layer support comes from the community or a commercial **Isovalent (Cisco) Enterprise** subscription — recommended for prod. The EKS control plane itself remains fully supported by AWS. Install notes: remove the `kube-proxy` add-on (Cilium `kubeProxyReplacement=true` is required for Gateway API and recommended generally), neutralise the `aws-node` DaemonSet, and taint new nodes `node.cilium.io/agent-not-ready=true:NoExecute` until Cilium is ready.

*Rejected alternatives:* VPC CNI custom networking + prefix delegation (solves exhaustion and is AWS-supported, but lacks Cilium's L7/FQDN network policy, identity-based policy, and Hubble — and the team has selected Cilium); IPv6 clusters (cleanest long-term answer per AWS, but ecosystem/on-prem readiness makes it a future phase, not this migration). EKS Auto Mode is excluded because it does not permit a custom CNI (see D4).

### D2 — North-south traffic: Gateway API on NLB + Envoy Gateway

**Requirement:** Gateway API (ingress-nginx retired March 2026 — note the *Ingress API* itself is frozen, not removed; the retired component is the NGINX controller, and the Kubernetes project's recommended successor is Gateway API). Must support host-header routing and gRPC; team accepted NLB if those are supported. **Verified: they are.**

**Evaluated implementations:**

| Option | Verdict |
|---|---|
| **AWS LBC Gateway API (ALB, L7)** — GA since v3.0 (Jan 2026) | **Rejected for us:** TLS via `certificateRefs` is *not supported* — certificates must be in **ACM**. That recreates the exact Vault→ACM sync problem (the Lambda) this migration eliminates. Also cannot mix L4/L7 on one Gateway. |
| **AWS LBC Gateway API (NLB, L4/TLS)** | NLB dataplane cannot do SNI-based routing; TLS at the NLB again means ACM certs. Used only as plain L4, i.e. exactly what a `Service type=LoadBalancer` already gives us. |
| **Cilium Gateway API** | Attractive (no extra component) but trails Gateway API conformance (v1.4.x vs current v1.6), has open EKS-specific issues (incl. an L7 proxy issue in ENI-mode + secondary-CIDR setups — our exact D1 configuration), and couples ingress upgrades to CNI upgrades. Keep as future consolidation candidate. |
| **Envoy Gateway** ✅ | GA since 2024, current v1.8.x, ships Gateway API v1.5+ CRDs, full `GRPCRoute`, TLS termination from Kubernetes secrets with **hot reload on cert-manager renewal**, first-class PROXY-protocol support, and it is the pattern AWS's own ingress-nginx migration guide documents. Decoupled from the CNI. |

**Target pattern (verified end-to-end):**

```
client ──HTTPS/HTTP2/gRPC──▶ NLB (TCP passthrough) ──▶ Envoy Gateway pods ──▶ team pods
                              provisioned by AWS LBC     TLS termination        via HTTPRoute /
                              via Service type=LB         (Vault-issued secret)   GRPCRoute
```

- The NLB forwards raw TCP: the TLS ClientHello (SNI) and every byte of HTTP/2 reach Envoy intact, so **host-header routing and gRPC work natively** — routing decisions happen in Envoy via `HTTPRoute.hostnames` / `GRPCRoute`, not at the NLB.
- One **shared Gateway per cluster** in a Cloud-team-owned `gateway` namespace; listeners per domain. Teams create `HTTPRoute`/`GRPCRoute` **in their own namespaces** and attach to the shared Gateway (`allowedRoutes` + `ReferenceGrant` control this). New route = a manifest in the team's repo, no Cloud-team involvement.
- gRPC to plaintext HTTP/2 backends: `appProtocol: kubernetes.io/h2c` on the Service.
- **Targets & client IP:** with D1's overlay mode the NLB uses **instance (NodePort) targets** onto the Envoy service with `externalTrafficPolicy: Local` — NLB instance targets preserve the client source IP by default for TCP, and `Local` avoids the extra node hop, so PROXY protocol is not required (it remains available via `ClientTrafficPolicy` if ever needed).
- Internal-only services: a second internal NLB + Gateway with the same pattern.

### D3 — Certificate automation: cert-manager replaces the Lambda

**Requirement:** no bespoke components for cert rotation. **Target:** certificates never leave the Kubernetes/Vault plane; ACM import disappears.

- **If Vault issues the certs (PKI secrets engine)** — the recommended end state: **cert-manager `Vault` ClusterIssuer** requests certs from the PKI role, stores them as `kubernetes.io/tls` secrets, and **auto-renews at ⅔ lifetime**. Annotating the Gateway (`cert-manager.io/cluster-issuer: vault-issuer`) makes cert-manager create one Certificate per listener automatically (gateway-shim). Envoy hot-reloads on secret change. Auth to Vault: **JWT/OIDC using the EKS OIDC issuer** (short-lived SA tokens, no stored credentials) or Kubernetes auth; cert-manager ≥1.21 also supports AWS IAM auth to Vault.
- **If the Vault entries are static/imported vendor certs (KV engine):** cert-manager cannot "issue" from KV. Then **External Secrets Operator** (or HashiCorp's Vault Secrets Operator) syncs the KV path into a `kubernetes.io/tls` secret on a `refreshInterval` — rotation in Vault propagates automatically. (Renewal of the vendor cert itself remains a human/vendor process, exactly as today.)

**Action item for the Cloud team:** confirm whether the Vault path is a PKI engine or KV. Both paths kill the Lambda and the daily ACM import; PKI additionally automates renewal end-to-end.

### D4 — Compute: Karpenter

Karpenter v1 APIs (`NodePool`, `EC2NodeClass`, `NodeClaim`) are GA and stable (current ~v1.14). Chosen over Cluster Autoscaler because: no node-group-per-shape sprawl (direct EC2 Fleet provisioning from the full instance catalog), pods drive node right-sizing, **consolidation** actively replaces under-utilised nodes with cheaper ones, and Spot is handled natively (price-capacity-optimised allocation + SQS interruption queue; do not run Node Termination Handler alongside).

**EKS Auto Mode** was evaluated (managed Karpenter + managed add-ons) and **excluded: it does not allow a custom CNI**, which conflicts with D1. Revisit only if the Cilium decision changes.

Production layout per cluster:

- Karpenter controller on a **small static managed node group** (2 nodes, on-demand) — never on Karpenter-managed capacity.
- **NodePools:** `system` (critical add-ons, on-demand, tainted), `general` (broad instance families, Spot+OD, `consolidationPolicy: WhenEmptyOrUnderutilized`), and **optional team-dedicated pools** created via `teams.yaml` for teams with special/noisy workloads — fenced with taints so only tolerating pods land there. Mutually exclusive pools (avoid random selection when several match).
- Guardrails: `spec.limits` (CPU/mem ceiling) per NodePool; **disruption budgets** (e.g. ≤10% nodes, drift allowed only in maintenance windows); AMIs **pinned** (`al2023@vYYYYMMDD`, never `@latest`) — AMI bumps roll via drift, tested in dev first; `expireAfter` 720h for node hygiene. Prefix delegation from D1 governs max-pods.

### D5 — Multi-tenancy: namespaces with quotas by default

Each team receives namespace(s) provisioned exclusively through the platform (D8) — never hand-created — always containing:

**1. ResourceQuota** (default deny of over-consumption; tiers S/M/L in `teams.yaml`):

```yaml
apiVersion: v1
kind: ResourceQuota
metadata: {name: team-quota, namespace: team-a}
spec:
  hard:
    requests.cpu: "40"          # tier M example
    requests.memory: 160Gi
    limits.cpu: "80"
    limits.memory: 320Gi
    pods: "200"
    services: "50"
    persistentvolumeclaims: "20"
    requests.storage: 500Gi
    count/loadbalancers.services: "0"   # no team-owned NLBs — shared Gateway only
```

**2. LimitRange** — per-container defaults so unspecified pods get sane requests (also required for Karpenter bin-packing quality):

```yaml
apiVersion: v1
kind: LimitRange
metadata: {name: defaults, namespace: team-a}
spec:
  limits:
  - type: Container
    defaultRequest: {cpu: 100m, memory: 128Mi}
    default: {cpu: "1", memory: 1Gi}
    max: {cpu: "8", memory: 32Gi}
```

**3. Default-deny CiliumNetworkPolicy** + allow rules: intra-namespace, DNS, the `gateway` namespace (ingress), and observability scraping. Cross-team traffic requires an explicit, PR-reviewed policy. Cilium adds L7/FQDN policy where needed (use sparingly — L7 path costs throughput).

**4. Kyverno guardrails** (cluster-wide): every namespace must carry team/cost labels; quota/limitrange may not be deleted by tenants; images only from approved registries; no `hostNetwork`/privileged for tenant pods.

Priority classes: platform components > team production > team batch, so quota pressure never evicts the platform.

### D6 — How users connect to their namespace

Mechanism: **EKS access entries** (authentication mode `API`) — the GA replacement for the `aws-auth` ConfigMap. Flow:

1. Engineer logs into the IdP (ADFS — SAML 2.0 federation) and assumes their **team's federated IAM role** (exists today).
2. Terraform creates, per cluster, one **access entry** per team role:
   `principal = arn:...:role/team-a-eks`, `type = STANDARD`, `kubernetes-groups = ["team-a"]`.
3. GitOps lays down RBAC per team namespace: `RoleBinding` of group `team-a` → built-in `admin` ClusterRole (namespace-scoped) — full control **inside** their namespace, invisible elsewhere. A cluster-wide read-only view (excluding Secrets) can be granted via the AWS-managed `AmazonEKSViewPolicy` associated to the same entry with cluster scope, so teams can see nodes/events while mutating only their own namespace.
4. User setup is one command:
   ```
   aws eks update-kubeconfig --region eu-west-1 --name prod --role-arn arn:aws:iam::<acct>:role/team-a-eks
   ```
   kubectl then authenticates via the exec plugin (`aws eks get-token`) — no long-lived credentials.

**Audit:** leave access-entry usernames auto-generated — the STS **session name (IdP username) propagates into the Kubernetes audit log** and correlates with CloudTrail `AssumeRoleWithSAML/WithWebIdentity` events. Limits are comfortable (3,000 entries/cluster; we need ~30). Cloud team roles get `AmazonEKSClusterAdminPolicy`. Break-glass: access entries are AWS-API objects, so broken in-cluster RBAC is always recoverable from AWS.

### D7 — Workload identity: EKS Pod Identity, one role per team

**Question asked: can one IAM role be used by multiple service accounts? Yes — explicitly.** A Pod Identity **association** maps (cluster, namespace, service account) → role; any number of associations may reference the **same role**, across namespaces and clusters, with **no trust-policy changes** — the trust policy is a single generic statement (`Principal: pods.eks.amazonaws.com`, `sts:AssumeRole` + `sts:TagSession`), unlike IRSA where each SA is pinned in the trust policy (and hits the 2048-char trust-policy ceiling at ~4 SAs). Each SA maps to exactly one role; roles fan out to many SAs. Quota: 5,000 associations/cluster.

**Proposed role strategy — this is the fix for today's role sprawl:**

- **Default: one IAM role per team per environment** (e.g. `team-a-app-dev`), associated to the service accounts of all that team's services. Hundreds of service roles collapse to ~25 team roles per env. Adding a permission = one policy edit.
- **Scoping without extra roles — ABAC:** Pod Identity automatically attaches session tags (`eks-cluster-name`, `kubernetes-namespace`, `kubernetes-service-account`, `kubernetes-pod-name`) to every credential. Policies on the shared role use them, e.g.:
  ```json
  {
    "Effect": "Allow",
    "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::app-data/${aws:PrincipalTag/kubernetes-namespace}/*"
  }
  ```
  so one role yields **different effective permissions per namespace/SA**. Optionally harden the trust policy with `aws:RequestTag/kubernetes-namespace` conditions to pin which namespaces may assume it.
- **Exception path:** genuinely sensitive services (payments, KMS-heavy) get a dedicated role — a deliberate, per-case decision recorded in `teams.yaml`, not the default.
- **Mechanics:** `eks-pod-identity-agent` EKS add-on (DaemonSet); associations are plain AWS API objects managed by **Terraform** (no SA annotations, clean Cloud-team/IAM separation); SDKs newer than early-2024 pick credentials up with zero code change; no STS calls from pods (no throttling). Cross-account access is GA via target roles if ever needed.
- **Where IRSA remains:** nothing in this design — Pod Identity covers it (cert-manager included). IRSA would only return for Fargate/Windows workloads, which we do not plan.

### D8 — Provisioning & deployment automation (the "no huge complexity" answer)

Principle: **Terraform creates the clusters and everything AWS-side; Argo CD (GitOps) owns everything inside the cluster; one `teams.yaml` file per cluster is the single source of truth both layers read.** Nobody clicks in the console; adding a team is one PR.

**Layer 1 — Terraform (Cloud team).** One thin root module per cluster wrapping a shared internal `eks-platform` module:
- VPC and subnets (pods live on Cilium's cluster-internal pool, so no secondary CIDR is needed), S3/ECR/STS endpoints.
- EKS cluster (authentication mode `API`) created with **`bootstrap_self_managed_addons = false`** — the cluster comes up with *no* aws-node, kube-proxy, or CoreDNS pre-installed, so Cilium is installed first-boot rather than ripped out of a running default. Bootstrap order per cluster:
  1. `aws_eks_cluster` with `bootstrap_self_managed_addons = false` (supported by the AWS provider and `terraform-aws-modules/eks` v20+).
  2. Helm-install **Cilium** against the empty control plane: `kubeProxyReplacement=true`, `k8sServiceHost/k8sServicePort` pointed at the EKS API endpoint (mandatory — with no kube-proxy there is no in-cluster `kubernetes` Service routing yet), cluster-pool IPAM CIDR, `cni.exclusive=true`.
  3. EKS add-ons: **CoreDNS** and **`eks-pod-identity-agent`** (their pods stay Pending until step 4).
  4. Managed node group for Karpenter/system with the startup taint **`node.cilium.io/agent-not-ready=true:NoExecute`** — Cilium removes it per node once the agent is ready, so nothing schedules before networking works. Karpenter `NodePool`s carry the same taint as `startupTaints`.
  5. Argo CD bootstrap → Layer 2 takes over. (Full step-by-step runbook with Terraform/YAML: **Appendix B**.)
- IAM: platform component roles, **team app roles + Pod Identity associations**, **access entries** (team role → group) — all generated `for_each` over `teams.yaml`.
- Karpenter controller infra (IAM, SQS interruption queue).
- **Argo CD bootstrap** — the only Helm release Terraform ever does — pointed at the platform repo. Terraform then stops managing in-cluster state (avoids the classic drift/dependency pain of driving Helm/manifests through Terraform).
- CI: plan on PR, apply on merge (Atlantis / Terraform Cloud / pipeline of choice).

**Layer 2 — Platform GitOps (Cloud team, one repo, all 12 clusters).** Argo CD **app-of-apps** installs core add-ons (Cilium, Karpenter NodePools, Envoy Gateway + shared Gateway, cert-manager + Vault issuer, external-dns, AWS LBC, Kyverno, Datadog) from per-env values — change once, promote dev → staging → prod. **Namespace vending:** an ApplicationSet iterates `teams.yaml` and stamps out, per team: Namespace, ResourceQuota, LimitRange, network policies, RoleBindings, ServiceAccounts, Argo `AppProject`. One Argo CD **per cluster** (no cross-cluster blast radius or central SPOF); its resource consumption is trivial versus the isolation gained.

**Layer 3 — Team GitOps (self-service).** Each team gets an Argo `AppProject` constrained to its namespace(s) and allowed resource kinds. Teams own their manifests (Helm/Kustomize); CI builds → ECR → bump tag in Git → Argo syncs. Routes (`HTTPRoute`/`GRPCRoute`), SAs, scaling — all team-side, all inside the quota/policy fence.

```yaml
# teams.yaml (excerpt) — read by Terraform AND by the ApplicationSet
teams:
  - name: team-a
    namespaces: [team-a]
    quotaTier: M
    iamRole: team-a-app          # Pod Identity role (shared across the team's SAs)
    accessRole: team-a-eks       # federated role for humans
    dedicatedNodePool: false
```

*Why Argo CD over Flux:* better multi-tenancy story for this shape (AppProjects as tenant guardrails, ApplicationSets for vending, UI that product teams can be given read access to). Flux is a respectable alternative; Terraform-managed Helm for everything is explicitly rejected (state drift, ordering, and the Cloud team becomes the deploy bottleneck again).

---

## 5. Migration plan

**Phase 0 — Foundations (2–3 weeks):** ratify D1 (irreversible), confirm Vault PKI vs KV (D3), build the `eks-platform` Terraform module + platform repo, stand up dev cluster in one region, validate the full chain: Cilium overlay (incl. egress to S3/RDS/on-prem via masquerade, webhook `hostNetwork` convention) → NLB+Envoy Gateway → Vault-issued TLS → gRPC + host-routing → Pod Identity → quotas.

**Phase 1 — Pilot (3–4 weeks):** migrate 2–3 friendly teams' dev workloads. Pattern per service: deploy to EKS alongside ECS → weighted Route 53 (or client-config) shift 10→50→100% → decommission ECS service. Produce the migration runbook + a manifest starter kit (ECS task-def → Deployment/Service/HTTPRoute translation, incl. quotas-aware requests).

**Phase 2 — Dev at scale (4–8 weeks):** all teams to dev clusters, all 4 regions (pure Terraform/GitOps replication). Cert Lambda disabled in dev. Teams validate quotas, access, Pod Identity.

**Phase 3 — Staging, then prod (8–12 weeks):** same runbook per region; prod cutovers per team with weighted shifting and instant DNS rollback. ECS clusters decommissioned per team after a 2-week soak; cert Lambda retired when the last ALB dies.

**Exit criteria per environment:** zero ECS services, Lambda deleted, on-call runbooks updated, teams self-serving for ≥2 weeks without Cloud-team tickets.

---

## 6. Risks and mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| Cilium not AWS-supported on EC2 nodes | CNI incidents fall to us/community | Isovalent Enterprise subscription for prod; pin AWS-ecosystem-tested versions; dev/staging soak every upgrade |
| CNI/IPAM choice is irreversible per cluster | Cluster rebuild if wrong | D1 decision gate before first build; validated in Phase 0 with production-shaped traffic |
| Shared Gateway = shared fate for north-south | One bad config affects many teams | Teams can only touch Routes (not Gateway/listeners); Kyverno validates; Envoy Gateway per-listener isolation; canary listener changes in dev first |
| Noisy neighbour inside shared clusters | Team A starves Team B | Quotas + LimitRanges by default (D5), priority classes, optional dedicated NodePools |
| Quota too tight at cutover | Migration friction | Size tiers from current ECS utilisation (Container Insights export) + 40% headroom; tier bump = 1-line PR |
| gRPC/PP edge cases through NLB passthrough | Broken clients | Phase 0 validates gRPC streaming, PP health checks, keep-alives; documented `ClientTrafficPolicy` baseline |
| Vault outage blocks cert issuance | Renewal failures | Certs are renewed at ⅔ lifetime — hours of Vault downtime are absorbed; alert on Certificate `Ready=False` |
| Team Kubernetes skill gap | Slow adoption, misconfig | Starter kit + golden-path templates, office hours during Phases 1–2, Argo CD UI read access |

---

## 7. Summary of what the Cloud team stops doing

- Operating 100+ ECS clusters and ALBs → 12 clusters, 12–24 NLBs.
- Maintaining the certificate Lambda and ACM imports → cert-manager renewals, alerted, hands-off.
- Editing hundreds of per-service IAM roles → ~25 per-team roles with ABAC-scoped policies.
- Hand-provisioning team infrastructure → `teams.yaml` PR: namespace, quotas, RBAC, IAM, Pod Identity, Argo project — all generated.

---

## Appendix A — Verified facts (July 2026) and sources

- **Pod Identity role reuse:** AWS docs confirm one role ↔ many associations with a single generic trust policy; session tags (`eks-cluster-name`, `kubernetes-namespace`, `kubernetes-service-account`) enable ABAC; 5,000 associations/cluster; no Fargate/Windows support. (docs.aws.amazon.com/eks: pod-identities, pod-id-role, pod-id-abac, service-accounts)
- **Cilium on EKS:** VPC CNI is the only AWS-supported CNI on EC2 nodes; Cilium officially supported on Hybrid Nodes only (AWS-built images, VXLAN+cluster-pool config). Overlay = zero VPC IPs, but unroutable pods (webhooks `hostNetwork`, no LB IP-targets, no SGPP). ENI mode supports secondary-CIDR subnets + prefix delegation. VPC-CNI→Cilium live migration is documented; IPAM mode switch is not. (docs.cilium.io: routing/ipam/eni/migration; docs.aws.amazon.com/eks: alternate-cni-plugins, hybrid-nodes-cni, custom-networking)
- **Gateway API:** AWS LBC v3 GA (Jan 2026) — but Gateway `certificateRefs` unsupported, ACM required; NLB has no SNI routing. Envoy Gateway v1.8 GA, full GRPCRoute, cert-manager secrets + hot reload, PROXY protocol via ClientTrafficPolicy. Cilium GW conforms to Gateway API v1.4.x with open EKS issues. GRPCRoute standard since Gateway API v1.1; TLSRoute standard since v1.5. ingress-nginx retired March 2026; Ingress API frozen, not removed. (kubernetes-sigs.github.io/aws-load-balancer-controller, gateway.envoyproxy.io, docs.cilium.io, kubernetes.io blog 2025-11-11 / 2026-01-29)
- **cert-manager:** v1.21 (Jul 2026); Vault issuer = PKI engine issue + auto-renew into `kubernetes.io/tls` secrets; gateway-shim creates Certificates from Gateway annotations; Vault auth via JWT/OIDC (EKS issuer), Kubernetes auth, or (new) AWS IAM. Static KV certs → External Secrets Operator / Vault Secrets Operator sync. (cert-manager.io, external-secrets.io, developer.hashicorp.com/vault)
- **Access entries:** GA, `API` auth mode, role → `kubernetesGroups` mapping, namespace-scopable AWS-managed policies, 3,000 entries/cluster, session name in audit logs. (docs.aws.amazon.com/eks: access-entries, creating-access-entries, access-policy-permissions)
- **Karpenter:** v1 APIs GA (v1.0, Aug 2024; ~v1.14 current); consolidation, Spot interruption queue, disruption budgets; controller on static capacity. EKS Auto Mode = managed Karpenter but **no custom CNI** → excluded. (karpenter.sh, docs.aws.amazon.com/eks/best-practices)

## Appendix B — Cluster bootstrap runbook (control plane → Cilium → Karpenter)

Order matters because of two chicken-and-egg constraints: (a) no pod can run before the CNI exists, and (b) **Karpenter cannot provision the node it runs on** — so a minimal static node group bridges the gap. Everything below is Terraform/Helm; steps 1–6 live in the per-cluster root module, step 7 hands over to GitOps.

### Step 1 — Control plane only, no default networking components

```hcl
resource "aws_eks_cluster" "this" {
  name     = "prod-euw1"
  version  = "1.33"
  role_arn = aws_iam_role.cluster.arn

  bootstrap_self_managed_addons = false        # ← no aws-node, no kube-proxy, no CoreDNS
  access_config { authentication_mode = "API" }
  vpc_config { subnet_ids = local.private_subnet_ids }
}
```

(With `terraform-aws-modules/eks` v20+: `bootstrap_self_managed_addons = false`, `authentication_mode = "API"`.) Also created here: access entries (Cloud team admin + per-team from `teams.yaml`), the Karpenter controller/node IAM roles, the SQS interruption queue + EventBridge rules, and Pod Identity associations (Karpenter, AWS LBC, external-dns, …).

The cluster is now `ACTIVE` with an empty data plane and **no CNI** — exactly what we want.

### Step 2 — Install Cilium against the empty control plane

```hcl
resource "helm_release" "cilium" {
  name       = "cilium"
  repository = "https://helm.cilium.io/"
  chart      = "cilium"
  version    = "1.19.x"                        # pin exact tested version
  namespace  = "kube-system"

  values = [yamlencode({
    cni  = { exclusive = true }
    ipam = {
      mode     = "cluster-pool"
      operator = { clusterPoolIPv4PodCIDRList = ["10.244.0.0/16"] }  # non-routable, non-overlapping with VPC/corp
    }
    kubeProxyReplacement = true
    # Mandatory with no kube-proxy: Cilium must find the API server itself
    k8sServiceHost = replace(aws_eks_cluster.this.endpoint, "https://", "")
    k8sServicePort = 443
    hubble = { enabled = true, relay = { enabled = true } }
    operator = {
      replicas    = 2
      tolerations = [{ key = "node.cilium.io/agent-not-ready", operator = "Exists" }]
    }
  })]
  depends_on = [aws_eks_cluster.this]
}
```

All Cilium pods sit **Pending** — there are no nodes. Expected; do not troubleshoot.

### Step 3 — EKS add-ons (still no nodes)

```hcl
resource "aws_eks_addon" "coredns"      { cluster_name = ..., addon_name = "coredns" }
resource "aws_eks_addon" "pod_identity" { cluster_name = ..., addon_name = "eks-pod-identity-agent" }
```

Note what is *absent*: no `vpc-cni`, no `kube-proxy` add-on — ever.

### Step 4 — Bootstrap managed node group (the bridge)

```hcl
module "system_mng" {
  # 2 × on-demand (e.g. m6i.large), min 2 / max 3, across 2 AZs
  labels = { "node-role" = "system" }
  taints = [{
    key    = "node.cilium.io/agent-not-ready"
    value  = "true"
    effect = "NO_EXECUTE"          # Cilium agent removes this per node once ready
  }]
}
```

Sequence on boot: node joins tainted → Cilium DaemonSet (tolerates everything) starts → agent becomes ready and **removes the taint** → CoreDNS, cilium-operator, pod-identity-agent schedule. This node group permanently hosts Karpenter, and nothing else needs to (Karpenter's own `nodeSelector: node-role: system`).

**Verify before proceeding:** `cilium status --wait` (or `kubectl -n kube-system exec ds/cilium -- cilium-dbg status`) shows KubeProxyReplacement: True, IPAM cluster-pool; `kubectl get nodes` Ready; CoreDNS Running with a `10.244.x.x` IP; a test pod can resolve DNS and `curl` an S3 endpoint (validates masquerade egress).

### Step 5 — Karpenter controller

```hcl
resource "helm_release" "karpenter" {
  name       = "karpenter"
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter"
  version    = "1.x.y"                         # pin exact tested version
  namespace  = "karpenter"
  values = [yamlencode({
    settings     = { clusterName = aws_eks_cluster.this.name, interruptionQueue = aws_sqs_queue.karpenter.name }
    nodeSelector = { "node-role" = "system" }  # never on Karpenter-managed capacity
    replicas     = 2
  })]
}
```

Credentials via a Pod Identity association on the `karpenter/karpenter` service account (fallback IRSA if the pinned chart version has issues with it).

### Step 6 — EC2NodeClass + NodePools (first workload capacity)

```yaml
apiVersion: karpenter.k8s.aws/v1
kind: EC2NodeClass
metadata: {name: default}
spec:
  amiSelectorTerms: [{alias: al2023@v20260701}]      # pinned, never @latest
  role: KarpenterNodeRole-prod-euw1
  subnetSelectorTerms:       [{tags: {"karpenter.sh/discovery": "prod-euw1"}}]
  securityGroupSelectorTerms: [{tags: {"karpenter.sh/discovery": "prod-euw1"}}]
  metadataOptions: {httpTokens: required, httpPutResponseHopLimit: 2}
---
apiVersion: karpenter.sh/v1
kind: NodePool
metadata: {name: general}
spec:
  template:
    spec:
      nodeClassRef: {group: karpenter.k8s.aws, kind: EC2NodeClass, name: default}
      startupTaints:                                  # same Cilium gate as the MNG
        - {key: node.cilium.io/agent-not-ready, value: "true", effect: NoExecute}
      requirements:
        - {key: karpenter.sh/capacity-type, operator: In, values: [spot, on-demand]}
        - {key: kubernetes.io/arch,         operator: In, values: [amd64, arm64]}
        - {key: karpenter.k8s.aws/instance-category, operator: In, values: [c, m, r]}
        - {key: karpenter.k8s.aws/instance-generation, operator: Gt, values: ["5"]}
  disruption: {consolidationPolicy: WhenEmptyOrUnderutilized, consolidateAfter: 1m}
  limits: {cpu: "500", memory: 2000Gi}
```

**Smoke test:** deploy 5 replicas of a `pause` image with real requests → a NodeClaim appears, the node joins tainted, Cilium readies it, taint drops, pods go Running with overlay IPs → scale to 0 → consolidation removes the node. That closes the loop: *the first "real" pods come alive on Karpenter capacity, exactly as you recapped.*

### Step 7 — Argo CD bootstrap and handover

Terraform's final act: Helm-install Argo CD (onto system/general capacity) pointed at the platform repo. Everything else — Gateway API CRDs, Envoy Gateway + NLB, cert-manager + Vault issuer, external-dns, AWS LBC, Kyverno, Datadog, namespace vending — arrives as Argo applications (Layer 2, section D8). From here on, Terraform only touches AWS-side resources; in this design the NodeClass/NodePool manifests of step 6 also move into the platform repo so day-2 changes are GitOps, with Terraform applying them only for first boot.

> **Ordering caveat:** steps 2, 5, 7 use the Helm provider against a cluster created in the same apply. This works with explicit `depends_on`, but the cleaner production pattern is two Terraform stages (`cluster` then `platform-bootstrap`) or a `-target`ed first apply — one-line Makefile/CI wrapper, documented in the module README.

## Appendix C — Decision gates for the review meeting

1. **D1 ratification:** Cilium overlay (recommended; reference-proven, satisfies egress-only requirements) vs ENI + 100.64 secondary CIDR (only if direct-to-pod ingress ever becomes a requirement) — irreversible per cluster.
2. **D3 input:** Vault PKI engine or static KV? (Determines cert-manager-issuer vs ESO-sync variant.)
3. Isovalent Enterprise support subscription for prod clusters — yes/no.
4. Quota tier sizes (S/M/L) — derive from ECS Container Insights export.
5. GitOps engine confirmation (Argo CD recommended) and repo layout ownership.
