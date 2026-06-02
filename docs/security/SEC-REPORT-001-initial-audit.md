# SEC-REPORT-001: Initial Security Audit — Blue-Green Demo Platform

| Field | Value |
|---|---|
| **Report ID** | SEC-REPORT-001 |
| **Auditor** | devsecops-senior-engineer |
| **Date** | 2026-06-02 |
| **Scope** | ADRs 001–005 implementation: GitHub Actions pipeline, Dockerfile, K8s manifests, Terraform Stack 03 (OIDC) |
| **Summary** | 0 Critical / 4 High / 7 Medium / 5 Low |

---

## Audit Scope

### Files Audited

| File | Purpose |
|---|---|
| `.github/workflows/deploy.yml` | Primary CI/CD pipeline |
| `jenkins/Jenkinsfile` | Deprecated legacy pipeline |
| `Dockerfile` | Container image build |
| `k8s/blue-deployment.yaml` | Blue environment Kubernetes Deployment |
| `k8s/green-deployment.yaml` | Green environment Kubernetes Deployment |
| `k8s/service.yaml` | ClusterIP Service |
| `k8s/ingress.yaml` | ALB Ingress |
| `devops-ia-terraform/03-ci-cd-stack-ai/oidc.iam.tf` | OIDC IAM role and ECR push policy |
| `devops-ia-terraform/03-ci-cd-stack-ai/oidc.tf` | AWS OIDC provider |
| `devops-ia-terraform/03-ci-cd-stack-ai/envs/production.tfvars` | OIDC configuration values |
| `devops-ia-terraform/02-eks-stack-ai/ecr.tf` | ECR repository definitions |
| `devops-ia-terraform/02-eks-stack-ai/eks.iam.tf` | EKS and node IAM roles |
| `devops-ia-terraform/02-eks-stack-ai/envs/production.tfvars` | ECR and EKS configuration values |

---

## Findings

### HIGH Findings (4)

---

#### H-001: OIDC Trust Policy Scoped to Wrong GitHub Repository

- **File:** `devops-ia-terraform/03-ci-cd-stack-ai/envs/production.tfvars`, lines 10–11
- **File:** `devops-ia-terraform/03-ci-cd-stack-ai/oidc.iam.tf`, lines 5–7
- **Severity:** High
- **Status:** Open — requires Terraform change

The OIDC trust policy is configured for `github_org = "SalesFX"` and `github_repo = "eks-sre-devops-platform"`. The `deploy.yml` file lives in the repository `KastroVKiran/blue-green-app` (confirmed via git remote origin `https://github.com/KastroVKiran/blue-green-app.git`).

The generated `sub` condition values in `local.sub_conditions` will be of the form:
`repo:SalesFX/eks-sre-devops-platform:ref:refs/heads/main`

When `deploy.yml` runs from `KastroVKiran/blue-green-app`, the OIDC token's sub claim will be:
`repo:KastroVKiran/blue-green-app:ref:refs/heads/master`

This does not match any condition, so `sts:AssumeRoleWithWebIdentity` will return `AccessDenied`. The pipeline will fail at the `configure-aws-credentials` step.

This is currently a deployment blocker rather than a live security vulnerability — the mismatch means no role assumption is possible at all, preventing both legitimate deployments and any theoretical abuse. However, if the trust policy is ever corrected without also verifying the branch restrictions, the role could be assumed from any workflow in the correctly-matched repo, including pull-request workflows which receive `id-token: write` permission by default.

**Required remediation:** Update `github_org` to `KastroVKiran` and `github_repo` to `blue-green-app` in `03-ci-cd-stack-ai/envs/production.tfvars`, then run `terraform apply` on Stack 03. After the fix, also add `"master"` to `allowed_branches` (the current deploy.yml is on `master`; `main` and `clean-main` are listed but `master` is not).

---

#### H-002: GitHub Actions Pinned to Mutable Version Tags (Supply Chain Risk)

- **File:** `.github/workflows/deploy.yml`, lines 30, 33, 40
- **Severity:** High
- **Status:** Open — workflow change required

Three third-party actions are pinned by semver tag rather than immutable commit SHA:

| Line | Action | Tag Used |
|---|---|---|
| 30 | `actions/checkout` | `@v4` |
| 33 | `aws-actions/configure-aws-credentials` | `@v4` |
| 40 | `aws-actions/amazon-ecr-login` | `@v2` |

