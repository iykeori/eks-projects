terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.40"
    }
    # Used once: to read the EKS OIDC certificate fingerprint
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "aws" {
  region  = "us-east-1"
  profile = "iykeori"

  # Every resource gets these tags (handy for finding leftovers)
  default_tags {
    tags = {
      Automation  = "terraform"
      Project     = "nest"
      Environment = "dev"
    }
  }
}
