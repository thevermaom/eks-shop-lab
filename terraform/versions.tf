# Terraform settings: provider versions and where the STATE file lives.
# State goes to the same S3 bucket as the rest of the repo, under its own key, so it never touches
# the other projects' state and never lands on disk in Git.
# (The "state" is Terraform's memory of what it created, so the next run knows what to change.)

# Settings for Terraform itself (not for AWS).
terraform {
  # Refuse to run on a Terraform older than 1.6.
  required_version = ">= 1.6"

  # Plugins ("providers") Terraform must download before it can talk to a cloud.
  required_providers {
    # The AWS provider: it turns the resources below into AWS API calls.
    aws = {
      # Where to download it from (the public Terraform registry, publisher hashicorp).
      source = "hashicorp/aws"
      # Any 5.x version from 5.95 up; the EKS module v20 below needs AWS provider 5.x.
      version = "~> 5.95"
    }
  }

  # Keep the state file in S3 instead of on this laptop.
  backend "s3" {
    # The bucket that holds state files (created by hand earlier).
    bucket = "omverma-tfstate"
    # The file name inside that bucket for this lab.
    key = "application/shop-lab.tfstate"
    # The bucket's region.
    region = "ap-south-1"
    # Encrypt the state at rest (it can contain resource details).
    encrypt = true
    # A small lock file in S3 stops two `terraform apply` runs at the same time.
    use_lockfile = true
  }
}

# Configure the AWS provider. Login comes from the AWS CLI (aws login / aws configure); no keys in this repo.
provider "aws" {
  # Every resource is created in this region (ap-south-1 = Mumbai), from variables.tf.
  region = var.region

  # Every resource gets these tags, so the whole lab is easy to find (and check is gone) in the console.
  default_tags {
    tags = {
      # project = shop-lab
      project = var.project
      # Tells anyone looking in the console: don't edit by hand, Terraform owns this.
      managed-by = "terraform"
    }
  }
}
