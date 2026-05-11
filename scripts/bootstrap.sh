#!/bin/bash
# ============================================================
# EKS Cluster Bootstrap Script
# Run this ONCE after creating the cluster with eksctl/console
# Edit variables at the top before running.
# ============================================================
set -euo pipefail

# ── Variables ─────────────────────────────────────────────────────────────
CLUSTER_NAME="eks-practice"
REGION="ap-south-1"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
NAMESPACE="eks-app"
SECRET_NAME="eks-app/db-credentials"

echo "==> Account: $ACCOUNT_ID | Region: $REGION | Cluster: $CLUSTER_NAME"

# ── 1. Create EKS Cluster (if not already done) ───────────────────────────
echo "==> [1/10] Creating EKS cluster..."
eksctl create cluster \
  --name "$CLUSTER_NAME" \
  --region "$REGION" \
  --version 1.29 \
  --nodegroup-name standard-workers \
  --node-type t3.medium \
  --nodes 2 \
  --nodes-min 2 \
  --nodes-max 5 \
  --managed \
  --with-oidc \
  --alb-ingress-access \
  --full-ecr-access

# ── 2. Enable OIDC Provider ───────────────────────────────────────────────
echo "==> [2/10] Associating OIDC provider..."
eksctl utils associate-iam-oidc-provider \
  --cluster "$CLUSTER_NAME" \
  --region "$REGION" \
  --approve

OIDC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" \
  --query "cluster.identity.oidc.issuer" --output text | sed 's|https://||')
echo "    OIDC ID: $OIDC_ID"

# ── 3. Install AWS Load Balancer Controller ───────────────────────────────
echo "==> [3/10] Installing AWS Load Balancer Controller..."
# IAM policy
curl -o /tmp/lbc-policy.json \
  https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/main/docs/install/iam_policy.json

aws iam create-policy \
  --policy-name AWSLoadBalancerControllerIAMPolicy \
  --policy-document file:///tmp/lbc-policy.json 2>/dev/null || echo "    Policy already exists"

eksctl create iamserviceaccount \
  --cluster="$CLUSTER_NAME" \
  --namespace=kube-system \
  --name=aws-load-balancer-controller \
  --role-name AmazonEKSLoadBalancerControllerRole \
  --attach-policy-arn="arn:aws:iam::$ACCOUNT_ID:policy/AWSLoadBalancerControllerIAMPolicy" \
  --approve --override-existing-serviceaccounts

helm repo add eks https://aws.github.io/eks-charts && helm repo update
VPC_ID=$(aws eks describe-cluster --name "$CLUSTER_NAME" --region "$REGION" \
  --query "cluster.resourcesVpcConfig.vpcId" --output text)
helm upgrade --install aws-load-balancer-controller eks/aws-load-balancer-controller \
  -n kube-system \
  --set clusterName="$CLUSTER_NAME" \
  --set serviceAccount.create=false \
  --set serviceAccount.name=aws-load-balancer-controller \
  --set region="$REGION" \
  --set vpcId="$VPC_ID"

# ── 4. Install Secrets Store CSI Driver ───────────────────────────────────
echo "==> [4/10] Installing Secrets Store CSI driver + AWS provider..."
helm repo add secrets-store-csi-driver \
  https://kubernetes-sigs.github.io/secrets-store-csi-driver/charts
helm upgrade --install csi-secrets-store \
  secrets-store-csi-driver/secrets-store-csi-driver \
  -n kube-system \
  --set syncSecret.enabled=true \
  --set enableSecretRotation=true

kubectl apply -f https://raw.githubusercontent.com/aws/secrets-store-csi-driver-provider-aws/main/deployment/aws-provider-installer.yaml

# ── 5. Create IAM role for IRSA (Secrets Manager access) ─────────────────
echo "==> [5/10] Creating IRSA role for Secrets Manager..."
cat > /tmp/trust-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Federated": "arn:aws:iam::${ACCOUNT_ID}:oidc-provider/${OIDC_ID}" },
    "Action": "sts:AssumeRoleWithWebIdentity",
    "Condition": {
      "StringEquals": {
        "${OIDC_ID}:sub": "system:serviceaccount:${NAMESPACE}:eks-app-sa",
        "${OIDC_ID}:aud": "sts.amazonaws.com"
      }
    }
  }]
}
EOF

