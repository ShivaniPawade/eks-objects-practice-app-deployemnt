# EKS Practice Project — React + Python + RDS

A minimal todo application used as a vehicle to practice **every core EKS concept**:
OIDC, IRSA, Secrets Manager CSI, ALB Ingress, HPA, Prometheus, CloudWatch, and ArgoCD GitOps.

---

## Architecture Overview

```
Internet
    │
    ▼
[AWS ALB]  ←── aws-load-balancer-controller (IRSA)
    │
    ├── /          → frontend  (React / nginx)
    ├── /todos     → backend   (Python Flask)
    └── /metrics   → backend   (Prometheus endpoint)

backend ──► RDS MySQL (credentials via Secrets Manager + CSI driver)

Prometheus ──► scrapes /metrics  ──► Grafana dashboards
CloudWatch ──► Container Insights (logs + metrics)
ArgoCD     ──► watches Git repo  ──► syncs Helm chart
HPA        ──► scales pods on CPU/memory
```

---

## Prerequisites

| Tool | Install |
|------|---------|
| `aws` CLI v2 | https://docs.aws.amazon.com/cli/latest/userguide/install-cliv2.html |
| `eksctl` | https://eksctl.io/installation/ |
| `kubectl` | https://kubernetes.io/docs/tasks/tools/ |
| `helm` v3 | https://helm.sh/docs/intro/install/ |
| `docker` | https://docs.docker.com/get-docker/ |
| `argocd` CLI | https://argo-cd.readthedocs.io/en/stable/cli_installation/ |

Configure AWS CLI:
```bash
aws configure
# AWS Access Key ID:     <your key>
# AWS Secret Access Key: <your secret>
# Default region name:   ap-south-1
```

---

## Project Structure

```
eks-practice/
├── app/
│   ├── frontend/          # React app + nginx Dockerfile
│   └── backend/           # Flask API + Dockerfile
├── helm/
│   └── eks-app/
│       ├── Chart.yaml
│       ├── values.yaml    # ← edit this
│       └── templates/
│           ├── namespace.yaml
│           ├── serviceaccount.yaml   # IRSA annotation
│           ├── secretproviderclass.yaml  # CSI driver
│           ├── backend.yaml
│           ├── frontend.yaml
│           ├── ingress.yaml          # ALB
│           ├── hpa.yaml
│           └── servicemonitor.yaml   # Prometheus
├── argocd/
│   └── application.yaml
└── scripts/
    ├── bootstrap.sh       # One-shot cluster setup
    └── build-push.sh      # ECR build+push
```

---

## Step-by-Step Setup

### Step 1 — Create the EKS Cluster

```bash
eksctl create cluster \
  --name eks-practice \
  --region ap-south-1 \
  --version 1.29 \
  --nodegroup-name workers \
  --node-type t3.medium \
  --nodes 2 --nodes-min 2 --nodes-max 5 \
  --managed \
  --with-oidc          # ← enables OIDC provider automatically
```

Verify:
```bash
kubectl get nodes
aws eks describe-cluster --name eks-practice --query "cluster.identity.oidc"
```

---

### Step 2 — Enable OIDC & Understand IRSA

**What is OIDC / IRSA?**

- EKS creates an OIDC issuer URL for your cluster (e.g. `https://oidc.eks.ap-south-1.amazonaws.com/id/EXAMPLED539D4633E53DE1B71EXAMPLE`).
- IRSA (IAM Roles for Service Accounts) lets a **Kubernetes ServiceAccount** assume an **IAM Role** — without storing any AWS credentials in the pod.
- The mechanism: pod's projected token → IAM STS `AssumeRoleWithWebIdentity` → temporary credentials.

```bash
# Associate OIDC (already done if you used --with-oidc above)
eksctl utils associate-iam-oidc-provider \
  --cluster eks-practice --region ap-south-1 --approve

# Get the OIDC ID (you need it for trust policies)
OIDC_ID=$(aws eks describe-cluster --name eks-practice \
  --query "cluster.identity.oidc.issuer" --output text | sed 's|https://||')
echo $OIDC_ID
```

---

### Step 3 — Install AWS Load Balancer Controller (ALB Ingress)

The LBC watches Ingress resources and creates/updates AWS ALBs.

**3a. Create the IAM policy:**
```bash
curl -o lbc-policy.json \
  https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/main/docs/install/iam_policy.json

aws iam create-policy \
  --policy-name AWSLoadBalancerControllerIAMPolicy \
  --policy-document file://lbc-policy.json
```

