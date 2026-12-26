# Values the app layer needs (read via terraform_remote_state)
output "cluster_name" {
  value = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  value = aws_eks_cluster.this.endpoint
}

output "cluster_ca_certificate" {
  value = aws_eks_cluster.this.certificate_authority[0].data
}

output "secrets_role_arn" {
  value = aws_iam_role.app_secrets.arn
}

output "certificate_arn" {
  value = module.acm.certificate_arn
}

output "rds_address" {
  value = split(":", module.rds.rds_endpoint)[0]
}