aws iam create-role \
  --role-name eks-app-secrets-role \
  --assume-role-policy-document file:///tmp/trust-policy.json 2>/dev/null || \
  echo "    Role already exists"

aws iam put-role-policy \
  --role-name eks-app-secrets-role \
  --policy-name SecretsManagerReadPolicy \
  --policy-document "{
    \"Version\":\"2012-10-17\",
    \"Statement\":[{
      \"Effect\":\"Allow\",
      \"Action\":[\"secretsmanager:GetSecretValue\",\"secretsmanager:DescribeSecret\"],
      \"Resource\":\"arn:aws:secretsmanager:${REGION}:${ACCOUNT_ID}:secret:${SECRET_NAME}*\"
    }]
  }"

ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/eks-app-secrets-role"
echo "    IRSA Role ARN: $ROLE_ARN"

# ── 6. Create RDS MySQL & store secret ───────────────────────────────────
echo "==> [6/10] (Manual) Create RDS MySQL instance then run:"
echo "    aws secretsmanager create-secret \\"
echo "      --name $SECRET_NAME \\"
echo "      --region $REGION \\"
echo "      --secret-string '{\"username\":\"admin\",\"password\":\"YOURPASS\",\"host\":\"YOUR_RDS_ENDPOINT\"}'"

# ── 7. Install Metrics Server (required for HPA) ──────────────────────────
echo "==> [7/10] Installing Metrics Server..."
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml

# ── 8. Install kube-prometheus-stack ─────────────────────────────────────
echo "==> [8/10] Installing Prometheus + Grafana..."
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts
helm repo update
kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
helm upgrade --install prometheus prometheus-community/kube-prometheus-stack \
  -n monitoring \
  --set grafana.enabled=true \
  --set grafana.adminPassword=admin123 \
  --set prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false \
  --set prometheus.prometheusSpec.podMonitorSelectorNilUsesHelmValues=false

# ── 9. Install CloudWatch Container Insights ──────────────────────────────
echo "==> [9/10] Installing CloudWatch Container Insights..."
FluentBitHttpPort='2020'
FluentBitReadFromHead='Off'
[[ "$FluentBitReadFromHead" = 'On' ]] && FluentBitReadFromHead_State='true' || FluentBitReadFromHead_State='false'
[[ "${FluentBitHttpPort}" = '' ]] && FluentBitHttpServer='Off' || FluentBitHttpServer='On'

kubectl apply -f https://raw.githubusercontent.com/aws-samples/amazon-cloudwatch-container-insights/latest/k8s-deployment-manifest-templates/deployment-mode/daemonset/container-insights-monitoring/cloudwatch-namespace.yaml

ClusterName="$CLUSTER_NAME"
RegionName="$REGION"
kubectl create configmap cluster-info \
  --from-literal=cluster.name="$ClusterName" \
  --from-literal=logs.region="$RegionName" \
  -n amazon-cloudwatch --dry-run=client -o yaml | kubectl apply -f -

kubectl apply -f https://raw.githubusercontent.com/aws-samples/amazon-cloudwatch-container-insights/latest/k8s-deployment-manifest-templates/deployment-mode/daemonset/container-insights-monitoring/fluent-bit/fluent-bit.yaml

# ── 10. Install ArgoCD ────────────────────────────────────────────────────
echo "==> [10/10] Installing ArgoCD..."
kubectl create namespace argocd --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -n argocd \
  -f https://raw.githubusercontent.com/argoproj/argo-cd/stable/manifests/install.yaml

echo ""
echo "✅ Bootstrap complete!"
echo ""
echo "Next steps:"
echo "  1. Update helm/eks-app/values.yaml with your ECR repo and RDS details"
echo "  2. Update secrets.serviceAccountRoleArn: $ROLE_ARN"
echo "  3. Push code to GitHub"
echo "  4. kubectl apply -f argocd/application.yaml"
echo "  5. Get ArgoCD password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
echo "  6. Port-forward ArgoCD: kubectl port-forward svc/argocd-server -n argocd 8080:443"
