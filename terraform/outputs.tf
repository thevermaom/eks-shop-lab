# Values later steps (Helm values, scripts, README) read with: terraform output -raw <name>

output "vpc_id" {
  value = module.vpc.vpc_id
}

output "public_subnets" {
  description = "ALB subnets"
  value       = module.vpc.public_subnets
}

output "private_subnets" {
  description = "EKS node subnets"
  value       = module.vpc.private_subnets
}

output "database_subnets" {
  description = "RDS and Redis subnets (no internet route)"
  value       = module.vpc.database_subnets
}

output "database_subnet_group" {
  value = module.vpc.database_subnet_group_name
}

output "cluster_name" {
  value = module.eks.cluster_name
}

output "kubeconfig_command" {
  description = "Run this once after apply so kubectl talks to the new cluster"
  value       = "aws eks update-kubeconfig --region ${var.region} --name ${module.eks.cluster_name}"
}

output "node_security_group_id" {
  description = "Pods use the node security group; RDS and Redis allow traffic only from it"
  value       = module.eks.node_security_group_id
}

# ---- values the Helm chart needs (scripts/helm-values.ps1 turns these into helm/shop/values-aws.yaml) ----

output "rds_host" {
  value = aws_db_instance.main.address
}

output "rds_secret_arn" {
  description = "Secrets Manager secret RDS made for the master password (External Secrets reads it)"
  value       = aws_db_instance.main.master_user_secret[0].secret_arn
}

output "redis_host" {
  value = aws_elasticache_replication_group.redis.primary_endpoint_address
}

output "sqs_queue_url" {
  value = aws_sqs_queue.order_events.url
}

output "sqs_dlq_url" {
  value = aws_sqs_queue.order_events_dlq.url
}

output "sns_topic_arn" {
  value = aws_sns_topic.order_notifications.arn
}

output "s3_bucket" {
  value = aws_s3_bucket.orders.bucket
}

output "ecr_repositories" {
  value = { for k, r in aws_ecr_repository.app : k => r.repository_url }
}

output "certificate_arn" {
  description = "Existing ACM certificate for omverma.trade + *.omverma.trade"
  value       = data.aws_acm_certificate.wildcard.arn
}

output "github_actions_role_arn" {
  description = "Role the GitHub Actions workflow assumes (stored as repo variable AWS_ROLE_ARN)"
  value       = aws_iam_role.github_actions.arn
}

output "app_url" {
  value = "https://shop.${var.domain}"
}
