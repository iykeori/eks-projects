# ================================================================
# EKS: cluster, worker nodes, and permissions
# ================================================================

locals {
  cluster_name    = "dev-nest-eks-cluster"
  namespace       = "nest-eks-namespace"
  service_account = "nest-eks-service-account"
}

# ---------- Cluster role: lets EKS manage AWS resources for the control plane
resource "aws_iam_role" "cluster" {
  name = "${local.cluster_name}-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "eks.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

# ---------- The EKS cluster (control plane), in the private app subnets
resource "aws_eks_cluster" "this" {
  name     = local.cluster_name
  role_arn = aws_iam_role.cluster.arn

  vpc_config {
    subnet_ids              = [module.vpc.private_app_subnet_az1_id, module.vpc.private_app_subnet_az2_id]
    endpoint_public_access  = true # so kubectl/Terraform on your laptop can reach it
    endpoint_private_access = true # so nodes talk to it inside the VPC
  }

  # Modern access control (replaces the aws-auth ConfigMap).
  # Whoever runs terraform apply becomes cluster admin automatically.
  access_config {
    authentication_mode                         = "API_AND_CONFIG_MAP"
    bootstrap_cluster_creator_admin_permissions = true
  }

  depends_on = [aws_iam_role_policy_attachment.cluster]
}

# ---------- Node role: lets worker nodes join the cluster and pull images
resource "aws_iam_role" "node" {
  name = "${local.cluster_name}-node-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
  ])
  role       = aws_iam_role.node.name
  policy_arn = each.value
}

# ---------- Worker nodes: ARM64 (Graviton) so our ARM64 image runs natively

# The launch template only sets security groups:
#  - cluster SG: nodes talk to the control plane (and the NLB health checks)
#  - app server SG: the database already allows MySQL from this group,
#    so pods can reach RDS without changing the security-groups module
resource "aws_launch_template" "nodes" {
  name_prefix = "${local.cluster_name}-nodes-"
  vpc_security_group_ids = [
    aws_eks_cluster.this.vpc_config[0].cluster_security_group_id,
    module.security-groups.app_server_security_group_id,
  ]
}

resource "aws_eks_node_group" "this" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "${local.cluster_name}-nodes"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = [module.vpc.private_app_subnet_az1_id, module.vpc.private_app_subnet_az2_id]

  ami_type       = "AL2023_ARM_64_STANDARD"
  instance_types = ["t4g.medium"]

  launch_template {
    id      = aws_launch_template.nodes.id
    version = aws_launch_template.nodes.latest_version
  }

  scaling_config {
    desired_size = 2
    min_size     = 1
    max_size     = 3
  }

  depends_on = [aws_iam_role_policy_attachment.node]
}

# ---------- IRSA: lets ONE Kubernetes service account use ONE IAM role
data "tls_certificate" "eks" {
  url = aws_eks_cluster.this.identity[0].oidc[0].issuer
}

resource "aws_iam_openid_connect_provider" "eks" {
  url             = aws_eks_cluster.this.identity[0].oidc[0].issuer
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.eks.certificates[0].sha1_fingerprint]
}

locals {
  oidc_host = replace(aws_eks_cluster.this.identity[0].oidc[0].issuer, "https://", "")
}

# The existing secret the pods are allowed to read
data "aws_secretsmanager_secret" "app" {
  name = "dev-secrets"
}

# Role that only our app's service account can assume
resource "aws_iam_role" "app_secrets" {
  name = "${local.cluster_name}-secrets-role"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.eks.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.oidc_host}:sub" = "system:serviceaccount:${local.namespace}:${local.service_account}"
          "${local.oidc_host}:aud" = "sts.amazonaws.com"
        }
      }
    }]
  })
}

# Least privilege: read this one secret, nothing else
resource "aws_iam_role_policy" "app_secrets" {
  name = "read-dev-secrets"
  role = aws_iam_role.app_secrets.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
      Resource = data.aws_secretsmanager_secret.app.arn
    }]
  })
}

# ---------- Load balancer placement
# No subnet tags needed: Kubernetes finds the public subnets by their
# route to the internet gateway and puts the NLB there.
