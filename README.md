# Blue-Green Deployment on AWS EKS

Demo completo de blue-green deployment usando Flask, Docker, Kubernetes, GitHub Actions e Terraform na AWS.

## Como funciona o blue-green

Dois ambientes identicos rodam em paralelo no mesmo cluster EKS:

- **Blue**: ambiente ativo recebendo trafego de producao
- **Green**: ambiente em standby, recebe o novo deploy

O switch de trafego e feito alterando o `selector` do Kubernetes Service para apontar para o novo ambiente. O rollback e instantaneo, basta reverter o selector.

```
[GitHub Actions] --> build imagem --> push ECR
                --> deploy blue ou green
                --> aguarda pods Ready
                --> patch service selector
                --> trafego comuta sem downtime
```

## Stack

| Camada | Tecnologia |
|---|---|
| App | Python 3.12 / Flask / Gunicorn |
| Container | Docker multi-stage (88MB) |
| Orquestracao | Kubernetes (AWS EKS 1.31) |
| CI/CD | GitHub Actions + OIDC |
| Registry | Amazon ECR |
| Infra | Terraform (5 stacks) |
| Load Balancer | AWS ALB via AWS Load Balancer Controller |

## Estrutura do projeto

```
app/                    Aplicacao Flask
  app.py                Rotas / e /health
  requirements.txt      Dependencias pinadas
  templates/            HTML com estilo blue ou green
  static/               CSS e JS

k8s/
  blue-deployment.yaml  Deployment ambiente blue
  green-deployment.yaml Deployment ambiente green
  service.yaml          ClusterIP service
  ingress.yaml          ALB Ingress (entry point externo)
  network-policy.yaml   Restricao de trafego por namespace

terraform/
  00-remote-backend/    S3 para estado Terraform
  01-networking/        VPC, subnets, NAT Gateway
  02-eks/               Cluster EKS, node group, ECR
  03-ci-cd/             OIDC provider para GitHub Actions
  04-addons/            AWS Load Balancer Controller

.github/workflows/
  deploy.yml            Pipeline de deploy blue ou green

docs/
  adr/                  Architecture Decision Records
  security/             Security audit reports

.claude/agents/
  devops-architect-engineer.md
  devops-senior-engineer.md
  devsecops-senior-engineer.md
```

## Infra AWS

| Recurso | Stack |
|---|---|
| S3 state bucket | 00-remote-backend |
| VPC + subnets + NAT | 01-networking |
| EKS cluster + ECR | 02-eks |
| OIDC role GitHub Actions | 03-ci-cd |
| AWS Load Balancer Controller | 04-addons |

### Subir a infra

```bash
for stack in 00-remote-backend 01-networking 02-eks 03-ci-cd 04-addons; do
  cd terraform/$stack
  terraform init && terraform apply -var-file="envs/production.tfvars"
  cd ../..
done
```

## Deploy

1. Acesse **Actions** no GitHub
2. Selecione **Blue-Green Deploy**
3. Clique em **Run workflow**
4. Escolha `blue` ou `green`

O pipeline so comuta o trafego depois que os pods do novo ambiente estao `Ready`.

## Rollback

```bash
./switch-deployment.sh blue
```

Ou direto via kubectl:

```bash
kubectl patch service blue-green-service \
  -n blue-green-demo \
  -p '{"spec":{"selector":{"app":"blue-app"}}}'
```

## Verificar ambiente ativo

```bash
kubectl get service blue-green-service -n blue-green-demo \
  -o jsonpath='{.spec.selector}'

kubectl get ingress blue-green-ingress -n blue-green-demo
```

## Secret necessario no GitHub

```
AWS_ROLE_ARN = arn:aws:iam::074994084847:role/devops-ia-production-github-actions
```

## ADRs

Decisoes arquiteturais em `docs/adr/`:

| ADR | Decisao |
|---|---|
| ADR-001 | Switch via kubectl patch no Service selector |
| ADR-002 | GitHub Actions + ECR |
| ADR-003 | ALB via Ingress |
| ADR-004 | Imagem neutra sem ARG DEPLOY_ENV |
| ADR-005 | Container non-root com filesystem read-only |
