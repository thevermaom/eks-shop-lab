# Inputs. Defaults are the real lab values, so `terraform apply` needs no .tfvars file.

variable "project" {
  description = "Name prefix for every resource (VPC, cluster, buckets...)."
  type        = string
  default     = "shop-lab"
}

variable "region" {
  description = "AWS region. Mumbai, same as the rest of the repo."
  type        = string
  default     = "ap-south-1"
}

variable "domain" {
  description = "Cloudflare zone. The shop is served at shop.<domain>."
  type        = string
  default     = "omverma.trade"
}

variable "vpc_cidr" {
  description = "Address range of the lab VPC. Different from demo-vpc so the two never clash."
  type        = string
  default     = "10.20.0.0/16"
}

variable "azs" {
  description = "Two availability zones: the ALB and RDS subnet groups need at least two."
  type        = list(string)
  default     = ["ap-south-1a", "ap-south-1b"]
}

variable "github_repo" {
  description = "owner/name of the GitHub repo whose main branch may push images to ECR"
  type        = string
  default     = "thevermaom/eks-shop-lab"
}

variable "github_oidc_subject_prefix" {
  description = <<-EOT
    How GitHub names this repo in its OIDC token ("sub" claim), before ":ref:...".
    This repo uses GitHub's immutable subject format, owner@<owner id>/repo@<repo id>, so a deleted
    and re-created repo with the same name can't take over the role. Look it up with:
      gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq .sub_claim_prefix
  EOT
  type        = string
  default     = "repo:thevermaom@125112323/eks-shop-lab@1492616705"
}

variable "notification_email" {
  description = "Email that receives order notifications from SNS. Personal, so it goes in terraform.tfvars (gitignored), not here."
  type        = string
}

variable "enable_interface_endpoints" {
  description = <<-EOT
    Private interface endpoints for SQS, SNS, Secrets Manager and STS.
    false (default): pods reach those services' public regional endpoints through the NAT gateway.
    true: traffic stays inside the VPC, but costs about $2.20/day extra (4 endpoints x 2 AZs).
    The S3 gateway endpoint is always on: it is free.
  EOT
  type        = bool
  default     = false
}
