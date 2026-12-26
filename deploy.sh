#!/bin/bash
# =============================================================================
# deploy.sh: builds the whole Project 4 environment, in the safe order.
#
#   0. Check prerequisites  (secret, image, DNS zone exist)
#   1. Infra layer          (VPC, RDS, EKS cluster, nodes)   plan -> apply
#   2. Gate                 (cluster ACTIVE + nodes Ready, or STOP)
#   3. App layer            (secrets add-on, pods, NLB, DNS) plan -> apply
#   4. Verify               (pods ready, website returns 200)
#
# The app layer NEVER runs unless the infra layer succeeded and the cluster
# is healthy. Any failure stops the script (set -e).
# You confirm ONCE at the start. After that it runs without questions.
# =============================================================================
set -euo pipefail                    # stop on ANY error, unset variable, pipe error
cd "$(dirname "$0")"

# ---- Settings (same values used in the Terraform code) ----------------------
export AWS_PROFILE=iykeori AWS_REGION=us-east-1 AWS_PAGER=""
CLUSTER="dev-nest-eks-cluster"
NAMESPACE="nest-eks-namespace"
SITE="https://www.iykeori.com"

# ---- 0. Prerequisites: stop early if something manual is missing -------------
echo "== 0/4 Checking prerequisites =="
aws sts get-caller-identity --query Account --output text >/dev/null \
  || { echo "AWS profile '$AWS_PROFILE' not working. Run: aws sso login / aws configure"; exit 1; }
aws secretsmanager describe-secret --secret-id dev-secrets >/dev/null \
  || { echo "Secret 'dev-secrets' is missing."; exit 1; }
aws ecr describe-images --repository-name nest --image-ids imageTag=latest >/dev/null \
  || { echo "Image nest:latest is missing in ECR."; exit 1; }
ZONE=$(aws route53 list-hosted-zones-by-name --dns-name iykeori.com --query "HostedZones[0].Name" --output text)
[ "$ZONE" = "iykeori.com." ] || { echo "Hosted zone iykeori.com is missing."; exit 1; }
echo "All prerequisites found."

read -r -p "This creates EKS, RDS and NAT (they cost money while running). Type 'deploy' to continue: " ANSWER
[ "$ANSWER" = "deploy" ] || { echo "Cancelled."; exit 1; }

# ---- 1. Infra layer: plan, save the plan, apply exactly that plan ------------
# Saving the plan (-out) guarantees Terraform applies what it just showed you.
echo "== 1/4 Infra layer: VPC, RDS, EKS (about 20 minutes) =="
terraform -chdir=infra init -upgrade -input=false
terraform -chdir=infra plan -input=false -out=infra.tfplan
terraform -chdir=infra apply -input=false infra.tfplan
rm -f infra/infra.tfplan

# ---- 2. Gate: do NOT continue unless the cluster is healthy ------------------
echo "== 2/4 Checking the cluster is ready before deploying the app =="
STATUS=$(aws eks describe-cluster --name "$CLUSTER" --query "cluster.status" --output text)
[ "$STATUS" = "ACTIVE" ] || { echo "Cluster status is $STATUS, not ACTIVE. Stopping."; exit 1; }

aws eks update-kubeconfig --name "$CLUSTER" >/dev/null
# Wait up to 10 minutes for every node to report Ready
kubectl wait --for=condition=Ready nodes --all --timeout=600s \
  || { echo "Nodes are not Ready. Stopping before the app layer."; exit 1; }
kubectl get nodes

# ---- 3. App layer: only reached if steps 1 and 2 passed ----------------------
echo "== 3/4 App layer: secrets add-on, pods, load balancer, DNS =="
terraform -chdir=app init -upgrade -input=false
terraform -chdir=app plan -input=false -out=app.tfplan
terraform -chdir=app apply -input=false app.tfplan
rm -f app/app.tfplan

# ---- 4. Verify: pods ready, then the website answers 200 --------------------
echo "== 4/4 Verifying =="
kubectl rollout status deployment/nest-eks-deployment -n "$NAMESPACE" --timeout=300s
kubectl get pods -n "$NAMESPACE" -o wide

# The new NLB needs a few minutes to start: wait until AWS says "active"
LB_HOST=$(terraform -chdir=app output -raw load_balancer_hostname)
for i in $(seq 1 30); do                                   # up to 5 minutes
  STATE=$(aws elbv2 describe-load-balancers \
    --query "LoadBalancers[?DNSName=='$LB_HOST'].State.Code" --output text)
  [ "$STATE" = "active" ] && { echo "Load balancer is active."; break; }
  echo "Load balancer is '$STATE', waiting 10s... ($i/30)"; sleep 10
done

# Then DNS must reach your machine: try every 15s for up to 10 minutes
for i in $(seq 1 40); do
  # "|| RC=$?" keeps set -e from stopping the script when curl fails
  RC=0; CODE=$(curl -s -o /dev/null -w "%{http_code}" "$SITE") || RC=$?
  case $RC in                                      # curl's exit code says WHY it failed
    0) [ "$CODE" = "200" ] && { echo "Website is UP: $SITE returned 200"; exit 0; }
       MSG="site answered HTTP $CODE" ;;
    6) MSG="DNS not updated on this computer yet" ;;
    7) MSG="load balancer not accepting connections yet" ;;
    *) MSG="no answer yet" ;;
  esac
  echo "$MSG, waiting 15s... ($i/40)"; sleep 15
done
echo "Website did not return 200 yet. Check: dig +short www.iykeori.com"
echo "If DNS is stale on a Mac: sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder"
exit 1
