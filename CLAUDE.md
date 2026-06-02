# CLAUDE.md

## Projeto

Blue-green deployment demo na AWS. App Flask containerizada com Docker, orquestrada no EKS via Kubernetes, deployada por GitHub Actions com OIDC. Toda a infra e gerenciada por Terraform em 5 stacks sequenciais.

## Stack

- **App**: Python 3.12 / Flask 3.1.0 / Gunicorn 23.0.0
- **Container**: Docker multi-stage, python:3.12-alpine, usuario appuser UID 1001
- **Orquestracao**: Kubernetes 1.31 no AWS EKS
- **CI/CD**: GitHub Actions com OIDC (role `devops-ia-production-github-actions`)
- **Registry**: Amazon ECR `devops-ia/production/blue-green-demo`
- **Infra**: Terraform, backend no S3 `devops-ia-production-terraform-state-074994084847`
- **Cluster**: `devops-ia-production`, us-east-1, 4x t3.small

## Arquivos principais

| Arquivo | Funcao |
|---|---|
| `app/app.py` | Aplicacao Flask. Le DEPLOY_ENV de os.environ em runtime |
| `app/requirements.txt` | Dependencias pinadas (flask==3.1.0, gunicorn==23.0.0) |
| `Dockerfile` | Multi-stage build. Nao tem ARG DEPLOY_ENV (ADR-004) |
| `k8s/blue-deployment.yaml` | Deployment blue com securityContext (ADR-005) |
| `k8s/green-deployment.yaml` | Deployment green com securityContext (ADR-005) |
| `k8s/service.yaml` | ClusterIP, selector aponta para blue-app ou green-app |
| `k8s/ingress.yaml` | ALB Ingress via AWS Load Balancer Controller (ADR-003) |
| `k8s/network-policy.yaml` | Restricao de ingress/egress no namespace |
| `.github/workflows/deploy.yml` | Pipeline GitHub Actions (ADR-002) |
| `switch-deployment.sh` | Script manual de switch com pre-check de saude |

## Terraform (ordem de apply)

```
terraform/00-remote-backend/   S3 state (aplicar primeiro, sem backend remoto)
terraform/01-networking/       VPC + subnets + NAT Gateway
terraform/02-eks/              EKS cluster + node group + ECR repos
terraform/03-ci-cd/            OIDC GitHub Actions + IAM role ECR push
terraform/04-addons/           AWS Load Balancer Controller (Helm)
```

Cada stack usa `envs/production.tfvars`. Sempre rodar `terraform init` antes do primeiro apply.

## Agents Claude Code

Os agentes em `.claude/agents/` seguem um fluxo de handoff via ADRs:

1. `/agent devops-architect-engineer` analisa e escreve ADR em `docs/adr/` com status `Proposed`
2. `/agent devops-senior-engineer` le o ADR, implementa, atualiza status para `Implemented`
3. `/agent devsecops-senior-engineer` audita, aplica seguranca, atualiza para `Accepted` ou `Rejected`

## ADRs em vigor

Todos em `docs/adr/`, status `Accepted`:

- ADR-001: Switch de trafego via kubectl patch no Service selector + pre-switch health check
- ADR-002: GitHub Actions + ECR (Jenkins e Docker Hub removidos)
- ADR-003: ALB via Ingress com AWS LBC (type LoadBalancer removido)
- ADR-004: Imagem Docker neutra, DEPLOY_ENV so em runtime via K8s env var
- ADR-005: Container non-root (UID 1001), readOnlyRootFilesystem, emptyDir em /tmp

## Comandos frequentes

```bash
# Verificar ambiente ativo
kubectl get svc blue-green-service -n blue-green-demo -o jsonpath='{.spec.selector}'

# Switch manual
./switch-deployment.sh blue
./switch-deployment.sh green

# Ver URL do ALB
kubectl get ingress blue-green-ingress -n blue-green-demo

# Ver pods ativos
kubectl get pods -n blue-green-demo -o wide

# Atualizar kubeconfig
aws eks update-kubeconfig --region us-east-1 --name devops-ia-production
```

## Convencoes de commit

- Nunca usar travessao (--) nas mensagens de commit
- Formato: `tipo: descricao curta no imperativo`
- Tipos: feat, fix, chore, docs, ci, infra
- Exemplo: `feat: add pre-switch health check to deploy workflow`

## Variaveis importantes

| Variavel | Valor |
|---|---|
| Cluster | devops-ia-production |
| Namespace | blue-green-demo |
| ECR repo | devops-ia/production/blue-green-demo |
| Account ID | 074994084847 |
| Region | us-east-1 |
| OIDC Role | devops-ia-production-github-actions |

## Known issues

- EKS access entry para adm-user criada automaticamente pelo bootstrap (nao gerenciada pelo Terraform). Sem impacto operacional.
- EBS CSI Driver e Metrics Server nao instalados (nao necessarios para esta demo).
- EKS API endpoint publico sem restricao de CIDR (ver SEC-REPORT-001 finding H-004).
