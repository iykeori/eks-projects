#!/bin/bash
# Builds the ARM64 app image and pushes it to ECR as nest:latest.
#
# Usage: ./docker/build-push-image.sh <database address>
# On your own computer, set AWS_PROFILE first. On an EC2 build server, the
# instance role is used and no profile is needed.
set -euo pipefail
cd "$(dirname "$0")"

# ---- Settings: change these for your own app ---------------------------------
PROJECT_NAME="nest"
ENVIRONMENT="dev"
RECORD_NAME="www"
DOMAIN_NAME="iykeori.com"
GITHUB_USERNAME="iykeori"
REPOSITORY_NAME="application-codes"      # private repo that holds nest.zip
SERVICE_PROVIDER_FILE_NAME="AppServiceProvider"
APPLICATION_CODE_FILE_NAME="nest"
SECRET_NAME="dev-secrets"
IMAGE_NAME="nest"
export AWS_REGION="us-east-1"

# ---- Database address, without the :3306 port --------------------------------
[ $# -eq 1 ] && [ -n "$1" ] || { echo "Usage: $0 <database address>"; exit 1; }
RDS_ENDPOINT="${1%%:*}"

# ---- Read the secrets and the account ID from AWS ----------------------------
SECRET_JSON=$(aws secretsmanager get-secret-value --secret-id "$SECRET_NAME" --query SecretString --output text)
get() { jq -er --arg k "$1" '.[$k]' <<<"$SECRET_JSON" || { echo "'$1' is missing from $SECRET_NAME" >&2; return 1; }; }
PERSONAL_ACCESS_TOKEN_SECRET=$(get personal_access_token)
RDS_DB_PASSWORD_SECRET=$(get password)
RDS_DB_USERNAME=$(get username)
RDS_DB_NAME=$(get dbname)
export PERSONAL_ACCESS_TOKEN_SECRET RDS_DB_PASSWORD_SECRET

REGISTRY="$(aws sts get-caller-identity --query Account --output text).dkr.ecr.${AWS_REGION}.amazonaws.com"
IMAGE="${REGISTRY}/${IMAGE_NAME}:latest"

# ---- Build -------------------------------------------------------------------
# --no-cache makes sure the newest app code and security updates are used
DOCKER_BUILDKIT=1 docker build --no-cache --platform linux/arm64 \
  --secret id=personal_access_token,env=PERSONAL_ACCESS_TOKEN_SECRET \
  --secret id=rds_db_password,env=RDS_DB_PASSWORD_SECRET \
  --build-arg PROJECT_NAME="$PROJECT_NAME" \
  --build-arg ENVIRONMENT="$ENVIRONMENT" \
  --build-arg RECORD_NAME="$RECORD_NAME" \
  --build-arg DOMAIN_NAME="$DOMAIN_NAME" \
  --build-arg GITHUB_USERNAME="$GITHUB_USERNAME" \
  --build-arg REPOSITORY_NAME="$REPOSITORY_NAME" \
  --build-arg SERVICE_PROVIDER_FILE_NAME="$SERVICE_PROVIDER_FILE_NAME" \
  --build-arg APPLICATION_CODE_FILE_NAME="$APPLICATION_CODE_FILE_NAME" \
  --build-arg RDS_ENDPOINT="$RDS_ENDPOINT" \
  --build-arg RDS_DB_NAME="$RDS_DB_NAME" \
  --build-arg RDS_DB_USERNAME="$RDS_DB_USERNAME" \
  -t "$IMAGE" .

# ---- Push --------------------------------------------------------------------
aws ecr describe-repositories --repository-names "$IMAGE_NAME" >/dev/null 2>&1 || \
  aws ecr create-repository --repository-name "$IMAGE_NAME" \
    --image-scanning-configuration scanOnPush=true >/dev/null
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY"
docker push "$IMAGE"
echo "Pushed ${IMAGE_NAME}:latest"
