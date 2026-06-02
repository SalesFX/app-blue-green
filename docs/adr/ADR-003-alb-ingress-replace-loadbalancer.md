# ADR-003: Replace type: LoadBalancer with ALB via Kubernetes Ingress

## Status

Accepted

## Context

`k8s/service.yaml` currently declares `type: LoadBalancer` (line 22) with the annotation
`service.beta.kubernetes.io/aws-load-balancer-type: "alb"` (line 6). This configuration
is silently non-functional against the `devops-ia-production` cluster.

The annotation `service.beta.kubernetes.io/aws-load-balancer-type: "alb"` is evaluated
exclusively by the **AWS Load Balancer Controller** (LBC) webhook — but only when the
resource kind is `Ingress`. When the resource kind is `Service` with `type: LoadBalancer`,
the annotation is read by the **in-tree Kubernetes cloud provider controller** (CCM), not
by the LBC. The CCM does not understand the `alb` value and ignores it, falling back to
provisioning a Classic Load Balancer or failing entirely on EKS clusters where the
in-tree CCM has been disabled in favour of the cloud-controller-manager out-of-tree
provider. The net result is that the `Service` will remain in `Pending` state indefinitely,
or produce a CLB that has no health check alignment with the pods, no ALB HTTP routing
semantics, and no path to TLS via ACM.

Additional problems in the current `service.yaml`:

- Line 9: `service.beta.kubernetes.io/aws-load-balancer-ssl-ports: "443"` is also an
  in-tree annotation and is ignored by the LBC. Port 443 is declared in the Service spec
  (lines 18-21) but no TLS termination is wired — the backend receives raw TCP on port 5000
  regardless. This was flagged in the known-issues table (severity: High) and partially
  addressed by ADR-001, which recommended removing the 443 port entry until cert-manager
  is deployed. The Ingress path provides a cleaner remediation: TLS is addable via
  `alb.ingress.kubernetes.io/certificate-arn` as a single annotation with no cert-manager
  dependency.
- The `service.beta.kubernetes.io/aws-load-balancer-scheme: "internet-facing"` annotation
  (line 7) is likewise ignored on a `Service` resource by the LBC.

The AWS Load Balancer Controller **is** provisioned on the cluster. Evidence:
`04-addons-stack-ai/aws-lbc.helm.tf` deploys the `aws-load-balancer-controller` Helm
chart from `https://aws.github.io/eks-charts` into `kube-system`, with IRSA configured
via `serviceAccount.annotations.eks.amazonaws.com/role-arn` (line 27-29 of that file).
The controller is watching for `Ingress` resources with `ingressClassName: alb` — not for
`Service` resources with the legacy annotation.

There is one outstanding prerequisite documented in ADR-002 (Terraform Changes Required
section): the public and private subnets in `01-networking-stack-ai` are missing the tag
`kubernetes.io/cluster/devops-ia-production: owned`. The LBC subnet auto-discovery
algorithm requires **both** `kubernetes.io/role/elb: "1"` **and**
`kubernetes.io/cluster/<cluster-name>: owned` to be present. The role tag exists; the
cluster tag does not. Without it, the Ingress controller will log
`failed to discover subnets: no subnets found` and the `Ingress` object will stay
`Pending`. This tag must be applied before any Ingress resource is created.

## Decision

Replace `k8s/service.yaml` `type: LoadBalancer` with `type: ClusterIP`, and introduce a
new `k8s/ingress.yaml` resource of `kind: Ingress` with `ingressClassName: alb`. The LBC
will provision and manage the ALB. The Service becomes cluster-internal only; the Ingress
is the sole external entry point.

The decision to use ALB over NLB is taken because:

1. The LBC is already installed and configured for ALB (Ingress-based) use.
2. ALB operates at Layer 7 and supports path-based routing, host-based routing, HTTP-to-HTTPS
   redirect, and native ACM TLS termination — all of which are needed or likely needed as the
   demo evolves.
3. NLB via the in-tree controller would work with `type: LoadBalancer` and the annotation
   `service.beta.kubernetes.io/aws-load-balancer-type: "external"` (LBC v2.x NLB mode), but
   NLB operates at Layer 4 — no HTTP-level health checks, no routing rules, and TLS
   termination requires additional configuration. Given LBC is installed, ALB is the
   correct tool.

