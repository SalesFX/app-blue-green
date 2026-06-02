# ADR-004: Decouple DEPLOY_ENV from Docker Build — Single Neutral Image per Release

## Status

Accepted

## Context

`Dockerfile` lines 13-14 read:

```dockerfile
ARG DEPLOY_ENV=blue
ENV DEPLOY_ENV=${DEPLOY_ENV}
```

This bakes the environment identity into the image layer at build time. The consequence is
that producing a blue image and a green image for the same application commit requires two
separate `docker build` invocations with different `--build-arg` values. The resulting
images have different layer digests even when the application code is byte-for-byte
identical.

This creates a cascade of unnecessary costs and risks:

1. **Two Trivy scans per release.** ECR `scan_on_push = true` (as documented in ADR-002
   context, `ecr.tf` line 9) scans every pushed image. Two images per commit means two
   scan reports, two sets of CVE findings to triage, and two potential scan failures that
   can block a deployment — for what is logically one release artifact.

2. **Two digest chains to track.** Image signing, provenance attestation, and admission
   controllers (e.g., Kyverno policy `require-image-digest`) must track two digests per
   release. Any tooling that maps `git sha → image digest` must maintain a 1-to-2 mapping.

3. **False immutability signal.** A container image tagged with a git commit SHA implies
   "this binary is deterministic for this commit." When `DEPLOY_ENV` is baked in, the tag
   is a lie: the same SHA produces two different binaries with different runtime behaviour,
   depending on which build-arg was passed. This breaks the assumption that underlies
   image promotion pipelines (build once, promote the digest).

4. **No functional necessity.** `app/app.py` line 6 already reads the value at runtime:

   ```python
   ENVIRONMENT = os.environ.get('DEPLOY_ENV', 'blue')
   ```

   The application does not require `DEPLOY_ENV` to be present at build time. It falls
   back to `'blue'` if the variable is absent. The `ARG`/`ENV` pair in the Dockerfile
   serves no purpose other than providing a default that is already provided in the
   application code.

5. **Runtime injection already exists.** Both `k8s/blue-deployment.yaml` (lines 23-25)
   and `k8s/green-deployment.yaml` (lines 23-25) already declare:

   ```yaml
   env:
   - name: DEPLOY_ENV
     value: "blue"   # or "green"
   ```

   The runtime injection mechanism is in place and correct. The Dockerfile `ARG`/`ENV`
   is redundant and actively harmful because it implies the build-time value takes
   precedence, when in reality the Kubernetes `env` stanza overrides it.

This finding was identified in the known-issues table:
`Dockerfile` line 13, severity: High — `ARG DEPLOY_ENV` bakes env into image at build
time, not runtime config.

## Decision

Remove `ARG DEPLOY_ENV` (line 13) and `ENV DEPLOY_ENV=${DEPLOY_ENV}` (line 14) from the
`Dockerfile`. The image build produces a single neutral artifact per commit. `DEPLOY_ENV`
is provided exclusively by the Kubernetes Deployment manifest at container startup.

The `Dockerfile` retains:
- `ENV PYTHONDONTWRITEBYTECODE=1` (line 9) — unrelated to environment identity; kept
- `ENV PYTHONUNBUFFERED=1` (line 10) — unrelated to environment identity; kept

No changes are required to `app/app.py`. The `os.environ.get('DEPLOY_ENV', 'blue')` call
on line 6 is the correct runtime read path and already handles the case where the variable
is absent (fallback to `'blue'`).

No changes are required to `k8s/blue-deployment.yaml` or `k8s/green-deployment.yaml`.
The `env.value` entries in those manifests are the correct and sole source of `DEPLOY_ENV`.

### Impact on the GitHub Actions workflow (ADR-002)

With this change, the CI workflow:

1. Runs a single `docker build` with no `--build-arg` flags for `DEPLOY_ENV`.
2. Tags the image with the commit SHA: `<ecr-uri>:<git-sha>`.
3. Pushes one image to ECR. One Trivy scan. One digest.
4. The deploy step applies `k8s/blue-deployment.yaml` and `k8s/green-deployment.yaml`
   substituting `IMAGE_PLACEHOLDER` with the same `<ecr-uri>:<git-sha>` in both manifests.
   The two Deployments run the same image; `DEPLOY_ENV` differentiates their runtime
   behaviour via the existing `env.value` fields.

This establishes the correct artifact model: **one commit → one image → two deployments
with different runtime configuration**.

## Consequences

### Positive
- One image digest per release. Trivy scan runs once. Signing attestation is unambiguous.
- Build time is halved for the image-build step in the pipeline (one `docker build`
  instead of two).
- The git-sha-to-image-digest mapping is 1-to-1, enabling straightforward image promotion
  and audit trails.
