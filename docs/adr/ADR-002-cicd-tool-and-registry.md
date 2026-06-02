# ADR-002: CI/CD Tool Selection and Container Registry for Blue-Green Demo

## Status

Accepted — with HIGH finding requiring follow-up (OIDC repo mismatch; see Security Review)

## Context

The blue-green demo repository was originally authored for a Jenkins-based pipeline. The
organisation's Terraform infrastructure (`03-ci-cd-stack-ai`) was independently built for
GitHub Actions. These two stacks are now being operated against the same EKS cluster
(`devops-ia-production`). Before any implementation work proceeds, the team must settle on
a single authoritative tool for the CI/CD path and on which registry stores the demo image.
Running both in parallel adds credential surface, IAM roles, and pipeline drift that will
not be acceptable in production.

**Concrete conflicts identified across files:**

| Item | Jenkins (current) | Terraform (existing) | Consequence of mismatch |
|------|-------------------|----------------------|------------------------|
| Cluster name | `EKS_CLUSTER = "kastro-eks"` — `Jenkinsfile` line 11 | `devops-ia-production` — `02-eks-stack-ai/eks.tf` line 2 via `var.eks.cluster_name` | `aws eks update-kubeconfig` fails with `ResourceNotFoundException`; deployment halts at `Jenkinsfile` line 64 |
| Registry | `kastrov/blue-green-demo:<tag>` (Docker Hub) — `Jenkinsfile` line 13 | ECR repos `devops-ia/production/backend` and `devops-ia/production/frontend` — `02-eks-stack-ai/ecr.tf` lines 1-15 | No ECR repo exists for the demo image; nodes cannot pull from Docker Hub without explicit `imagePullSecrets` |
| Auth mechanism | Static `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` written to disk — `Jenkinsfile` lines 60-63 | OIDC Web Identity — `03-ci-cd-stack-ai/oidc.tf` lines 1-8; `oidc.iam.tf` lines 35-38 | Two credential paths in parallel; static keys are a compliance violation in any PCI/SOC2 scope |
| Registry auth | `docker login -u ${USERNAME} -p ${PASSWORD}` — `Jenkinsfile` line 44 | OIDC role with `ecr:GetAuthorizationToken` + push actions — `oidc.iam.tf` lines 44-66 | Password visible in `ps aux` output and Jenkins console log on the agent host |

**Additional structural observations:**

- The `03-ci-cd-stack-ai` OIDC IAM role (`oidc.iam.tf` line 64) has `ecr_repository_arns`
  as a variable-driven allow-list. Adding a new ECR repo for the demo requires only a new
  ARN entry — no structural change to the stack.
- The `03-ci-cd-stack-ai` trust policy (`oidc.iam.tf` lines 4-8) is scoped to
  `repo:<org>/<repo>:ref:refs/heads/<branch>` conditions. If the blue-green demo lives in
  a different GitHub repo than the one currently referenced in `var.github_actions.github_repo`,
  a new OIDC role or an additional `sub` condition must be added.
- Jenkins self-hosted runners require network access to the EKS API endpoint. The cluster
  has `endpoint_public_access = true` (`eks.tf` line 10), so this is not a blocker today,
  but accepting public API access solely to support Jenkins is an unnecessary attack surface.
- The `02-eks-stack-ai` node launch template enforces IMDSv2 (`http_tokens = "required"`,
  `eks.launch-template.tf` line 27). Static credentials written via `aws configure set`
  (`Jenkinsfile` lines 61-63) bypass IRSA entirely and persist to disk on the Jenkins agent —
  they are not rotated, not scoped, and not audited by CloudTrail's AssumeRoleWithWebIdentity
  events.

## Decision

Migrate the blue-green demo CI/CD from Jenkins to **GitHub Actions** using the existing
OIDC infrastructure in `03-ci-cd-stack-ai`. Build and push images to **ECR** rather than
Docker Hub.

Jenkins is not retained for this project. The Jenkinsfile remains in the repository for
historical reference only and must not be executed against the `devops-ia-production`
cluster.

The rationale is:

1. **OIDC already exists and is production-grade.** Building a parallel Jenkins credential
   chain (IAM user keys, Docker Hub token, agent host config) has higher operational cost
   and higher risk than extending a mechanism that is already provisioned, scoped, and
   auditable.
2. **Static credentials are a hard blocker.** `Jenkinsfile` lines 61-63 write long-lived
   IAM access keys to `~/.aws/credentials` on the agent. This fails any credential hygiene
   standard. OIDC tokens are ephemeral (15-minute TTL) and leave no persistent artifact.
3. **ECR is already in the VPC trust boundary.** Node group IAM role has
   `AmazonEC2ContainerRegistryReadOnly` (`eks.node-group.tf` line 27). Pods can pull from
   ECR without `imagePullSecrets`. Pulling from Docker Hub requires explicit secret injection
   and an outbound internet path from nodes.