### Minimum required annotations on the Ingress resource

```yaml
alb.ingress.kubernetes.io/scheme: internet-facing
alb.ingress.kubernetes.io/target-type: ip
alb.ingress.kubernetes.io/healthcheck-path: /health
```

- `scheme: internet-facing` — provisions the ALB in the public subnets.
- `target-type: ip` — registers pod IPs directly in the ALB target group (not node port).
  Required because EKS uses VPC CNI; pod IPs are routable within the VPC. Using `instance`
  mode requires a `NodePort` service and introduces an extra hop via kube-proxy.
- `healthcheck-path: /health` — aligns the ALB health check with the existing liveness and
  readiness probes already defined in `blue-deployment.yaml` (lines 33-48) and
  `green-deployment.yaml` (lines 33-48).

### Subnet tagging prerequisite

Before applying the Ingress manifest, the Terraform change described in ADR-002 (Stack 01
section) must be applied: add `kubernetes.io/cluster/devops-ia-production: owned` to
public subnet resources in `01-networking-stack-ai`. This is a non-negotiable prerequisite.
The Ingress will silently hang in `Pending` state until this tag exists.

### TLS path (future, no cert-manager required)

When TLS is needed, add to the Ingress annotations:

```
alb.ingress.kubernetes.io/certificate-arn: arn:aws:acm:<region>:<account>:certificate/<id>
alb.ingress.kubernetes.io/ssl-redirect: "443"
```

This eliminates the cert-manager dependency identified in the known-issues table
(`k8s/service.yaml` line 9, severity: High). ACM handles certificate provisioning and
renewal out-of-band.

## Consequences

### Positive
- Eliminates the silent misconfiguration in `service.yaml` lines 6-9 where ALB annotations
  are ignored by the in-tree controller
- ALB target-type `ip` removes the NodePort hop; traffic flows directly from ALB to pod IP
- Future TLS via ACM annotation is a one-line change with no cluster-side certificate
  management
- ALB access logs can be enabled via annotation for audit and observability
- Ingress resource is version-controlled alongside Deployments — no out-of-band console
  changes required to route traffic

### Negative / Trade-offs
- Adds a hard dependency on the LBC being healthy in `kube-system`. If the LBC pod
  crashes, Ingress reconciliation halts — newly deployed Ingresses will not provision
  until the LBC recovers. The current `aws-lbc.helm.tf` sets `replicaCount: 1` (line 30),
  which means a single LBC pod crash causes a control-plane gap. Increasing to 2 replicas
  with a PodDisruptionBudget is recommended but is out of scope for this ADR.
- ALB provisioning takes 30-90 seconds after Ingress creation. The first deployment of
  a new environment will experience a longer readiness window than the legacy CLB approach.
- ALB is billed per LCU-hour in addition to per-hour. For a low-traffic demo this is
  negligible, but it is an ongoing AWS cost that did not exist with the in-tree CLB.
- The `spec.selector` patch on `blue-green-service` (the current traffic switch mechanism
  described in ADR-001) is no longer the routing mechanism. Traffic routing now lives in
  the Ingress rules pointing at `blue-green-service`. The blue-green switch must be
  re-examined: with `type: ClusterIP` and a single Ingress, the selector patch on the
  Service still works for environment switching, but this interaction must be explicitly
  tested.

### Risks if not addressed
- The current `type: LoadBalancer` with `alb` annotation will provision a CLB (or fail
  entirely), not an ALB. Traffic to port 443 listed in the Service spec (lines 18-21)
  arrives at the pod unencrypted — the annotation claiming SSL termination is silently
  ignored.
- Port 443 open in the Service spec with no actual TLS creates a false sense of encrypted
  traffic. Clients connecting to 443 will receive an unencrypted response or a TLS
  handshake failure, depending on whether the CLB performs SSL offload.

## Alternatives Considered