- Eliminates the risk of a `--build-arg DEPLOY_ENV=green` being omitted in a pipeline
  change, which would silently deploy a "green" pod that reports itself as "blue".
- No application code change required — `app.py` line 6 already reads from the environment
  correctly.

### Negative / Trade-offs
- The `Dockerfile` default behaviour changes: if a developer runs `docker run` locally
  without specifying `-e DEPLOY_ENV=blue`, the application falls back to the `'blue'`
  default in `app.py`. This is correct behaviour, but it must be communicated to
  developers who relied on the Dockerfile default for local testing.
- The `ARG DEPLOY_ENV=blue` in the Dockerfile was acting as implicit documentation that
  this variable exists. Removing it means the variable's existence is only discoverable
  via `app/app.py` line 6 and the K8s manifests. A comment in the Dockerfile or a
  `DEPLOY_ENV` entry in a `.env.example` file should compensate.

### Risks if not addressed
- The current two-image model means a developer can accidentally build and deploy a
  blue-labelled commit SHA that contains different bytes than the green-labelled commit
  SHA, making binary equivalence impossible to verify and breaking any image-digest-based
  admission policy.
- If the pipeline builds the blue image but not the green image (or vice versa) due to a
  build failure partway through, the cluster will have one environment running a new
  version and the other running a stale version with no error raised — a silent version
  skew.

## Alternatives Considered

### Option A: Keep ARG DEPLOY_ENV, build both images in CI, tag with env suffix
- **Description:** Retain the current approach but formalise it: always build
  `<sha>-blue` and `<sha>-green` as separate tagged images. Introduce pipeline guardrails
  to fail if both images are not pushed successfully.
- **Why rejected:** This treats the symptom (unreliable two-image build) rather than the
  cause (unnecessary coupling of env identity to image content). Two scans, two digests,
  and two promotion paths remain. The guardrails add pipeline complexity without removing
  the underlying redundancy.

### Option B: Use a multi-stage build with a base stage and env-specific final stages
- **Description:** Build a common base stage, then `FROM base AS blue` and `FROM base AS
  green` with `ENV DEPLOY_ENV` set in each final stage. Push two images from one
  Dockerfile.
- **Why rejected:** Same problem as Option A — two digests per commit. Multi-stage
  build consolidates the Dockerfile but does not solve the artifact model problem.
  Additionally, this approach is more complex than simply removing two lines.

### Option C: Use Kubernetes ConfigMap instead of env.value in Deployment
- **Description:** Store `DEPLOY_ENV=blue` in a ConfigMap and reference it via
  `envFrom.configMapRef` in the Deployment.
- **Why rejected:** `DEPLOY_ENV` is a static, deployment-time constant — it does not
  change at runtime and does not need the indirection of a ConfigMap. ConfigMaps add
  value for configuration that varies across environments or requires hot-reload.
  For a single string that is fixed per Deployment, `env.value` is the correct and
  simpler construct.

## Implementation Notes

- **Implemented by:** devops-senior-engineer
- **Date:** 2026-06-02
- **Files changed:**
  - `Dockerfile` — already regenerated by dockerfile-generator skill with no `ARG DEPLOY_ENV` and no `ENV DEPLOY_ENV`; confirmed clean
  - `k8s/blue-deployment.yaml` — `env.value: "blue"` retained as the sole source of DEPLOY_ENV at runtime
  - `k8s/green-deployment.yaml` — `env.value: "green"` retained as the sole source of DEPLOY_ENV at runtime
  - `.github/workflows/deploy.yml` — single `docker build` with no `--build-arg DEPLOY_ENV`; one image digest per commit SHA

## Security Review

- **Reviewed by:** devsecops-senior-engineer
- **Date:** 2026-06-02
- **Findings:**
  - POSITIVE: ARG DEPLOY_ENV correctly removed from Dockerfile — confirmed no build-time env baking. Single image per commit is the correct artifact model for immutable image policy and single-scan enforcement.
  - POSITIVE: DEPLOY_ENV is injected exclusively via K8s Deployment env.value fields — no K8s Secret needed for a non-sensitive value, and no ConfigMap indirection overhead. Correct choice.
  - LOW: The `DEPLOY_ENV` value (`blue` or `green`) is passed as a plain `env.value` string in the deployment manifest and is therefore visible in `kubectl describe pod`. This is acceptable since DEPLOY_ENV carries no sensitive data. If this pattern is replicated with sensitive values (API keys, DB passwords), those MUST use K8s Secrets with external secret management (e.g., AWS Secrets Manager via External Secrets Operator), not plain env.value.
  - No critical or high findings.
- **Final status:** Accepted