4. **One new ECR repo, zero infrastructure additions.** Adding `blue-green-demo` to the
   `var.ecr.repository_names` list in `02-eks-stack-ai` is a single-line Terraform change.
   The OIDC push role in `03-ci-cd-stack-ai` needs the new repo ARN added to
   `var.github_actions.ecr_repository_arns`.

## Consequences

### Positive
- Eliminates the static IAM key credential path entirely
- Docker Hub password no longer appears in process list or console logs (eliminates
  `Jenkinsfile` line 44 critical finding)
- ECR image pull works without `imagePullSecrets` because node IAM role already has
  `AmazonEC2ContainerRegistryReadOnly`
- `scan_on_push = true` is already set on all ECR repos (`ecr.tf` line 9) — the demo
  image gets vulnerability scanning at no additional cost
- Pipeline can be reviewed and audited via GitHub pull request; no Jenkins server to
  maintain, patch, or back up

### Negative / Trade-offs
- If the team has invested in Jenkins plugins (SonarQube, Artifactory, JIRA integration),
  those integrations must be rebuilt as GitHub Actions steps or abandoned
- GitHub Actions is SaaS; runner availability and Actions billing are outside the team's
  control (self-hosted runners restore control but add maintenance burden)
- The existing `03-ci-cd-stack-ai` OIDC trust policy is scoped to a specific
  `github_repo` variable value. If the blue-green demo lives in a different repo, the
  trust policy must be extended — requires a `terraform apply` on Stack 03
- Jenkins provided a single UI for all pipeline history; GitHub Actions history is
  per-repository, which can fragment observability across projects

### Risks if not addressed
- Leaving `Jenkinsfile` executable against `devops-ia-production` with `EKS_CLUSTER =
  "kastro-eks"` (line 11) causes every pipeline run to fail at `update-kubeconfig` and
  leave a partially-applied state in the cluster
- Docker Hub rate limiting (100 pulls/6h for unauthenticated) will intermittently break
  node image pulls in production if the image is ever pushed to Docker Hub
- Static IAM keys on a Jenkins agent become a persistent lateral movement path if the
  agent host is compromised

## Alternatives Considered

### Option A: Keep Jenkins, fix the credential and cluster-name problems
- **Description:** Replace `aws configure set` (lines 61-63) with an IAM role attached
  to the Jenkins agent EC2 instance (instance profile). Fix `EKS_CLUSTER` to
  `devops-ia-production`. Fix `DOCKER_IMAGE` to point at ECR. Retain Jenkins pipeline
  structure.
- **Why rejected:** Requires provisioning a dedicated Jenkins agent with an instance
  profile, which adds a new IAM role, EC2 instance, and security group outside the
  existing Terraform topology. The OIDC infrastructure in Stack 03 already solves this
  problem correctly. Running a Jenkins server that exists solely to deploy a demo app
  is disproportionate operational overhead. Additionally, `docker login -p` credential
  leakage (line 44) requires replacing with `aws ecr get-login-password` piped to
  `docker login --password-stdin` regardless — so the push stage must be rewritten anyway.

### Option B: Keep Jenkins + Docker Hub, fix only the cluster name
- **Description:** Change `EKS_CLUSTER` on line 11 to `devops-ia-production`. Accept
  Docker Hub and static credentials as-is.
- **Why rejected:** Does not address the two Critical/High credential findings. Docker Hub
  static token with plaintext `docker login -p` remains. AWS static keys on disk remain.
  This option trades a working demo for a compromised security posture that will require
  remediation before any production use.

### Option C: GitHub Actions with self-hosted runners on EKS (Actions Runner Controller)
- **Description:** Deploy ARC (Actions Runner Controller) to the cluster so GitHub Actions
  jobs run as pods inside the VPC, with IRSA for ECR and EKS access — no OIDC web
  identity needed from GitHub's SaaS runners.
- **Why rejected:** ARC adds a non-trivial controller + runner set deployment to the
  cluster. For a demo project, the complexity is unjustified. The existing GitHub-hosted
  runner + OIDC approach is sufficient and already provisioned. ARC is worth revisiting if
  the team needs private network access (e.g., to the RDS in Stack 05) from pipeline jobs.

## Terraform Changes Required (minimum viable)

The following changes to the existing Terraform stacks are necessary and sufficient. No
new stacks need to be created.

**Stack 02 — `02-eks-stack-ai`** (`ecr.tf` implicit, via `variables.tf` line 19):
- Add `"blue-green-demo"` to `var.ecr.repository_names` in the stack's `terraform.tfvars`
  (or equivalent var file). The `ecr.tf` resource loop at line 2 will create
  `devops-ia/production/blue-green-demo` automatically. No `.tf` file changes required.

**Stack 03 — `03-ci-cd-stack-ai`** (`oidc.iam.tf` line 64):
- Add the ARN of the new `devops-ia/production/blue-green-demo` ECR repo to
  `var.github_actions.ecr_repository_arns`. This extends the `ECRPush` policy statement
  to cover the demo repo without widening it to all repos (`*`).
