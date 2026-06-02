# ADR-001: Blue-Green Traffic Switch via kubectl patch on Service selector

## Status

Accepted

## Context

The current blue-green deployment uses two Kubernetes Deployments (`blue-deployment`, `green-deployment`) in the `blue-green-demo` namespace on AWS EKS. Traffic routing is done by patching the `spec.selector` of a single `LoadBalancer` Service (`blue-green-service`) to point to either `app: blue-app` or `app: green-app`.

The switch is currently performed in two ways:
1. Manually via `switch-deployment.sh` (line 26: `kubectl patch service blue-green-service`)
2. Inline in the Jenkins pipeline (`Jenkinsfile` line 87: `kubectl patch svc`)

**Known problems with the current approach:**
- The Service is of type `LoadBalancer` directly — no Ingress controller. This means traffic switching is all-or-nothing with no weight-based routing.
- The `kubectl patch` command in the Jenkinsfile (line 87) has no health verification of the *target* environment before the switch — it switches and then checks, creating a window of potential downtime.
- `switch-deployment.sh` has no pre-switch health check either.
- The `DEPLOY_ENV` value is baked into the Docker image at build time via `ARG DEPLOY_ENV` (Dockerfile line 13), meaning a single neutral image cannot serve both environments — two separate images must be built per release.
- The Service has TLS port 443 annotated (`service.beta.kubernetes.io/aws-load-balancer-ssl-ports: "443"`) but no certificate is managed — port 443 is open but unencrypted.

## Decision

Retain the `kubectl patch` selector approach as the primary traffic switch mechanism for simplicity and zero external dependencies, but add a mandatory pre-switch health check: the Jenkinsfile and `switch-deployment.sh` must verify that the *target* environment's pods are `Ready` before patching the Service selector.

Additionally, decouple `DEPLOY_ENV` from the image build — remove `ARG DEPLOY_ENV` from the Dockerfile and pass it as a runtime environment variable via the K8s Deployment manifest only.

Regarding TLS: remove the `service.beta.kubernetes.io/aws-load-balancer-ssl-ports: "443"` annotation and the port 443 entry from the Service until cert-manager is configured with an ACM certificate ARN. An open 443 port with no certificate is worse than no TLS at all — it creates a false sense of security. TLS termination will be addressed in a follow-up ADR once cert-manager is deployed to the cluster.

## Consequences

### Positive
- Zero-downtime switch is preserved
- No new infrastructure dependencies (no Ingress controller, no service mesh)
- Rollback remains instant: re-patch selector to previous environment
- Image becomes environment-neutral — one image, deployed to both blue and green with different env vars

### Negative / Trade-offs
- Still all-or-nothing routing — no canary or weighted split possible without an Ingress controller
- Pre-switch health check adds ~30s to pipeline execution time

### Risks if not addressed
- Without pre-switch health check: switching to a broken environment causes immediate production outage
- Without decoupling `DEPLOY_ENV` from image: two separate images must be scanned, stored, and tracked per release — doubles registry costs and complexity

## Alternatives Considered

### Option A: AWS ALB Ingress Controller with weighted routing
- **Description:** Replace `type: LoadBalancer` Service with an Ingress resource backed by AWS ALB Ingress Controller. Use annotation `alb.ingress.kubernetes.io/actions.blue-green` for weighted routing (e.g. 90/10 canary).
- **Why rejected:** Adds AWS Load Balancer Controller as a mandatory cluster dependency. Out of scope for a blue-green demo focused on simplicity. Recommended as a follow-up ADR once the base is solid.

### Option B: Istio VirtualService weight-based routing
- **Description:** Use Istio service mesh with VirtualService to split traffic by weight.
- **Why rejected:** Istio adds significant operational complexity. Not appropriate for this learning-focused project.

## Implementation Notes

- **Implemented by:** devops-senior-engineer
- **Date:** 2026-06-02
- **Files changed:**
  - `k8s/service.yaml` — changed to `type: ClusterIP`, removed all ALB annotations, removed port 443, added namespace
  - `k8s/ingress.yaml` — new file; ALB Ingress with `target-type: ip`, `healthcheck-path: /health`
  - `k8s/blue-deployment.yaml` — added namespace, securityContext (runAsUser 1001, readOnlyRootFilesystem), emptyDir /tmp volume
  - `k8s/green-deployment.yaml` — same changes as blue
  - `switch-deployment.sh` — added `set -euo pipefail`, pre-switch readiness check, replaced LoadBalancer URL lookup with Ingress hostname lookup
  - `jenkins/Jenkinsfile` — added DEPRECATED header, fixed EKS_CLUSTER and DOCKER_IMAGE, pre-switch health check added before selector patch
  - `.github/workflows/deploy.yml` — new file; health check before switch (kubectl wait + rollout status) before selector patch

## Security Review

- **Reviewed by:** devsecops-senior-engineer
- **Date:** 2026-06-02
- **Findings:** No critical findings. Pre-switch health check (kubectl wait + rollout status before selector patch) is correctly implemented in deploy.yml lines 67-77. Service is ClusterIP-only — no public exposure at the Service layer. Medium: no NetworkPolicy restricting ingress/egress (added as k8s/network-policy.yaml in this audit cycle). Low: imagePullPolicy not set (defaulting to IfNotPresent for non-latest tags — added Always to both deployments to prevent stale image reuse). The `kubectl patch` inline JSON in deploy.yml line 82 uses a literal string interpolation for `inputs.deploy_env`; any attacker able to trigger a `workflow_dispatch` with a crafted `deploy_env` value could attempt JSON injection — mitigated by the `type: choice` input restriction on line 9 which limits values to `blue` and `green` exclusively.
- **Final status:** Accepted