### Option A: NLB via AWS Load Balancer Controller (type: LoadBalancer + LBC NLB mode)
- **Description:** Keep `type: LoadBalancer` but change the annotation to
  `service.beta.kubernetes.io/aws-load-balancer-type: "external"` and
  `service.beta.kubernetes.io/aws-load-balancer-nlb-target-type: "ip"`. The LBC v2.x
  supports NLB provisioning via Service resources in this mode.
- **Why rejected:** NLB operates at Layer 4. No HTTP-level routing, no ACM TLS
  termination without additional Target Group configuration, no HTTP-to-HTTPS redirect
  without a Lambda function. Given that the LBC is already installed and the app serves
  HTTP, ALB is the appropriate Layer 7 tool. NLB would require more configuration to
  reach the same functionality.

### Option B: Istio Gateway + VirtualService
- **Description:** Install Istio ingress gateway and use `VirtualService` resources for
  traffic routing with weight-based blue-green splits.
- **Why rejected:** Istio adds a full service mesh control plane (istiod, envoy sidecars,
  CRDs) to a demo cluster. Operational overhead is disproportionate. Istio is the correct
  answer if the team needs mTLS between services, fine-grained observability, or
  progressive delivery — none of which are current requirements.

### Option C: Retain type: LoadBalancer, fix annotation to use correct in-tree NLB syntax
- **Description:** Change annotation to `service.beta.kubernetes.io/aws-load-balancer-type: "nlb"`
  to trigger actual CLB/NLB provisioning by the in-tree controller.
- **Why rejected:** The in-tree cloud provider controller is deprecated. On EKS 1.24+,
  the recommendation from AWS is to use the LBC for all load balancer provisioning. Using
  the in-tree controller now creates a migration burden later. Additionally, this option
  does not solve the TLS problem identified in the service.yaml.

## Implementation Notes

- **Implemented by:** devops-senior-engineer
- **Date:** 2026-06-02
- **Files changed:**
  - `k8s/service.yaml` — `type: LoadBalancer` replaced with `type: ClusterIP`; all `service.beta.kubernetes.io/aws-load-balancer-*` annotations removed; port 443 entry removed; namespace added
  - `k8s/ingress.yaml` — new file; `kind: Ingress` with `ingressClassName: alb`, `scheme: internet-facing`, `target-type: ip`, `healthcheck-path: /health`, and threshold annotations
  - `01-networking-stack-ai/vpc.public-subnets.tf` — added `kubernetes.io/cluster/devops-ia-production = "owned"` tag (prerequisite for LBC subnet auto-discovery)
  - `01-networking-stack-ai/vpc.private-subnets.tf` — same tag added
- **Note:** Subnet tag change requires `terraform apply` on Stack 01 before the Ingress will provision successfully.

## Security Review

- **Reviewed by:** devsecops-senior-engineer
- **Date:** 2026-06-02
- **Findings:**
  - MEDIUM: Ingress (`k8s/ingress.yaml`) has no TLS annotation (`alb.ingress.kubernetes.io/certificate-arn`) and no HTTP-to-HTTPS redirect (`alb.ingress.kubernetes.io/ssl-redirect: "443"`). All traffic is served over plain HTTP from the ALB. The ADR correctly defers TLS to a follow-up, but this must be tracked — plaintext HTTP to an internet-facing ALB means all application data is transmitted unencrypted in transit. Blocker for any production data.
  - MEDIUM: No `alb.ingress.kubernetes.io/inbound-cidrs` annotation restricting which source IPs can reach the ALB. The ALB is `internet-facing` with no IP allowlist, meaning it accepts connections from `0.0.0.0/0`. Acceptable for a public demo; must be restricted before handling any sensitive data.
  - LOW: No WAF (`alb.ingress.kubernetes.io/wafv2-acl-arn`) attached to the ALB. For a demo project this is acceptable, but the absence should be documented — an ALB without WAF has no protection against Layer 7 attacks (SQL injection, path traversal) before they reach the pods.
  - POSITIVE: Silent misconfiguration (LoadBalancer type with ignored ALB annotation) correctly resolved. Target-type ip eliminates NodePort hop and associated kube-proxy attack surface. Health check path aligned to /health endpoint.
- **Final status:** Accepted
