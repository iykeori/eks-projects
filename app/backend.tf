# Remote state for the APP layer (everything inside Kubernetes)
terraform {
  backend "s3" {
    bucket         = "iykeori-terraform-remote-state"
    key            = "nest/eks/app.tfstate"
    region         = "us-east-1"
    dynamodb_table = "terraform-state-lock"
    profile        = "iykeori"
  }
}

# Read the infra layer's outputs (cluster endpoint, role ARN, cert ARN...)
data "terraform_remote_state" "infra" {
  backend = "s3"
  config = {
    bucket  = "iykeori-terraform-remote-state"
    key     = "nest/eks/infra.tfstate"
    region  = "us-east-1"
    profile = "iykeori"
  }
}