**3b. Create an IRSA-enabled ServiceAccount for the controller:**
```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

eksctl create iamserviceaccount \
  --cluster=eks-practice \
  --namespace=kube-system \
  --name=aws-load-balancer-controller \
  --role-name AmazonEKSLoadBalancerControllerRole \
  --attach-policy-arn="arn:aws:iam::$ACCOUNT_ID:policy/AWSLoadBalancerControllerIAMPolicy" \
  --approve
```

**3c. Install via Helm:**
```bash
helm repo add eks https://aws.github.io/eks-charts && helm repo update

VPC_ID=$(aws eks describe-cluster --name eks-practice \
  --query "cluster.resourcesVpcConfig.vpcId" --output text)

helm upgrade --install aws-load-balancer-controller \
  eks/aws-load-balancer-controller \
  -n kube-system \
  --set clusterName=eks-practice \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set region=ap-south-1 \
  --set vpcId=$VPC_ID
```

Verify:
```bash
kubectl -n kube-system get pods -l app.kubernetes.io/name=aws-load-balancer-controller
```

---

### Step 4 — Install Secrets Store CSI Driver + AWS Provider

**What it does:** Mounts secrets from AWS Secrets Manager as files in the pod AND syncs them to a native Kubernetes Secret (so you can use `envFrom`).

```bash
# CSI Driver
helm repo add secrets-store-csi-driver \
  https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts

helm upgrade --install csi-secrets-store \
  secrets-store-csi-driver/secrets-store-csi-driver \
  -n kube-system \
  --set syncSecret.enabled=true \
  --set enableSecretRotation=true

# AWS Provider
kubectl apply -f \
  https://raw.githubusercontent.com/aws/secrets-store-csi-driver-provider-aws/main/deployment/aws-provider-installer.yaml
```

---

### Step 5 — Create RDS MySQL

```bash
# Create in the same VPC as your EKS cluster
aws rds create-db-instance \
  --db-instance-identifier eks-practice-db \
  --db-instance-class db.t3.micro \
  --engine mysql \
  --master-username admin \
  --master-user-password 'YourStrongPassword123!' \
  --allocated-storage 20 \
  --db-name tododb \
  --vpc-security-group-ids <your-sg-id> \
  --publicly-accessible false \
  --region ap-south-1
```

Wait for it to be available, then get the endpoint:
```bash
aws rds describe-db-instances \
  --db-instance-identifier eks-practice-db \
  --query "DBInstances[0].Endpoint.Address" --output text
```

---

### Step 6 — Store Credentials in AWS Secrets Manager

```bash
RDS_HOST="your-rds-endpoint.ap-south-1.rds.amazonaws.com"

aws secretsmanager create-secret \
  --name "eks-app/db-credentials" \
  --region ap-south-1 \
  --secret-string "{
    \"username\": \"admin\",
    \"password\": \"YourStrongPassword123!\",
    \"host\": \"$RDS_HOST\"
  }"
```

---

### Step 7 — Create IRSA Role for the App (Secrets Manager Access)

```bash
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
OIDC_ID=$(aws eks describe-cluster --name eks-practice \
  --query "cluster.identity.oidc.issuer" --output text | sed 's|https://||')

# Trust policy — only the eks-app-sa ServiceAccount in eks-app namespace can assume this role
cat > trust-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": {
      "Federated": "arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${OIDC_ID}"
    },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "${OIDC_ID}:sub": "system:serviceaccount:eks-app:eks-app-sa",
        "${OIDC_ID}:aud": "sts.amazonaws.com"
      }
    }
  }]
}
EOF

aws iam create-role \
  --role-name eks-app-secrets-role \
  --assume-role-policy-document file://trust-policy.json

aws iam put-role-policy \
  --role-name eks-app-secrets-role \
  --policy-name SecretsManagerReadPolicy \
  --policy-document "{
    \"Version\":\"2012-10-17\",
    \"Statement\":[{
      \"Effect\":\"Allow\",
      \"Action\":[\"secretsmanager:GetSecretValue\",\"secretsmanager:DescribeSecret\"],
      \"Resource\":\"arn:aws:secretsmanager:ap-south-1:${ACCOUNT_ID}:secret:eks-app/db-credentials*\"
    }]
  }"

echo "Role ARN: arn:aws:iam::${ACCOUNT_ID}:role/eks-app-secrets-role"
```

---

### Step 8 — Build & Push Docker Images to ECR

```bash
chmod +x scripts/build-push.sh
./scripts/build-push.sh latest
```

