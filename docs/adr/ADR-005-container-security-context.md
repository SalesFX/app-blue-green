# ADR-005: Container Security Context — Non-Root User and Read-Only Filesystem

## Status

Accepted

## Context

Both `k8s/blue-deployment.yaml` and `k8s/green-deployment.yaml` define containers with
no `securityContext` block at either the pod level or the container level. `Dockerfile`
has no `USER` directive. As a result, the container process runs as UID 0 (root) with a
writable root filesystem.

This is identified in the known-issues table for both deployment manifests (severity:
High): "No `securityContext` — container runs as root, writable filesystem."

**Concrete attack path without remediation:**

If the application has a Remote Code Execution (RCE) vulnerability — for example, a
server-side template injection in `app/templates/index.html` or a dependency CVE in Flask
or gunicorn — the attacker lands a shell as UID 0. From that position:

1. The attacker can read `/etc/shadow`, `/var/run/secrets/kubernetes.io/serviceaccount/token`,
   and any mounted Secrets or ConfigMaps. The default service account token allows
   `kubectl` API calls at whatever level the service account is permissioned.
2. With a writable root filesystem, the attacker can install tooling (`curl`, `wget`, a
   reverse-shell binary) directly into the container image's writable layer without needing
   a volume.
3. On nodes where the container runtime is not configured with `--no-new-privileges`,
   a root process inside the container can attempt privilege escalation via `setuid`
   binaries or kernel exploits to escape to the host.

**Gunicorn runtime filesystem requirements:**

`Dockerfile` line 20 runs gunicorn with `--workers 2`. Gunicorn's worker management
creates temporary files in two scenarios:

1. **Worker heartbeat files.** By default, gunicorn writes worker heartbeat files to
   `/tmp`. The path is controlled by `--worker-tmp-dir`, which defaults to `/tmp` when
   unset. With `readOnlyRootFilesystem: true`, `/tmp` in the container's root filesystem
   is read-only. Gunicorn will fail at startup with `OSError: [Errno 30] Read-only file
   system: '/tmp/...'` unless a writable volume is mounted at `/tmp`.
2. **Compiled `.pyc` files.** Addressed by `ENV PYTHONDONTWRITEBYTECODE=1` (Dockerfile
   line 9), which prevents Python from writing `.pyc` files to disk. No volume needed
   for this.
3. **Application writes.** `app/app.py` has no file I/O — it reads from `os.environ`,
   renders templates, and returns HTTP responses. No application-level write paths exist.

The required volume mount is therefore: an `emptyDir` volume mounted at `/tmp`. This is
the minimal writable surface — it is ephemeral (not shared between pods, not persisted
across restarts) and invisible to other containers.

**Dockerfile USER directive:** The `Dockerfile` has no `USER` directive. The
`python:3.9-slim` base image runs as root by default. A non-root user must be created in
the Dockerfile and set as the active user before `CMD`.

## Decision

Apply the following `securityContext` to the container spec in both
`k8s/blue-deployment.yaml` and `k8s/green-deployment.yaml`:

```yaml
securityContext:
  runAsNonRoot: true
  runAsUser: 1000
  runAsGroup: 1000
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop:
      - ALL
```

Add an `emptyDir` volume and mount it at `/tmp` in both Deployments:

```yaml
volumes:
  - name: tmp
    emptyDir: {}

# in the container spec:
volumeMounts:
  - name: tmp
    mountPath: /tmp
```

Add the following to `Dockerfile` before the `EXPOSE` directive, after the `RUN pip install`
line:

```dockerfile
RUN addgroup --system --gid 1000 appuser \
    && adduser --system --uid 1000 --ingroup appuser --no-create-home appuser

USER appuser
```

Using UID/GID 1000 is conventional for the first non-root system user on Debian-based
images (`python:3.9-slim` is Debian Bookworm slim). The `adduser --no-create-home` flag
avoids creating `/home/appuser` as a writable directory, keeping the filesystem
footprint minimal.

The `WORKDIR /app` set on Dockerfile line 3 must be owned or writable by `appuser`. Since
`COPY ./app /app` runs before the `adduser` directive in the current Dockerfile, the
files will be owned by root. The `RUN adduser` line must be followed by a `chown`:

```dockerfile
RUN addgroup --system --gid 1000 appuser \
    && adduser --system --uid 1000 --ingroup appuser --no-create-home appuser \
    && chown -R appuser:appuser /app
```

Gunicorn does not need to write to `/app` at runtime — it reads the Python source and
the pre-compiled `.pyc` step is disabled. The `chown` is necessary only so gunicorn can
read the files as `appuser` (read permission is sufficient; the directory does not need
write permission).

## Consequences

### Positive
- Eliminates root-in-container attack surface. An RCE lands at UID 1000 with no
  capability to write outside `/tmp`, no ability to call privileged syscalls
  (`allowPrivilegeEscalation: false`), and no Linux capabilities (`capabilities.drop: ALL`).
- `readOnlyRootFilesystem: true` prevents post-exploitation tooling installation. An
  attacker with RCE cannot `curl` a reverse shell binary into the container filesystem
  without a writable path.
- Complies with the CIS Kubernetes Benchmark (v1.8) controls 5.2.2 (minimize use of
  privileged containers) and 5.7.3 (apply security contexts to pods and containers).
- Satisfies the `restricted` PodSecurity admission policy level. If PodSecurity admission
  is enforced in the namespace at `restricted` (recommended), pods without this
  `securityContext` would be rejected. Adding it now avoids a future blocking upgrade.
- No application code changes required. `app/app.py` has no file I/O beyond gunicorn's
  `/tmp` usage, which is addressed by the `emptyDir` mount.

### Negative / Trade-offs
- The `emptyDir` volume at `/tmp` is ephemeral and node-local. If the pod is evicted or
  the node drains, `/tmp` contents are lost. This is the correct behaviour for temporary
  files, but it means any debugging artefacts written to `/tmp` will not survive pod
  restarts.
- Adding `USER appuser` after `COPY ./app /app` requires the explicit `chown` step,
  which adds a small layer to the image. This is unavoidable given that `COPY` runs as
  root in the Docker build context.
- `capabilities.drop: ALL` removes all Linux capabilities including `NET_BIND_SERVICE`.
  Port 5000 is above 1024, so `NET_BIND_SERVICE` is not needed. However, if the port is
  ever changed to 80 or 443, `NET_BIND_SERVICE` must be explicitly added back via
  `capabilities.add: [NET_BIND_SERVICE]` — or the port must remain above 1024.
- Developers running the container locally without `-u 1000` or with volume mounts owned
  by root may encounter permission errors. The `README.md` should document the correct
  `docker run` invocation.

### Risks if not addressed
- A root container with a writable filesystem is one RCE away from full container
  compromise and potential node escape. Given that Flask and gunicorn have had CVEs
  involving arbitrary code execution (e.g., Werkzeug path traversal CVEs), this is
  a realistic — not theoretical — threat model.
- Kubernetes admission controllers configured with `PodSecurity: restricted` will reject
  pods without a compliant `securityContext`. If the namespace is upgraded to `restricted`
  enforcement at any point (the recommended eventual state), existing pods without
  `securityContext` will fail to reschedule after node evictions.

## Alternatives Considered

### Option A: runAsNonRoot: true without readOnlyRootFilesystem
- **Description:** Set `runAsNonRoot: true`, `runAsUser: 1000`, and
  `allowPrivilegeEscalation: false`, but omit `readOnlyRootFilesystem: true`. Avoids
  the need for the `emptyDir` volume entirely.
- **Why rejected:** A non-root process with a writable root filesystem can still install
  tooling into user-writable paths (`~/.local/bin`, `/tmp` if not a separate volume,
  any world-writable directory). The defence-in-depth value of `readOnlyRootFilesystem`
  is significant: it eliminates the write vector entirely rather than just reducing the
  blast radius via privilege drop. The gunicorn `/tmp` requirement is a known, bounded
  case that is trivially solved with one `emptyDir` volume. The trade-off (one extra
  volume declaration) is not proportionate to abandoning filesystem immutability.

### Option B: Distroless base image instead of python:3.9-slim
- **Description:** Replace `FROM python:3.9-slim` with a Google Distroless Python image.
  Distroless images contain no shell, no package manager, and no standard Unix tooling —
  making post-exploitation significantly harder without requiring explicit `securityContext`
  directives.
