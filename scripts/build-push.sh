#!/bin/bash
set -euo pipefail

# Get AWS Account ID automatically
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

# Region
REGION=${AWS_REGION:-ap-south-1}

# ECR base URL
ECR_BASE="$ACCOUNT_ID.dkr.ecr.$REGION.amazonaws.com"

TAG="${1:-latest}"

echo "==> Logging in to ECR..."
aws ecr get-login-password --region "$REGION" | \
  docker login --username AWS --password-stdin "$ECR_BASE"

# Create repositories if not exist
for repo in eks-todo-frontend eks-todo-backend; do
  aws ecr describe-repositories --repository-names "$repo" --region "$REGION" 2>/dev/null || \
    aws ecr create-repository --repository-name "$repo" --region "$REGION"
done

echo "==> Building and pushing backend..."
docker build -t "$ECR_BASE/eks-todo-backend:$TAG" ./app/backend/
docker push "$ECR_BASE/eks-todo-backend:$TAG"

echo "==> Building and pushing frontend..."
docker build \
  --build-arg REACT_APP_API_URL="" \
  -t "$ECR_BASE/eks-todo-frontend:$TAG" ./app/frontend/
docker push "$ECR_BASE/eks-todo-frontend:$TAG"

echo "✅ Images pushed:"
echo "   $ECR_BASE/eks-todo-backend:$TAG"
echo "   $ECR_BASE/eks-todo-frontend:$TAG"