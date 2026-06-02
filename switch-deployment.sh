#!/bin/bash
# Script to switch traffic between blue and green deployments.
# Pre-requisite: kubectl must be configured with access to the devops-ia-production cluster.

set -euo pipefail

NAMESPACE="blue-green-demo"

# Colors for output
COLOR_GREEN='\033[0;32m'
COLOR_BLUE='\033[0;34m'
COLOR_RESET='\033[0m'

if [ $# -ne 1 ]; then
  echo "Usage: $0 <blue|green>"
  exit 1
fi

ENVIRONMENT="$1"

if [[ "$ENVIRONMENT" != "blue" && "$ENVIRONMENT" != "green" ]]; then
  echo "Error: Environment must be either 'blue' or 'green'"
  exit 1
fi

# Pre-switch health check: verify that target environment pods are Ready
echo "Checking that ${ENVIRONMENT} pods are Ready before switching traffic..."
if ! kubectl wait \
  --for=condition=ready pods \
  -l "app=${ENVIRONMENT}-app" \
  --namespace="${NAMESPACE}" \
  --timeout=60s; then
  echo "Error: ${ENVIRONMENT} pods are not Ready. Aborting traffic switch."
  echo "Run: kubectl get pods -l app=${ENVIRONMENT}-app --namespace=${NAMESPACE} -o wide"
  exit 1
fi

# Switch the service selector
echo "Switching traffic to ${ENVIRONMENT} environment..."
kubectl patch service blue-green-service \
  --namespace="${NAMESPACE}" \
  -p "{\"spec\":{\"selector\":{\"app\":\"${ENVIRONMENT}-app\"}}}"

if [[ "$ENVIRONMENT" == "blue" ]]; then
  echo -e "${COLOR_BLUE}Successfully switched to BLUE environment.${COLOR_RESET}"
else
  echo -e "${COLOR_GREEN}Successfully switched to GREEN environment.${COLOR_RESET}"
fi

# Print Ingress hostname for convenience
echo ""
echo "ALB hostname:"
kubectl get ingress blue-green-ingress \
  --namespace="${NAMESPACE}" \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || \
  echo "(Ingress not yet provisioned — check: kubectl get ingress -n ${NAMESPACE})"
echo ""

echo "Active pods serving traffic:"
kubectl get pods -l "app=${ENVIRONMENT}-app" --namespace="${NAMESPACE}" -o wide