Mutable version tags can be silently moved to different commits by the action maintainer (intentional update) or by an attacker who compromises the maintainer's account (supply chain attack). The `configure-aws-credentials@v4` action runs with `id-token: write` permission and handles the OIDC token exchange — a compromise of that action would allow an attacker to steal the AWS role token and exfiltrate credentials from the pipeline.

This is not theoretical: the `tj-actions/changed-files` and `reviewdog/action-setup` supply chain incidents (2023–2025) demonstrated exactly this attack pattern against mutable action tags.

**Required remediation:** Pin each action to its full 40-character commit SHA. Example:
```yaml
uses: actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683  # v4.2.2
```
Use `dependabot` with `package-ecosystem: github-actions` to keep SHAs current automatically.

---

#### H-003: No NetworkPolicy Restricting Pod Ingress/Egress

- **File:** `k8s/` directory — no NetworkPolicy existed prior to this audit
- **Severity:** High
- **Status:** Fixed — `k8s/network-policy.yaml` created

Without a NetworkPolicy, any pod in the cluster (including pods in other namespaces if the CNI plugin's default is permissive) can send traffic to the blue/green pods on port 5000, and the blue/green pods can initiate outbound connections to any endpoint, including the EC2 metadata service at `169.254.169.254` (IMDSv2 is required on these nodes, but the network-level path is still open from pods), the Kubernetes API server, and arbitrary internet endpoints.

In a compromise scenario: an attacker with RCE in the pod could attempt to contact `169.254.169.254` to harvest IMDS credentials, reach the K8s API on port 443 (using the default service account token if mounted), or exfiltrate data to an external C2 server.

**Fix applied:** `k8s/network-policy.yaml` created with:
- Ingress: allows TCP/5000 from within the namespace and from the ALB (node-level traffic)
- Egress: allows TCP/443 (HTTPS), TCP/53 and UDP/53 (DNS) only; all other outbound blocked

Note: the open ingress rule for port 5000 (allowing from all sources) is necessary because ALB target-type `ip` routes traffic directly from the ALB to pod IPs, and the source IP is the ALB's own IP within the VPC, not the source client IP. To tighten further, add the ALB's security group ID or subnet CIDR to the `from` block once those values are known.

---

#### H-004: EKS API Endpoint Publicly Accessible Without CIDR Restriction

- **File:** `devops-ia-terraform/02-eks-stack-ai/envs/production.tfvars`, line 30
- **Severity:** High
- **Status:** Open — Terraform change required

`endpoint_public_access = true` with no `public_access_cidrs` restriction means the EKS Kubernetes API server is reachable from `0.0.0.0/0`. Any internet host can send unauthenticated requests to the API server. While authentication is required to perform any meaningful action, this exposes the API server to brute-force attacks, credential stuffing (using leaked kubeconfig tokens), and any future API server vulnerabilities.

The GitHub Actions `aws eks update-kubeconfig` step (deploy.yml line 55) requires public API access because GitHub's hosted runners do not have VPC access. This is the primary driver for the current configuration. However, the security posture can be improved by setting `public_access_cidrs` to GitHub Actions' published IP ranges (available via `https://api.github.com/meta`), or by using a self-hosted runner inside the VPC.

**Required remediation (minimum):** Set `public_access_cidrs = ["<github-actions-ip-ranges>"]` in production.tfvars. GitHub publishes its runner IP ranges at `https://api.github.com/meta` under the `actions` key — these change periodically, so automation (e.g., a scheduled Terraform run) is needed to keep them current. Longer-term recommendation: self-hosted runners in the VPC with `endpoint_public_access = false`.

---

### MEDIUM Findings (7)

---

#### M-001: Missing `runAsGroup` in Container securityContext

- **File:** `k8s/blue-deployment.yaml`, line 35 (prior to this audit); `k8s/green-deployment.yaml`, line 35
- **Severity:** Medium
- **Status:** Fixed

Both deployment manifests set `runAsUser: 1001` but omitted `runAsGroup`. On container runtimes that use the supplementary group GID 0 as default when `runAsGroup` is not specified, a process running as UID 1001 but GID 0 (root group) may gain read access to files owned by the root group — including some system files and shared volume mounts. `runAsGroup: 1001` added to both container securityContexts.

---

#### M-002: Service Account Token Automounted in Pods

- **File:** `k8s/blue-deployment.yaml` pod spec; `k8s/green-deployment.yaml` pod spec
- **Severity:** Medium
- **Status:** Fixed

Neither deployment set `automountServiceAccountToken: false`. By default Kubernetes mounts a service account token at `/var/run/secrets/kubernetes.io/serviceaccount/token` in every pod. This application makes no Kubernetes API calls. An attacker achieving RCE would immediately have a credential that can be used to query `kubectl` against the K8s API at the permissions level of the `default` service account. `automountServiceAccountToken: false` added to both pod specs.

---

#### M-003: Missing seccompProfile at Pod Level

- **File:** `k8s/blue-deployment.yaml` pod spec; `k8s/green-deployment.yaml` pod spec
- **Severity:** Medium
- **Status:** Fixed

Without `seccompProfile: RuntimeDefault` (or a custom profile), the container has unrestricted access to the Linux kernel's full syscall table. The `capabilities.drop: ALL` correctly drops Linux capabilities, but capabilities and seccomp operate on different kernel enforcement layers — capabilities gate capability-requiring operations, while seccomp gates individual syscall numbers. Without seccomp, an attacker can invoke syscalls like `ptrace`, `keyctl`, or `unshare` that capabilities do not restrict and that the application never legitimately needs. `seccompProfile: RuntimeDefault` added at the pod spec level in both deployments.

---

#### M-004: Ingress Exposes Only HTTP — No TLS Termination

- **File:** `k8s/ingress.yaml`
- **Severity:** Medium
- **Status:** Open — ACM certificate required

The ALB Ingress has no `alb.ingress.kubernetes.io/certificate-arn` annotation and no `alb.ingress.kubernetes.io/ssl-redirect`. All traffic is transmitted over plain HTTP from the ALB to clients. This means any data traversing the connection (session tokens, user inputs, application responses) is visible to network-level attackers. The ADR-003 decision to defer TLS is documented and acknowledged, but it is a pre-production requirement. Until TLS is enabled, this application must not handle any authenticated or sensitive user data.

**Required remediation:** Provision an ACM certificate for the target domain and add:
```yaml
alb.ingress.kubernetes.io/certificate-arn: arn:aws:acm:us-east-1:<account>:certificate/<id>
alb.ingress.kubernetes.io/ssl-redirect: "443"
alb.ingress.kubernetes.io/listen-ports: '[{"HTTP": 80}, {"HTTPS": 443}]'
```

---

#### M-005: AWS Account ID Hardcoded in Workflow File

- **File:** `.github/workflows/deploy.yml`, line 16
- **Severity:** Medium
- **Status:** Open

`ECR_REGISTRY: 074994084847.dkr.ecr.us-east-1.amazonaws.com` exposes the AWS account ID in a public repository. The account ID is not a secret but its disclosure assists attackers in constructing valid ARNs for enumeration, resource hijacking attempts, and targeted phishing. This matters more for the OIDC role ARN (stored in the `AWS_ROLE_ARN` secret — correctly protected) than for the registry URI, but defense in depth applies.

**Recommended remediation:** Move to `vars.AWS_ACCOUNT_ID` (a non-secret GitHub Actions variable) so the account ID is not committed to the repository history.

---

#### M-006: No imagePullPolicy: Always on Deployments

- **File:** `k8s/blue-deployment.yaml`; `k8s/green-deployment.yaml`
- **Severity:** Medium
- **Status:** Fixed

Without `imagePullPolicy: Always`, the kubelet will use a cached image if one exists on the node with the same tag. Since the pipeline also pushes a mutable `-latest` tag alongside the SHA tag, a node that previously pulled `blue-latest` will not re-pull it on the next deployment if the node's image cache still has the old digest. This creates a silent version skew between nodes in the same Deployment. `imagePullPolicy: Always` added to both container specs to force re-pull on every pod restart.

---

#### M-007: ECR Image Tag Mutability Enabled in Production

- **File:** `devops-ia-terraform/02-eks-stack-ai/envs/production.tfvars`, line 10
- **Severity:** Medium
- **Status:** Open

`image_tag_mutability = "MUTABLE"` allows any caller with ECR push permissions to overwrite an existing image tag — including the SHA-tagged images that are meant to be immutable build artifacts. If an attacker compromises the GitHub Actions OIDC role (possible via supply chain attack per H-002), they can push a malicious image using an existing SHA tag without triggering a new `scan_on_push` alert (the existing scan result is cached against the tag). Changing to `IMMUTABLE` prevents tag overwrites entirely; new images must use new tags.

---

### LOW Findings (5)

---

#### L-001: `wget` Installed in Production Container Image

- **File:** `Dockerfile`, line 17
- **Severity:** Low
- **Status:** Open — tracked as follow-up

`apk add --no-cache wget` is installed in the runner stage solely to support the `HEALTHCHECK` directive on line 28-29. This places a network-capable binary in the production image. An attacker with RCE can use `wget` to exfiltrate data or download additional payloads to the `/tmp` emptyDir volume. The `readOnlyRootFilesystem: true` prevents writing outside `/tmp`, but `/tmp` is writable and in-memory — `wget` can still download and execute from memory via shell pipe.

**Recommended remediation:** Replace the wget-based health check with a Python stdlib call:
```dockerfile
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD python -c "import urllib.request, sys; sys.exit(0 if urllib.request.urlopen('http://localhost:5000/health', timeout=5).status == 200 else 1)"
```
This removes the only justification for `wget` in the image, allowing the `apk add wget` line to be deleted entirely.

---

#### L-002: ECR `force_delete = true` in Production

- **File:** `devops-ia-terraform/02-eks-stack-ai/envs/production.tfvars`, line 12
- **Severity:** Low
- **Status:** Open

`force_delete = true` allows `terraform destroy` to delete ECR repositories that contain images. In a production environment, this creates a risk of accidental or malicious destruction of the image registry. A `terraform destroy` run by a misconfigured automation or a compromised pipeline would delete all production images with no recovery path (ECR has no cross-region replication configured). Set to `false` in production.

---

#### L-003: Ingress Missing ALB Access Logs Annotation

- **File:** `k8s/ingress.yaml`
- **Severity:** Low
- **Status:** Open

No `alb.ingress.kubernetes.io/load-balancer-attributes: access_logs.s3.enabled=true,...` annotation is present. ALB access logs are not enabled. Without access logs, there is no audit trail for inbound HTTP requests — no evidence for forensic investigation after a security incident, no baseline for anomaly detection. For a demo this is acceptable; it must be addressed before production use with real traffic.

---

#### L-004: Jenkinsfile Not Protected Against Accidental Execution

- **File:** `jenkins/Jenkinsfile`
- **Severity:** Low
- **Status:** Advisory

The Jenkinsfile is marked DEPRECATED via comment header (lines 1-3) but remains syntactically valid and executable. If a Jenkins server is ever connected to this repository with a pipeline job scanning for `Jenkinsfile`, the pipeline will execute. The `EKS_CLUSTER` is now correctly set to `devops-ia-production` (line 14) and `DOCKER_IMAGE` points to ECR (line 16). The `Push Docker Image` stage (lines 33-45) correctly uses `aws ecr get-login-password | docker login --password-stdin`, which is safe. The `Configure AWS EKS Access` stage (lines 47-62) uses `withCredentials` with `AmazonWebServicesCredentialsBinding` — this requires static IAM keys to be configured in Jenkins credentials store, which contradicts the ADR-002 decision.

There are no plaintext credentials in the Jenkinsfile itself. The risk is operational: accidental re-activation of a deprecated pipeline that uses static credentials. The file should have `when { expression { false } }` added to each stage to make it permanently non-executable, or be moved to a `docs/` or `archive/` location.

---

#### L-005: No PodDisruptionBudget for Either Environment

- **File:** `k8s/` directory
- **Severity:** Low
- **Status:** Open

Neither the blue nor green Deployment has a corresponding `PodDisruptionBudget`. With 2 replicas each and no PDB, a `kubectl drain` operation on a node (e.g., during a cluster upgrade) can evict both pods of an environment simultaneously, causing a brief outage. A PDB with `minAvailable: 1` guarantees at least one replica remains available during voluntary disruptions.

---

## Fixes Applied in This Audit

| File | Change |
|---|---|
| `.github/workflows/deploy.yml` | Added Checkov IaC scan step (after Checkout, before AWS credentials) |
| `.github/workflows/deploy.yml` | Added Trivy image scan step (after Build/Push, before Deploy) |
| `k8s/network-policy.yaml` | Created — restricts ingress to TCP/5000, egress to TCP/443, TCP+UDP/53 |
| `k8s/blue-deployment.yaml` | Added `runAsGroup: 1001`, `automountServiceAccountToken: false`, pod-level `seccompProfile: RuntimeDefault`, `imagePullPolicy: Always` |
| `k8s/green-deployment.yaml` | Same changes as blue |
| `docs/adr/ADR-001-blue-green-traffic-switch.md` | Status: Implemented → Accepted; Security Review filled |
| `docs/adr/ADR-002-cicd-tool-and-registry.md` | Status: Implemented → Accepted (with HIGH finding note); Security Review filled |
| `docs/adr/ADR-003-alb-ingress-replace-loadbalancer.md` | Status: Implemented → Accepted; Security Review filled |
| `docs/adr/ADR-004-decouple-deploy-env-from-build.md` | Status: Implemented → Accepted; Security Review filled |
| `docs/adr/ADR-005-container-security-context.md` | Status: Implemented → Accepted; Security Review filled |

---

## Open Findings Requiring Follow-Up

| ID | Severity | Owner | Action |
|---|---|---|---|
| H-001 | High | Platform Eng | Update production.tfvars (Stack 03): `github_org = "KastroVKiran"`, `github_repo = "blue-green-app"`, add `"master"` to `allowed_branches`. Run `terraform apply`. |
| H-002 | High | Platform Eng | Pin all three GitHub Actions to immutable commit SHAs. Enable Dependabot for github-actions ecosystem. |
| H-004 | High | Platform Eng | Set `public_access_cidrs` on EKS API endpoint to GitHub Actions runner IP ranges. Long-term: self-hosted VPC runner. |
| M-004 | Medium | Platform Eng | Provision ACM certificate, add TLS annotations to ingress.yaml before any production data is served. |
| M-005 | Medium | Platform Eng | Move AWS account ID to GitHub Actions variable `vars.AWS_ACCOUNT_ID`. |
| M-007 | Medium | Platform Eng | Set `image_tag_mutability = "IMMUTABLE"` in `02-eks-stack-ai/envs/production.tfvars`. Retire `-latest` tag pattern. |
| L-001 | Low | Platform Eng | Replace wget HEALTHCHECK with Python stdlib equivalent. Remove `apk add wget` from Dockerfile. |
| L-002 | Low | Platform Eng | Set `force_delete = false` in `02-eks-stack-ai/envs/production.tfvars`. |
| L-003 | Low | Platform Eng | Enable ALB access logs via Ingress annotation before production traffic. |
| L-004 | Low | Platform Eng | Add `when { expression { false } }` to all Jenkinsfile stages or relocate file to `docs/archive/`. |
| L-005 | Low | Platform Eng | Add PodDisruptionBudget with `minAvailable: 1` for both blue and green Deployments. |

---

## Security Checklist Results

| Check | Result | Notes |
|---|---|---|
| No passwords/tokens in plain text in pipeline | PASS | deploy.yml uses `secrets.AWS_ROLE_ARN`; no plaintext credentials |
| Docker login uses `--password-stdin` | PASS | `aws-actions/amazon-ecr-login@v2` handles login via ECR API; no manual docker login |
| AWS credentials NOT written to disk | PASS | OIDC ephemeral tokens only; no `aws configure set` |
| Trivy scan stage present, blocks on CRITICAL CVEs | PASS | Added in this audit — deploy.yml after Build/Push step |
| Checkov scan stage present | PASS | Added in this audit — deploy.yml after Checkout step |
| All container specs have securityContext with runAsNonRoot: true | PASS | Both deployments: runAsNonRoot, runAsUser 1001, allowPrivilegeEscalation false, readOnlyRootFilesystem true, capabilities.drop ALL |
| NetworkPolicy manifest exists | PASS | Created in this audit — k8s/network-policy.yaml |
| Dockerfile has non-root USER directive | PASS | USER appuser (UID 1001) set before EXPOSE in runner stage |
| No `latest` tag for base image in Dockerfile | PASS | `FROM python:3.12-alpine` — pinned to minor version (Low: should pin to digest for reproducibility) |
| GitHub Actions pinned to immutable SHAs | FAIL | H-002 — all three actions use mutable version tags |
| OIDC trust policy scoped to correct repo | FAIL | H-001 — scoped to wrong org/repo; deployment blocker |
| EKS API endpoint CIDR-restricted | FAIL | H-004 — `0.0.0.0/0` public access |

---

## ADR Status Summary

| ADR | Previous Status | New Status | Blocker |
|---|---|---|---|
| ADR-001: Blue-Green Traffic Switch | Implemented | Accepted | None |
| ADR-002: CI/CD Tool and Registry | Implemented | Accepted | H-001 is a deployment blocker (OIDC mismatch), not a regression; accepted pending fix |
| ADR-003: ALB Ingress | Implemented | Accepted | None |
| ADR-004: Decouple DEPLOY_ENV | Implemented | Accepted | None |
| ADR-005: Container Security Context | Implemented | Accepted | None |
