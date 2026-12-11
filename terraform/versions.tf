# Terraform settings: provider versions and where the STATE file lives.
# State goes to the same S3 bucket as the rest of the repo, under its own key, so it never touches
# the other projects' state and never lands on disk in Git.
terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.95" # the EKS module v20 below needs AWS provider 5.x
    }
  }

  backend "s3" {
    bucket       = "omverma-tfstate" # created by hand earlier
    key          = "application/shop-lab.tfstate"
    region       = "ap-south-1"
    encrypt      = true
    use_lockfile = true # stops two applies running at once
  }
}

# Login comes from the AWS CLI (aws login / aws configure); no keys in this repo.
provider "aws" {
  region = var.region

  # Every resource gets these tags, so the whole lab is easy to find (and check is gone) in the console.
  default_tags {
    tags = {
      project    = var.project
      managed-by = "terraform"
    }
  }
}
