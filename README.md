# Blue-Green Deployment on AWS EKS

[![Blue-Green Deploy](https://github.com/SalesFX/app-blue-green/actions/workflows/deploy.yml/badge.svg)](https://github.com/SalesFX/app-blue-green/actions/workflows/deploy.yml)
![Terraform](https://img.shields.io/badge/Terraform-5-7B42BC?logo=terraform)
![Kubernetes](https://img.shields.io/badge/EKS-1.31-326CE5?logo=kubernetes)
![Python](https://img.shields.io/badge/Python-3.12-3776AB?logo=python)
![Docker](https://img.shields.io/badge/Docker-multi--stage-2496ED?logo=docker)

Projeto completo de blue-green deployment rodando na AWS com zero downtime. A cada deploy, o novo ambiente sobe em paralelo com o ativo, recebe health check, e so entao o trafego e comutado. Rollback e instantaneo via script sem necessidade de novo build.

---

## Demonstracao

<!-- Adicione screenshots da UI blue e green -->
<!-- Tire print do navegador acessando o ALB com blue e depois com green -->
<!-- Salve em docs/images/blue-ui.png e docs/images/green-ui.png -->

| Ambiente Blue | Ambiente Green |
|---|---|
| ![Blue UI](docs/images/blue-ui.png) | ![Green UI](docs/images/green-ui.png) |

<!-- Screenshot do pipeline no GitHub Actions -->
<!-- Salve em docs/images/pipeline.png -->
![Pipeline](docs/images/pipeline.png)

---

## Como funciona o blue-green

```
PRODUCAO NORMAL
  [ALB] --> [blue-service] --> [blue pods v1]
             green pods ficam em standby

NOVO DEPLOY (v2)
  1. GitHub Actions sobe v2 nos green pods
  2. Aguarda todos os pods ficarem Ready
  3. Patch do Service: selector blue-app --> green-app
  4. [ALB] --> [green pods v2]   (trafego comutado, zero downtime)
  5. Blue pods ficam em standby com v1 para rollback

ROLLBACK (se v2 tiver problema)
  ./switch-deployment.sh blue
  [ALB] --> [blue pods v1]   (instantaneo, sem novo build)
```

---

## Arquitetura

```
GitHub
  |
  | push / workflow_dispatch
  v
GitHub Actions Runner
  |-- Checkov (IaC scan)
  |-- docker build
  |-- Trivy (CVE scan)
  |-- aws eks update-kubeconfig
  |-- kubectl apply (blue ou green deployment)
  |-- kubectl wait --for=condition=ready
  |-- kubectl patch service (switch de trafego)
  v
Amazon ECR
  (imagem armazenada: devops-ia/production/blue-green-demo)

AWS EKS Cluster (devops-ia-production)
  Namespace: blue-green-demo
  |
  |-- blue-deployment  (2 replicas)  <-- ativo ou standby
  |-- green-deployment (2 replicas)  <-- ativo ou standby
  |-- blue-green-service (ClusterIP)
  |-- blue-green-ingress (ALB)
  |-- NetworkPolicy
  |-- PodDisruptionBudget (blue + green)
  v
AWS ALB
  URL unico, sem downtime durante o switch
```

---

## Stack

| Camada | Tecnologia |
|---|---|
| App | Python 3.12 / Flask 3.1.0 / Gunicorn 23.0.0 |
| Container | Docker multi-stage, python:3.12-alpine (88MB) |
| Orquestracao | Kubernetes 1.31 no AWS EKS |
| CI/CD | GitHub Actions com OIDC (sem credenciais estaticas) |
| Registry | Amazon ECR com scan on push |
| Infra | Terraform (5 stacks, estado no S3) |
| Load Balancer | AWS ALB via AWS Load Balancer Controller |
| Seguranca | Trivy (imagem), Checkov (IaC), non-root container |

---

## Pipeline

Cada deploy passa por 6 etapas antes de tocar em producao:

```
Checkout
   |
Checkov (IaC scan nos manifests k8s)
   |
OIDC Auth (credenciais temporarias AWS, sem chaves estaticas)
   |
Docker build + push ECR
   |
Trivy (bloqueia se houver CVE critico na imagem)
   |
kubectl deploy + wait Ready + switch selector
```

---

## Estrutura do projeto

```
app/                    Aplicacao Flask
  app.py                Rotas: / e /health
  requirements.txt      Dependencias pinadas (flask, gunicorn)
  templates/index.html  UI com tema blue ou green
  static/               CSS e JS

k8s/
  namespace.yaml        Namespace com labels
  blue-deployment.yaml  Deployment blue (securityContext, emptyDir)
  green-deployment.yaml Deployment green
  service.yaml          ClusterIP (selector aponta para blue ou green)
  ingress.yaml          ALB Ingress (entry point externo)
  network-policy.yaml   Restricao ingress/egress por namespace
  pdb.yaml              PodDisruptionBudget (blue + green)

terraform/
  00-remote-backend/    S3 para estado Terraform
  01-networking/        VPC, subnets publicas/privadas, NAT Gateway
  02-eks/               Cluster EKS, node group, ECR repos
  03-ci-cd/             OIDC provider + IAM role GitHub Actions
  04-addons/            AWS Load Balancer Controller (Helm)

.github/workflows/
  deploy.yml            Pipeline completo de deploy

docs/
  adr/                  5 Architecture Decision Records
  security/             Security audit report (Trivy, Checkov, K8s)

.claude/agents/
  devops-architect-engineer.md    Analisa arquitetura e escreve ADRs
  devops-senior-engineer.md       Implementa ADRs
  devsecops-senior-engineer.md    Auditoria de seguranca
```

---

## Pre-requisitos

- AWS CLI configurado (`aws configure` ou role/profile)
- Terraform >= 1.5
- kubectl
- Docker
- Conta GitHub com Actions habilitado

---

## Como subir do zero

### 1. Infra AWS

```bash
# Em ordem — cada stack depende da anterior
cd terraform/00-remote-backend && terraform init && terraform apply -var-file="envs/production.tfvars"
cd ../01-networking            && terraform init && terraform apply -var-file="envs/production.tfvars"
cd ../02-eks                   && terraform init && terraform apply -var-file="envs/production.tfvars"
cd ../03-ci-cd                 && terraform init && terraform apply -var-file="envs/production.tfvars"
cd ../04-addons                && terraform init && terraform apply -var-file="envs/production.tfvars"
```

### 2. Secret no GitHub

```
Settings > Secrets > Actions > New repository secret

Nome:  AWS_ROLE_ARN
Valor: (ARN da role criada pelo Stack 03 — output: github_actions_role_arn)
```

### 3. Namespace e recursos base

```bash
aws eks update-kubeconfig --region us-east-1 --name devops-ia-production

kubectl apply -f k8s/namespace.yaml
kubectl apply -f k8s/network-policy.yaml
kubectl apply -f k8s/service.yaml
kubectl apply -f k8s/pdb.yaml
kubectl apply -f k8s/ingress.yaml
```

### 4. Primeiro deploy

```
GitHub > Actions > Blue-Green Deploy > Run workflow > blue
```

---

## Como usar no dia a dia

**Subir nova versao:**
```
Actions > Blue-Green Deploy > Run workflow > (escolha o standby)
```

**Ver qual ambiente esta ativo:**
```bash
kubectl get svc blue-green-service -n blue-green-demo -o jsonpath='{.spec.selector}'
```

**Rollback instantaneo:**
```bash
./switch-deployment.sh blue   # ou green
```

**Ver URL do ALB:**
```bash
kubectl get ingress blue-green-ingress -n blue-green-demo
```

---

## Seguranca

- Autenticacao AWS via OIDC — token JWT temporario (15min), sem `AWS_ACCESS_KEY_ID` estatico
- Imagem Docker roda como `appuser` UID 1001, filesystem read-only
- Trivy bloqueia o deploy se houver CVE critico na imagem
- Checkov valida os manifests K8s antes de qualquer apply
- NetworkPolicy restringe ingress/egress no namespace
- PodDisruptionBudget garante minimo 1 replica durante manutencao de nodes

Ver relatorio completo: [`docs/security/SEC-REPORT-001-initial-audit.md`](docs/security/SEC-REPORT-001-initial-audit.md)

---

## Decisoes arquiteturais

Todas documentadas em [`docs/adr/`](docs/adr/):

| ADR | Decisao |
|---|---|
| [ADR-001](docs/adr/ADR-001-blue-green-traffic-switch.md) | Switch via kubectl patch no Service selector com pre-switch health check |
| [ADR-002](docs/adr/ADR-002-cicd-tool-and-registry.md) | GitHub Actions + ECR substituindo Jenkins + Docker Hub |
| [ADR-003](docs/adr/ADR-003-alb-ingress-replace-loadbalancer.md) | ALB via Ingress substituindo type LoadBalancer |
| [ADR-004](docs/adr/ADR-004-decouple-deploy-env-from-build.md) | Imagem Docker neutra sem ARG DEPLOY_ENV |
| [ADR-005](docs/adr/ADR-005-container-security-context.md) | Container non-root com readOnlyRootFilesystem |

---

## Autor

**Samuel Sales** — DevOps Engineer

[![GitHub](https://img.shields.io/badge/GitHub-SalesFX-181717?logo=github)](https://github.com/SalesFX)
[![LinkedIn](https://img.shields.io/badge/LinkedIn-Samuel%20Sales-0A66C2?logo=linkedin)](https://www.linkedin.com/in/samuel-sales)
