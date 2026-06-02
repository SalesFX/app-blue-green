# ── builder ──────────────────────────────────────────────────────────────────
FROM python:3.12-alpine AS builder
WORKDIR /app

RUN apk add --no-cache gcc musl-dev

COPY app/requirements.txt ./
RUN pip install --no-cache-dir --prefix=/install -r requirements.txt

# ── runner ───────────────────────────────────────────────────────────────────
FROM python:3.12-alpine AS runner
WORKDIR /app

ENV PYTHONDONTWRITEBYTECODE=1
ENV PYTHONUNBUFFERED=1

RUN apk add --no-cache wget && \
    addgroup --system --gid 1001 appgroup && \
    adduser --system --uid 1001 --ingroup appgroup appuser

COPY --from=builder /install /usr/local
COPY --chown=appuser:appgroup app/ .

USER appuser

EXPOSE 5000

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD wget --no-verbose --tries=1 --spider http://localhost:5000/health || exit 1

CMD ["gunicorn", "--bind", "0.0.0.0:5000", "--timeout", "120", "--workers", "2", "app:app"]