- If the blue-green demo GitHub repo differs from `var.github_actions.github_repo`, add
  a second `sub` condition value to the trust policy in `oidc.iam.tf` lines 4-8, or
  provision a separate OIDC role scoped to the demo repo.

**Stack 01 — `01-networking-stack-ai`** (`vpc.public-subnets.tf` line 9,
`vpc.private-subnets.tf` line 9):
- Add tag `"kubernetes.io/cluster/devops-ia-production" = "owned"` to both public and
  private subnet resources. The AWS Load Balancer Controller requires this tag for subnet
  auto-discovery when creating ALB/NLB resources. Without it, Ingress objects for the
  demo will stay in `Pending` with the controller logging
  `failed to discover subnets: no subnets found`. The ELB role tags (`kubernetes.io/role/elb`
  and `kubernetes.io/role/internal-elb`) are already present but are insufficient alone —
  both sets of tags are required.

**No changes required** to Stack 04 (addons) or Stack 05 (database).

## Implementation Notes

- **Implemented by:** devops-senior-engineer
- **Date:** 2026-06-02
- **Files changed:**
  - `.github/workflows/deploy.yml` — new file; GitHub Actions OIDC pipeline targeting ECR and devops-ia-production cluster
  - `jenkins/Jenkinsfile` — marked DEPRECATED; EKS_CLUSTER fixed to `devops-ia-production`, DOCKER_IMAGE changed to ECR URI, static `aws configure set` replaced with `aws ecr get-login-password` pipe, git checkout step removed
  - `02-eks-stack-ai/envs/production.tfvars` — added `"blue-green-demo"` to `ecr.repository_names`
  - `03-ci-cd-stack-ai/envs/production.tfvars` — added `blue-green-demo` ECR ARN to `github_actions.ecr_repository_arns`
- **Note:** The workflow file is ready. Activation requires `terraform apply` on Stack 02 (to create the ECR repo) and Stack 03 (to extend the OIDC push policy). The `AWS_ROLE_ARN` secret must be set in the GitHub repository settings pointing to the `devops-ia-production-github-actions` IAM role ARN.

## Security Review

- **Reviewed by:** devsecops-senior-engineer
- **Date:** 2026-06-02
- **Findings:**
  - HIGH: OIDC trust policy in `03-ci-cd-stack-ai/envs/production.tfvars` (lines 10-11) is scoped to `github_org = "SalesFX"` and `github_repo = "eks-sre-devops-platform"`. The deploy.yml lives in `KastroVKiran/blue-green-app` (confirmed via git remote). The `workflow_dispatch` in deploy.yml will fail at the `configure-aws-credentials` step with `AccessDenied` because the OIDC token sub claim will be `repo:KastroVKiran/blue-green-app:ref:refs/heads/master` which does not match any `sub_conditions` entry. **Required fix:** update `github_org` to `KastroVKiran` and `github_repo` to `blue-green-app` in production.tfvars and run `terraform apply` on Stack 03, OR add an additional OIDC role scoped to this repo. This is a deployment blocker but not a security regression — the current state means the workflow cannot assume the role at all, not that it can assume it too broadly.
  - MEDIUM: GitHub Actions are pinned by mutable version tags (`@v4`, `@v2`) rather than immutable commit SHAs. Supply chain compromise of the `actions/checkout`, `aws-actions/configure-aws-credentials`, or `aws-actions/amazon-ecr-login` repos at those tags would silently execute malicious code in the pipeline with id-token:write permissions. Recommended: pin each action to its full commit SHA (e.g., `actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683`).
  - MEDIUM: AWS account ID `074994084847` is hardcoded in deploy.yml line 16. This is not a credential but does constitute information disclosure — leaking the account ID assists enumeration attacks. Recommended: move to a GitHub Actions variable (`vars.AWS_ACCOUNT_ID`) or derive from the OIDC role ARN secret.
  - LOW: ECR `image_tag_mutability = "MUTABLE"` in `02-eks-stack-ai/envs/production.tfvars` line 10 means the `blue-latest`/`green-latest` tags can be silently overwritten without a new digest. An attacker with ECR push access could replace the latest tag without detection. Recommended: `IMMUTABLE` for SHA-tagged images; the `-latest` convenience tag pattern should be retired in favour of explicit SHA references in manifests.
  - LOW: ECR `force_delete = true` in production.tfvars line 12. This allows `terraform destroy` to delete a registry containing live production images without confirmation. In a production account this should be `false`.
  - POSITIVE: Static credentials (aws configure set) correctly eliminated. OIDC token is ephemeral. ECR scan_on_push = true confirmed active. Jenkinsfile correctly deprecated with warning header.
- **Final status:** Accepted — HIGH finding (OIDC repo mismatch) is a deployment blocker but not a security vulnerability in the deployed state. Must be resolved before first live deployment.