Update `helm/eks-app/values.yaml`:
```yaml
frontend:
  image:
    repository: <ACCOUNT_ID>.dkr.ecr.ap-south-1.amazonaws.com/eks-todo-frontend

backend:
  image:
    repository: <ACCOUNT_ID>.dkr.ecr.ap-south-1.amazonaws.com/eks-todo-backend

secrets:
  serviceAccountRoleArn: arn:aws:iam::<ACCOUNT_ID>:role/eks-app-secrets-role
```

---

### Step 9 — Install Metrics Server (Required for HPA)

```bash
kubectl apply -f \
  https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml

# Verify
kubectl top nodes
```

---

### Step 10 — Install Prometheus + Grafana

```bash
helm repo add prometheus-community \
  https://prometheus-community.github.io/helm-charts
helm repo update

kubectl create namespace monitoring

helm upgrade --install prometheus \
  prometheus-community/kube-prometheus-stack \
  -n monitoring \
  --set grafana.adminPassword=admin123 \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false

# Access Grafana
kubectl port-forward -n monitoring svc/prometheus-grafana 3000:80
# Open http://localhost:3000  admin / admin123
```

**How Prometheus scrapes the backend:**

The `ServiceMonitor` in `helm/eks-app/templates/servicemonitor.yaml` tells the Prometheus Operator to scrape `http://backend:5000/metrics` every 15 seconds. The Flask app exposes request count and latency metrics via `prometheus_client`.

---

### Step 11 — Install CloudWatch Container Insights

```bash
# Attach policy to node IAM role
NODE_ROLE=$(aws eks describe-nodegroup \
  --cluster-name eks-practice --nodegroup-name workers \
  --query "nodegroup.nodeRole" --output text | cut -d'/' -f2)

aws iam attach-role-policy \
  --role-name "$NODE_ROLE" \
  --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy

# Deploy CloudWatch agent + Fluent Bit
kubectl apply -f scripts/cloudwatch-config.yaml

ClusterName=eks-practice
RegionName=ap-south-1

kubectl create configmap cluster-info \
  --from-literal=cluster.name=$ClusterName \
  --from-literal=logs.region=$RegionName \
  -n amazon-cloudwatch

kubectl apply -f https://raw.githubusercontent.com/aws-samples/amazon-cloudwatch-container-insights/latest/k8s-deployment-manifest-templates/deployment-mode/daemonset/container-insights-monitoring/fluent-bit/fluent-bit.yaml
```

View logs in **CloudWatch → Log groups → `/aws/containerinsights/eks-practice/`**

---

### Step 12 — Install ArgoCD

```bash
kubectl create namespace argocd
kubectl apply -n argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

# Wait for pods
kubectl -n argocd get pods --watch

# Get admin password
kubectl -n argocd get secret argocd-initial-admin-secret \
  -o jsonpath="{.data.password}" | base64 -d; echo

# Access UI
kubectl port-forward svc/argocd-server -n argocd 8080:443
# Open https://localhost:8080  admin / <password above>
```

---

### Step 13 — Deploy the App via ArgoCD

**13a. Push your code to GitHub:**
```bash
git init
git add .
git commit -m "initial eks practice project"
git remote add origin https://github.com/<YOU>/<REPO>.git
git push -u origin main
```

**13b. Register the repo in ArgoCD:**
```bash
argocd login localhost:8080 --username admin --password <password> --insecure

argocd repo add https://github.com/<YOU>/<REPO>.git \
  --username <github-user> \
  --password <github-token>
```

**13c. Edit `argocd/application.yaml`** — replace `<YOUR_ORG>/<YOUR_REPO>` with your repo.

**13d. Create the ArgoCD Application:**
```bash
kubectl apply -f argocd/application.yaml
```

**13e. Watch the sync:**
```bash
argocd app get eks-todo-app
argocd app sync eks-todo-app   # manual sync if auto not triggered yet
```

---

### Step 14 — Verify Everything

```bash
# All pods running
kubectl -n eks-app get pods

# Services
kubectl -n eks-app get svc

# HPA status
kubectl -n eks-app get hpa

# Ingress — shows ALB DNS name
kubectl -n eks-app get ingress

# Open the app
ALB=$(kubectl -n eks-app get ingress eks-app-ingress \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
echo "http://$ALB"
curl http://$ALB/health
```

---

## EKS Objects Reference

### Kubernetes Objects Used

| Object | Purpose |
|--------|---------|
| `Namespace` | Isolate app resources |
| `ServiceAccount` | Pod identity (IRSA annotation) |
| `Deployment` | Manage pod replicas |
| `Service` | Internal load balancing |
| `Ingress` | External ALB routing |
| `HorizontalPodAutoscaler` | Auto-scale on CPU/memory |
| `SecretProviderClass` | CSI driver secret sync config |
| `ServiceMonitor` | Prometheus scrape config |
| `ConfigMap` | Non-secret configuration |

