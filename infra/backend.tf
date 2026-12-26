# Remote state for the INFRA layer (VPC, EKS, RDS...).
# The app layer reads this state to find the cluster.
terraform {
  backend "s3" {
    bucket         = "iykeori-terraform-remote-state"
    key            = "nest/eks/infra.tfstate"
    region         = "us-east-1"
    dynamodb_table = "terraform-state-lock"
    profile        = "iykeori"
  }
}
