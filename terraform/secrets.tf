# SECRETS: Terraform creates empty secrets; YOU put the values in with scripts/set-secrets.ps1.
# That way the values are never in this repo and never in Terraform state.
#
#   shop/razorpay    {"key_id": "rzp_test_...", "key_secret": "..."}   → K8s Secret razorpay (ns shop)
#   shop/cloudflare  {"api_token": "..."}                              → K8s Secret cloudflare-api-token (ns external-dns)
#   rds!db-...       made and rotated by RDS itself (data.tf)          → K8s Secret db-credentials (ns shop)
#
# External Secrets copies them into Kubernetes (helm/shop/templates/externalsecrets.yaml).

# Two secret "boxes" in AWS Secrets Manager: shop/razorpay and shop/cloudflare (no value inside yet).
resource "aws_secretsmanager_secret" "app" {
  # Make one per name in the set.
  for_each = toset(["razorpay", "cloudflare"])
  # Secret name, e.g. shop/razorpay.
  name = "shop/${each.key}"
  # Shown in the console.
  description = "Value set by scripts/set-secrets.ps1, read by External Secrets"

  # Lab: delete immediately on destroy, so the same name works on the next apply.
  # (Default is a 7-30 day recovery window during which the name stays taken.)
  recovery_window_in_days = 0
}