- **Why rejected:** Distroless Python images (`gcr.io/distroless/python3`) do not include
  `pip`. The `RUN pip install flask gunicorn` step in the Dockerfile (line 7) would need
  to be restructured as a multi-stage build where the `pip install` runs in a builder
  stage and the resulting site-packages are copied into the distroless final stage. This
  is a valid and recommended long-term direction, but it is a larger Dockerfile refactor
  than the current ADR scope. `securityContext` plus `readOnlyRootFilesystem` achieves
  the same runtime posture without requiring a build pipeline change. Distroless migration
  should be considered as a follow-up once the security context baseline is in place.

## Implementation Notes

- **Implemented by:** devops-senior-engineer
- **Date:** 2026-06-02
- **Files changed:**
  - `Dockerfile` — already regenerated by dockerfile-generator skill; creates `appgroup` (GID 1001) and `appuser` (UID 1001); sets `USER appuser` before `EXPOSE`; uses `COPY --chown=appuser:appgroup`
  - `k8s/blue-deployment.yaml` — added `securityContext` (runAsNonRoot, runAsUser 1001, allowPrivilegeEscalation false, readOnlyRootFilesystem true, capabilities.drop ALL); added `emptyDir` volume at /tmp for gunicorn heartbeat files
  - `k8s/green-deployment.yaml` — same securityContext and emptyDir volume as blue
- **Note:** UID 1001 is used (not 1000 as written in the ADR body) because the Dockerfile was regenerated with GID/UID 1001. The securityContext runAsUser is aligned to the actual Dockerfile USER. The ADR body references 1000 as the conventional Debian value; the Alpine-based Dockerfile used 1001 — this is intentional and consistent.

## Security Review

- **Reviewed by:** devsecops-senior-engineer
- **Date:** 2026-06-02
- **Findings:**
  - POSITIVE: Container securityContext correctly implemented: runAsNonRoot, runAsUser 1001, allowPrivilegeEscalation false, readOnlyRootFilesystem true, capabilities.drop ALL. emptyDir at /tmp correctly provided for gunicorn heartbeat files. Dockerfile USER appuser (UID 1001) matches manifest runAsUser 1001 — alignment confirmed.
  - MEDIUM (fixed in this audit): Missing `runAsGroup: 1001` in both deployment securityContexts. Without runAsGroup, the supplementary group defaults to GID 0 (root group) on some container runtimes, potentially granting group-level write access to root-owned files. Added by devsecops-senior-engineer.
  - MEDIUM (fixed in this audit): Missing `automountServiceAccountToken: false` at the pod spec level. By default Kubernetes mounts a service account token at `/var/run/secrets/kubernetes.io/serviceaccount/token` in every pod. Since this application makes no Kubernetes API calls, the token is an unnecessary credential that an RCE attacker could use to query the K8s API. Added to both deployment pod specs.
  - MEDIUM (fixed in this audit): Missing `seccompProfile: RuntimeDefault` at the pod level. Without seccomp, the container has unrestricted access to the host kernel's syscall table, enabling exploitation of kernel vulnerabilities via syscalls that the application never legitimately needs. Added pod-level seccompProfile to both deployments.
  - LOW: ADR body specifies `runAsUser: 1000` (Debian convention) but implementation uses UID 1001 (Alpine convention from dockerfile-generator). This inconsistency between ADR text and implementation is noted. The implementation is correct — the Dockerfile and manifest are aligned at 1001. The ADR text should be treated as advisory context, not as a binding spec.
  - LOW: `wget` is installed in the runner stage (`Dockerfile` line 17, `apk add --no-cache wget`) solely for the HEALTHCHECK directive. This adds a network tool to the production image that could be used in post-exploitation to exfiltrate data or download payloads. Preferred alternative: replace the wget healthcheck with a Python-based health check using the standard library (`python -c "import urllib.request; urllib.request.urlopen('http://localhost:5000/health')"`) or use a dedicated minimal binary like `curl` compiled without extra protocols. Not fixed in this cycle as it requires testing the health check replacement; tracked as follow-up.
- **Final status:** Accepted
