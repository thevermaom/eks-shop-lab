# Inputs. Defaults are the real lab values, so `terraform apply` only needs the email in terraform.tfvars.
# Elsewhere in the code a variable is read as var.<name>, for example var.region.

# Name prefix used for almost everything this lab creates.
variable "project" {
  # Shown by `terraform plan` and in docs.
  description = "Name prefix for every resource (VPC, cluster, buckets...)."
  # A piece of text.
  type = string
  # Used when nothing else is given.
  default = "shop-lab"
}

# Which AWS region to build in.
variable "region" {
  description = "AWS region. Mumbai, same as the rest of the repo."
  type        = string
  default     = "ap-south-1"
}

# The DNS zone (managed in Cloudflare) the shop's web address lives under.
variable "domain" {
  description = "Cloudflare zone. The shop is served at shop.<domain>."
  type        = string
  default     = "omverma.trade"
}

# The private IP address range of the whole network (65,536 addresses: 10.20.0.0 - 10.20.255.255).
variable "vpc_cidr" {
  description = "Address range of the lab VPC. Different from demo-vpc so the two never clash."
  type        = string
  default     = "10.20.0.0/16"
}

# Availability zones = separate data centres in the region. Using two keeps things running if one fails.
variable "azs" {
  description = "Two availability zones: the ALB and RDS subnet groups need at least two."
  # A list of text values.
  type    = list(string)
  default = ["ap-south-1a", "ap-south-1b"]
}

# The GitHub repo allowed to push Docker images (used in github.tf).
variable "github_repo" {
  description = "owner/name of the GitHub repo whose main branch may push images to ECR"
  type        = string
  default     = "thevermaom/eks-shop-lab"
}

# How GitHub identifies this repo when it logs in to AWS (used in github.tf's trust rule).
variable "github_oidc_subject_prefix" {
  # <<-EOT ... EOT is a multi-line string.
  description = <<-EOT
    How GitHub names this repo in its OIDC token ("sub" claim), before ":ref:...".
    This repo uses GitHub's immutable subject format, owner@<owner id>/repo@<repo id>, so a deleted
    and re-created repo with the same name can't take over the role. Look it up with:
      gh api repos/<owner>/<repo>/actions/oidc/customization/sub --jq .sub_claim_prefix
  EOT
  type        = string
  default     = "repo:thevermaom@125112323/eks-shop-lab@1492616705"
}

# Where order-confirmation emails go. No default on purpose: you must set it in terraform.tfvars.
variable "notification_email" {
  description = "Email that receives order notifications from SNS. Personal, so it goes in terraform.tfvars (gitignored), not here."
  type        = string
}

# On/off switch for private network paths to SQS, SNS, Secrets Manager and STS.
variable "enable_interface_endpoints" {
  description = <<-EOT
    Private interface endpoints for SQS, SNS, Secrets Manager and STS.
    false (default): pods reach those services' public regional endpoints through the NAT gateway.
    true: traffic stays inside the VPC, but costs about $2.20/day extra (4 endpoints x 2 AZs).
    The S3 gateway endpoint is always on: it is free.
  EOT
  # true or false.
  type    = bool
  default = false
}
