#!/bin/bash
# =============================================================================
# destroy.sh: removes EVERYTHING this project created, in the safe order.
#
#   1. App layer   (pods, secrets add-on, load balancer, DNS record)
#   2. Wait until the load balancer is really gone (it blocks VPC deletion)
#   3. Infra layer (EKS cluster, nodes, RDS, NAT, VPC, ...)
#   4. Leftover check (every line should print [])
#
# You confirm ONCE at the start. After that it runs without questions and
# fixes the usual hang (pods stuck because the secrets driver left first).
# =============================================================================
set -uo pipefail                     # stop on unset variables / pipe errors
cd "$(dirname "$0")"

# ---- Settings (same values used in the Terraform code) ----------------------
export AWS_PROFILE=iykeori AWS_REGION=us-east-1 AWS_PAGER=""
CLUSTER="dev-nest-eks-cluster"
NAMESPACE="nest-eks-namespace"

# ---- 0. One confirmation, then no more prompts -------------------------------
read -r -p "This DELETES the whole Project 4 environment. Type 'destroy' to continue: " ANSWER
[ "$ANSWER" = "destroy" ] || { echo "Cancelled."; exit 1; }

# Remember the load balancer address now, so we can watch for it to disappear
LB_HOST=$(terraform -chdir=app output -raw load_balancer_hostname 2>/dev/null || true)

# Connect kubectl to the cluster (skipped quietly if the cluster is already gone)
aws eks update-kubeconfig --name "$CLUSTER" >/dev/null 2>&1 || true

# ---- 1. App layer ------------------------------------------------------------
echo "== 1/4 Destroying the app layer =="
if ! terraform -chdir=app destroy -auto-approve; then
  echo "-- App destroy got stuck. Force-removing pods and retrying..."
  # Pods can hang if the secrets driver was removed before they unmounted
  kubectl delete pods --all -n "$NAMESPACE" --grace-period=0 --force 2>/dev/null || true
  kubectl wait --for=delete "namespace/$NAMESPACE" --timeout=120s 2>/dev/null || true

  if ! terraform -chdir=app destroy -auto-approve; then
    echo "-- Still stuck. Forgetting the Kubernetes objects (deleting the cluster removes them anyway)."
    # Only Kubernetes/Helm items are dropped from state. AWS items (the DNS record) are kept
    terraform -chdir=app state list | grep -E '^(kubernetes_|kubectl_|helm_)' |
      while read -r ITEM; do terraform -chdir=app state rm "$ITEM"; done
    terraform -chdir=app destroy -auto-approve || { echo "App destroy failed. Stopping."; exit 1; }
  fi
fi

# ---- 2. Wait for the load balancer to be deleted -----------------------------
# Kubernetes deletes the NLB in the background. If the infra layer runs while
# it still exists, the VPC cannot be deleted.
echo "== 2/4 Waiting for the load balancer to disappear =="
if [ -n "$LB_HOST" ]; then
  for i in $(seq 1 30); do                            # up to 5 minutes
    FOUND=$(aws elbv2 describe-load-balancers \
      --query "LoadBalancers[?DNSName=='$LB_HOST'].LoadBalancerName" --output text)
    [ -z "$FOUND" ] && { echo "Load balancer gone."; break; }
    echo "Still there, waiting 10s... ($i/30)"; sleep 10
  done
  [ -n "$FOUND" ] && { echo "Load balancer still exists. Delete it in the console, then re-run."; exit 1; }
else
  echo "No load balancer recorded. Skipping."
fi

# ---- 3. Infra layer ----------------------------------------------------------
echo "== 3/4 Destroying the infra layer (about 15 minutes) =="
terraform -chdir=infra destroy -auto-approve || { echo "Infra destroy failed. Re-run this script."; exit 1; }

# ---- 4. Leftover check -------------------------------------------------------
echo "== 4/4 Leftover check (each line should be []) =="
echo "EKS clusters:";   aws eks list-clusters --query "clusters"
echo "Load balancers:"; aws elbv2 describe-load-balancers --query "LoadBalancers[].LoadBalancerName"
echo "RDS instances:";  aws rds describe-db-instances --query "DBInstances[].DBInstanceIdentifier"
echo "NAT gateways:";   aws ec2 describe-nat-gateways --filter Name=state,Values=available,pending \
                          --query "NatGateways[].NatGatewayId"
echo "Done. Everything from Project 4 is deleted."
