# SECRETS: Terraform creates empty secrets; YOU put the values in with scripts/set-secrets.ps1.
# That way the values are never in this repo and never in Terraform state.
#
#   shop/razorpay    {"key_id": "rzp_test_...", "key_secret": "..."}   → K8s Secret razorpay (ns shop)
#   shop/cloudflare  {"api_token": "..."}                              → K8s Secret cloudflare-api-token (ns external-dns)
#   shop/grafana-cloud {"prom_url","prom_user","loki_url","loki_user","token"} → K8s Secret grafana-cloud (ns monitoring)
#   shop/slack       {"webhook_url": "https://hooks.slack.com/..."}       → K8s Secret slack (ns shop): payment messages
#   rds!db-...       made and rotated by RDS itself (data.tf)          → K8s Secret db-credentials (ns shop)
#
# External Secrets copies them into Kubernetes (helm/shop/templates/externalsecrets.yaml,
# monitoring/alloy-values.yaml). Its IAM role already reads shop/* (iam.tf).

# Four secret "boxes" in AWS Secrets Manager: shop/razorpay, shop/cloudflare, shop/grafana-cloud, shop/slack (no value inside yet).
resource "aws_secretsmanager_secret" "app" {
  # Make one per name in the set.
  for_each = toset(["razorpay", "cloudflare", "grafana-cloud", "slack"])
  # Secret name, e.g. shop/razorpay.
  name = "shop/${each.key}"
  # Shown in the console.
  description = "Value set by scripts/set-secrets.ps1, read by External Secrets"

  # Lab: delete immediately on destroy, so the same name works on the next apply.
  # (Default is a 7-30 day recovery window during which the name stays taken.)
  recovery_window_in_days = 0
}
