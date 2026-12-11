# Outputs: values Terraform prints after apply, and that later steps (Helm values, scripts, README)
# read with: terraform output -raw <name>

# ID of the VPC (the lab's private network). Used by the Load Balancer Controller install.
output "vpc_id" {
  value = module.vpc.vpc_id
}

# IDs of the public subnets.
output "public_subnets" {
  description = "ALB subnets"
  value       = module.vpc.public_subnets
}

# IDs of the private subnets.
output "private_subnets" {
  description = "EKS node subnets"
  value       = module.vpc.private_subnets
}

# IDs of the database subnets.
output "database_subnets" {
  description = "RDS and Redis subnets (no internet route)"
  value       = module.vpc.database_subnets
}

# Name of the RDS subnet group.
output "database_subnet_group" {
  value = module.vpc.database_subnet_group_name
}

# The EKS cluster's name (shop-lab).
output "cluster_name" {
  value = module.eks.cluster_name
}

# A ready-to-copy command that points kubectl at the new cluster.
output "kubeconfig_command" {
  description = "Run this once after apply so kubectl talks to the new cluster"
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

# The firewall group the nodes (and so the pods) use.
output "node_security_group_id" {
  description = "Pods use the node security group; RDS and Redis allow traffic only from it"
  value       = module.eks.node_security_group_id
}

# ---- values the Helm chart needs (scripts/helm-values.ps1 turns these into helm/shop/values-aws.yaml) ----

# Database hostname, e.g. shop-lab-pg.xxxx.ap-south-1.rds.amazonaws.com.
output "rds_host" {
  value = aws_db_instance.main.address
}

# Where the database password is kept.
output "rds_secret_arn" {
  description = "Secrets Manager secret RDS made for the master password (External Secrets reads it)"
  value       = aws_db_instance.main.master_user_secret[0].secret_arn
}

# Redis hostname.
output "redis_host" {
  value = aws_elasticache_replication_group.redis.primary_endpoint_address
}

# URL of the order-events queue (the order service sends here, the worker reads here).
output "sqs_queue_url" {
  value = aws_sqs_queue.order_events.url
}

# URL of the dead-letter queue.
output "sqs_dlq_url" {
  value = aws_sqs_queue.order_events_dlq.url
}

# ID of the notifications topic.
output "sns_topic_arn" {
  value = aws_sns_topic.order_notifications.arn
}

# Name of the private bucket for order documents.
output "s3_bucket" {
  value = aws_s3_bucket.orders.bucket
}

# Image registry addresses, as a map: { cart = "...", order = "..." }.
output "ecr_repositories" {
  value = { for k, r in aws_ecr_repository.app : k => r.repository_url }
}

# The HTTPS certificate the load balancer uses.
output "certificate_arn" {
  description = "Existing ACM certificate for omverma.trade + *.omverma.trade"
  value       = data.aws_acm_certificate.wildcard.arn
}

# The role GitHub Actions assumes to push images.
output "github_actions_role_arn" {
  description = "Role the GitHub Actions workflow assumes (stored as repo variable AWS_ROLE_ARN)"
  value       = aws_iam_role.github_actions.arn
}

# The shop's public web address.
output "app_url" {
  value = "https://shop.${var.domain}"
}