### How IRSA Works (Deep Dive)

```
Pod starts
  │
  ├─ Projected ServiceAccount token mounted at
  │   /var/run/secrets/eks.amazonaws.com/serviceaccount/token
  │
  ├─ AWS SDK detects token → calls STS AssumeRoleWithWebIdentity
  │   (the OIDC provider validates the token signature)
  │
  └─ STS returns temporary credentials → SDK uses them
       No long-lived keys. No secrets in env vars.
```

### How CSI Secrets Work (Deep Dive)

```
Pod scheduled
  │
  ├─ kubelet calls CSI driver to mount the volume
  │
  ├─ CSI driver calls AWS Secrets Manager using the pod's IRSA token
  │
  ├─ Secret JSON parsed → individual files written to /mnt/secrets/
  │
  └─ (syncSecret=true) CSI driver creates/updates K8s Secret "eks-app-db-secret"
       Pods read DB_USER, DB_PASSWORD, DB_HOST via envFrom
```

### How HPA Works

```
Metrics Server collects CPU/memory from kubelets every 15s
  │
HPA controller reads metrics every 30s
  │
  ├─ desiredReplicas = ceil(currentReplicas × currentMetric/targetMetric)
  │
  └─ Updates Deployment replicas (within min/max bounds)
```

Test HPA by generating load:
```bash
kubectl -n eks-app run load-gen --image=busybox --restart=Never -- \
  /bin/sh -c "while true; do wget -q -O- http://backend:5000/todos; done"

# Watch HPA react
kubectl -n eks-app get hpa --watch
```

---

## Prometheus Metrics

The Flask backend exposes these at `GET /metrics`:

| Metric | Type | Description |
|--------|------|-------------|
| `http_requests_total` | Counter | Total requests by method/endpoint/status |
| `http_request_duration_seconds` | Histogram | Latency by endpoint |

**Useful PromQL queries in Grafana:**

```promql
# Request rate (last 5m)
rate(http_requests_total{namespace="eks-app"}[5m])

# 95th percentile latency
histogram_quantile(0.95, rate(http_request_duration_seconds_bucket[5m]))

# Error rate
rate(http_requests_total{status=~"5.."}[5m])
```

---

## Updating the App (GitOps Flow)

```bash
# 1. Make code change
# 2. Build & push new image
./scripts/build-push.sh v1.1

# 3. Update tag in values.yaml
# 4. Commit & push to GitHub
git add helm/eks-app/values.yaml
git commit -m "bump image to v1.1"
git push

# ArgoCD detects the change (default poll: 3 min) and syncs automatically
# Or force immediately:
argocd app sync eks-todo-app
```

---

## Cleanup

```bash
# Delete ArgoCD app (cascades to all K8s resources)
kubectl delete -f argocd/application.yaml

# Uninstall Helm releases
helm uninstall prometheus -n monitoring
helm uninstall aws-load-balancer-controller -n kube-system
helm uninstall csi-secrets-store -n kube-system

# Delete ArgoCD
kubectl delete namespace argocd

# Delete RDS
aws rds delete-db-instance \
  --db-instance-identifier eks-practice-db \
  --skip-final-snapshot

# Delete secret
aws secretsmanager delete-secret --secret-id eks-app/db-credentials

# Delete cluster (also removes all node groups and VPC resources)
eksctl delete cluster --name eks-practice --region ap-south-1
```

---

## Troubleshooting

**Pod in CrashLoopBackOff:**
```bash
kubectl -n eks-app logs <pod-name> --previous
kubectl -n eks-app describe pod <pod-name>
```

**CSI secret not mounting:**
```bash
# Check provider pod logs
kubectl -n kube-system logs -l app=csi-secrets-store-provider-aws
# Check IRSA token
kubectl -n eks-app exec <backend-pod> -- cat /var/run/secrets/eks.amazonaws.com/serviceaccount/token | cut -d. -f2 | base64 -d
```

**ALB not created:**
```bash
kubectl -n kube-system logs -l app.kubernetes.io/name=aws-load-balancer-controller
kubectl -n eks-app describe ingress eks-app-ingress
```

**HPA showing `<unknown>` for metrics:**
```bash
# Metrics server not running
kubectl get apiservice v1beta1.metrics.k8s.io
kubectl -n kube-system get pods -l k8s-app=metrics-server
```

**Prometheus not scraping:**
```bash
# Port-forward Prometheus UI
kubectl -n monitoring port-forward svc/prometheus-operated 9090:9090
# Check Status → Targets in browser
```
