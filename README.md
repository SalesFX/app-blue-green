# Blue-Green Deployment on AWS EKS

[![Blue-Green Deploy](https://github.com/SalesFX/app-blue-green/actions/workflows/deploy.yml/badge.svg)](https://github.com/SalesFX/app-blue-green/actions/workflows/deploy.yml)
![Terraform](https://img.shields.io/badge/Terraform-5_stacks-7B42BC?logo=terraform&logoColor=white)
![Kubernetes](https://img.shields.io/badge/EKS-1.31-326CE5?logo=kubernetes&logoColor=white)
![Python](https://img.shields.io/badge/Python-3.12-3776AB?logo=python&logoColor=white)
![Docker](https://img.shields.io/badge/Docker-multi--stage-2496ED?logo=docker&logoColor=white)
![Security](https://img.shields.io/badge/Security-Trivy%20%2B%20Checkov-FF6B35?logo=shield&logoColor=white)
![OIDC](https://img.shields.io/badge/Auth-OIDC%20sem%20chaves-success?logo=amazonaws&logoColor=white)

Este projeto demonstra uma estrategia completa de **blue-green deployment** na AWS com zero downtime, implementada do zero com infraestrutura como codigo, pipeline de CI/CD seguro e boas praticas de seguranca em containers. A cada deploy, o novo ambiente sobe em paralelo com o ativo, passa por health checks automaticos e somente entao o seletor do Service e comutado, tornando o rollback instantaneo sem necessidade de novo build ou indisponibilidade.

---

## Demonstracao

### Workflow dispatch

![Workflow dispatch blue-green](docs/images/Blue-Green-Deploy.png)

### Pipeline completo

![Pipeline GitHub Actions](docs/images/pipeline-deploy.png)

### Interfaces dos ambientes

| Ambiente Blue | Ambiente Green |
|:---:|:---:|
| ![Frontend Blue](docs/images/front-blue.png) | ![Frontend Green](docs/images/front-green.png) |

---

## Como funciona

```mermaid
flowchart TD
    DEV([Desenvolvedor]) -->|push / workflow_dispatch| GA[GitHub Actions]

    subgraph pipeline["Pipeline CI/CD"]
        GA --> CHK[Checkov\nIaC scan nos manifests k8s]
        CHK --> OIDC[OIDC Auth\nToken JWT temporario 15min]
        OIDC --> BUILD[Docker build\nmulti-stage alpine]
        BUILD --> ECR[(Amazon ECR\npush SHA + env-latest)]
        ECR --> TRIVY[Trivy\nscan CVE critico]
        TRIVY -->|CVE critico encontrado| BLOCK([Deploy bloqueado])
        TRIVY -->|sem CVE critico| DEPLOY[kubectl apply\ndeployment standby]
        DEPLOY --> HC[Health check\nrollout status + pod ready\ntimeout 300s]
        HC -->|pods prontos| SWITCH[kubectl patch service\nswitch selector]
        HC -->|timeout| FAIL([Deploy falha])
        SWITCH --> ING[Aplicar Ingress]
        ING --> VERIFY[Verificar deployment\nstatus final]
    end

    subgraph eks["AWS EKS - Namespace blue-green-demo"]
        BLUE[blue-deployment\n2 replicas]
        GREEN[green-deployment\n2 replicas]
        SVC[ClusterIP Service\nselector: app=blue ou green]
        ALB[AWS ALB\nIngress externo]
        SVC --> BLUE
        SVC --> GREEN
        ALB --> SVC
    end

    SWITCH --> SVC
    VERIFY --> ALB
```

---

## Arquitetura AWS

```mermaid
graph TB
    subgraph github["GitHub"]
        REPO[Repositorio\napp-blue-green]
        GA[GitHub Actions\nworkflow_dispatch]
        REPO --> GA
    end

    subgraph aws["AWS Account"]
        subgraph iam["IAM"]
            OIDC_P[OIDC Provider\ngithub OIDC]
            ROLE[IAM Role\ngithub-actions-role]
            OIDC_P --> ROLE
        end

        subgraph s3["S3"]
            TF_STATE[Bucket\nterraform-state]
        end

        subgraph ecr["Amazon ECR"]
            REPO_ECR[Repositorio\ndevops-ia/production/blue-green-demo\nscan on push habilitado]
        end

        subgraph vpc["VPC - 10.0.0.0/16"]
            subgraph pub["Subnets Publicas"]
                ALB_NODE[AWS ALB\nLoad Balancer]
            end

            subgraph priv["Subnets Privadas"]
                subgraph eks["EKS Cluster - devops-ia-production"]
                    subgraph ng["Node Group"]
                        subgraph ns["Namespace: blue-green-demo"]
                            BLUE[blue-deployment\n2 pods]
                            GREEN[green-deployment\n2 pods]
                            SVC[ClusterIP Service\nblu-green-service]
                            ING[Ingress\nALB Controller]
                            NP[NetworkPolicy]
                            PDB[PodDisruptionBudget]
                            SVC --> BLUE
                            SVC --> GREEN
                            ING --> SVC
                        end
                    end
                end
            end

            ALB_NODE --> ING
        end
    end

    GA -->|assume role OIDC| ROLE
    GA -->|push imagem| REPO_ECR
    GA -->|kubectl deploy + patch| SVC
    REPO_ECR -->|pull imagem| BLUE
    REPO_ECR -->|pull imagem| GREEN
    TF_STATE -.->|estado remoto| eks

    USER([Usuario]) --> ALB_NODE
```

---

## Stack

| Camada | Tecnologia |
|---|---|
| Aplicacao | Python 3.12 / Flask 3.1.0 / Gunicorn 23.0.0 |
| Container | Docker multi-stage, imagem base `python:3.12-alpine` (~88 MB) |
| Orquestracao | Kubernetes 1.31 no AWS EKS |
| CI/CD | GitHub Actions com OIDC (sem credenciais estaticas) |
| Registry | Amazon ECR com scan on push |
| Infraestrutura | Terraform 5 stacks modulares, estado remoto no S3 |
| Load Balancer | AWS ALB via AWS Load Balancer Controller (Helm) |
| Seguranca | Trivy (scan de imagem), Checkov (IaC), container non-root, NetworkPolicy, PDB |

---

## Estrutura do projeto

```
.
app/
  app.py                  Rotas Flask: / (UI) e /health (probe)
  blue_config.py          Configuracao de tema blue
  green_config.py         Configuracao de tema green
  requirements.txt        Dependencias pinadas
  templates/index.html    UI com tema dinamico
  static/css/             Estilos blue, green e base
  static/js/main.js       Scripts frontend

k8s/
  namespace.yaml          Namespace com labels padrao
  blue-deployment.yaml    Deployment blue (securityContext, emptyDir, probes)
  green-deployment.yaml   Deployment green
  service.yaml            ClusterIP (seletor aponta para blue ou green)
  ingress.yaml            ALB Ingress (entry point externo)
  network-policy.yaml     Restricao de ingress/egress por namespace
  pdb.yaml                PodDisruptionBudget (blue + green, minAvailable: 1)

terraform/
  00-remote-backend/      S3 + DynamoDB para estado Terraform
  01-networking/          VPC, subnets publicas/privadas, NAT Gateway
  02-eks/                 Cluster EKS, node group, repositorio ECR
  03-ci-cd/               OIDC provider + IAM role para GitHub Actions
  04-addons/              AWS Load Balancer Controller via Helm

.github/workflows/
  deploy.yml              Pipeline completo: scan, build, push, deploy, switch

switch-deployment.sh      Script de rollback instantaneo sem novo build

docs/
  adr/                    5 Architecture Decision Records
  security/               Relatorio de auditoria de seguranca
  images/                 Screenshots do projeto

.claude/agents/
  devops-architect-engineer.md    Agente: analise de arquitetura e ADRs
  devops-senior-engineer.md       Agente: implementacao de ADRs
  devsecops-senior-engineer.md    Agente: auditoria de seguranca
```

---

## Pre-requisitos

- AWS CLI configurado com perfil ou role com permissoes de EKS, ECR e IAM
- Terraform >= 1.5
- kubectl compativel com EKS 1.31
- Docker (para build local opcional)
- Conta GitHub com Actions habilitado e permissao para criar secrets

---

## Setup do zero

### 1. Provisionar a infraestrutura AWS

Execute os stacks Terraform em ordem, pois cada um depende dos outputs do anterior:

```bash
cd terraform/00-remote-backend && terraform init && terraform apply -var-file="envs/production.tfvars"
cd ../01-networking             && terraform init && terraform apply -var-file="envs/production.tfvars"
cd ../02-eks                    && terraform init && terraform apply -var-file="envs/production.tfvars"
cd ../03-ci-cd                  && terraform init && terraform apply -var-file="envs/production.tfvars"
cd ../04-addons                 && terraform init && terraform apply -var-file="envs/production.tfvars"
```

### 2. Configurar o secret no GitHub

```
Repositorio > Settings > Secrets and variables > Actions > New repository secret

Nome:  AWS_ROLE_ARN
Valor: <ARN da role criada pelo stack 03, output: github_actions_role_arn>
```

### 3. Aplicar os recursos base no cluster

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
GitHub > Actions > Blue-Green Deploy > Run workflow > Selecione "blue" > Run workflow
```

---

## Uso no dia a dia

**Fazer deploy de nova versao:**

```
GitHub > Actions > Blue-Green Deploy > Run workflow > Selecione o ambiente standby (blue ou green)
```

**Verificar qual ambiente esta ativo:**

```bash
kubectl get svc blue-green-service -n blue-green-demo \
  -o jsonpath='{.spec.selector}' && echo
```

**Rollback instantaneo (sem novo build):**

```bash
./switch-deployment.sh blue   # ou green
```

**Ver a URL publica do ALB:**

```bash
kubectl get ingress blue-green-ingress -n blue-green-demo
```

**Verificar status dos pods:**

```bash
kubectl get pods -n blue-green-demo -o wide
```

---

## Seguranca

| Controle | Implementacao |
|---|---|
| Autenticacao AWS | OIDC com token JWT temporario (15 min), sem `AWS_ACCESS_KEY_ID` estatico |
| Scan de imagem | Trivy bloqueia o deploy automaticamente se houver CVE critico |
| Scan de IaC | Checkov valida os manifests Kubernetes antes de qualquer `kubectl apply` |
| Container non-root | Imagem roda como `appuser` UID 1001 com `readOnlyRootFilesystem: true` |
| Isolamento de rede | NetworkPolicy restringe ingress e egress no namespace `blue-green-demo` |
| Alta disponibilidade | PodDisruptionBudget garante minimo 1 replica durante manutencao de nodes |

Relatorio completo de auditoria: [`docs/security/SEC-REPORT-001-initial-audit.md`](docs/security/SEC-REPORT-001-initial-audit.md)

---

## Decisoes arquiteturais

Todas as decisoes tecnicas relevantes estao documentadas em [`docs/adr/`](docs/adr/):

| ADR | Decisao |
|---|---|
| [ADR-001](docs/adr/ADR-001-blue-green-traffic-switch.md) | Switch de trafego via `kubectl patch` no seletor do Service com health check pre-switch |
| [ADR-002](docs/adr/ADR-002-cicd-tool-and-registry.md) | GitHub Actions + ECR substituindo Jenkins + Docker Hub |
| [ADR-003](docs/adr/ADR-003-alb-ingress-replace-loadbalancer.md) | ALB via Ingress substituindo Service do tipo LoadBalancer |
| [ADR-004](docs/adr/ADR-004-decouple-deploy-env-from-build.md) | Imagem Docker neutra sem `ARG DEPLOY_ENV` no build |
| [ADR-005](docs/adr/ADR-005-container-security-context.md) | Container non-root com `readOnlyRootFilesystem` e `securityContext` restrito |

---

## Autor

**Samuel Sales** -- DevOps Engineer

[![GitHub](https://img.shields.io/badge/GitHub-SalesFX-181717?logo=github&logoColor=white)](https://github.com/SalesFX)
[![LinkedIn](https://img.shields.io/badge/LinkedIn-Samuel%20Sales-0A66C2?logo=linkedin&logoColor=white)](https://www.linkedin.com/in/samuelsalesme)
