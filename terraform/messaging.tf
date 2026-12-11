# MESSAGING + STORAGE + IMAGES: AWS-managed services the pods reach over their regional endpoints.
#
#   order pod ─SendMessage→ SQS order-events ─(3 failed receives)→ SQS order-events-dlq
#                               │ ReceiveMessage (long poll 20 s)
#                               ▼
#                         order-worker pod ─Publish→ SNS order-notifications ─email→ you
#
#   order pod ─PutObject/GetObject→ S3 <project>-orders-<account> (private, via the S3 gateway endpoint)

data "aws_caller_identity" "current" {}

# ---------- SQS ----------

resource "aws_sqs_queue" "order_events_dlq" {
  name                      = "${var.project}-order-events-dlq"
  message_retention_seconds = 1209600 # 14 days, time to look at what failed
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "order_events" {
  name                       = "${var.project}-order-events"
  visibility_timeout_seconds = 30 # a received message is hidden 30 s while the worker handles it
  receive_wait_time_seconds  = 20 # long polling: fewer empty receives
  sqs_managed_sse_enabled    = true

  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.order_events_dlq.arn
    maxReceiveCount     = 3
  })
}

# ---------- SNS ----------

resource "aws_sns_topic" "order_notifications" {
  name = "${var.project}-order-notifications"
}

# The subscription starts "PendingConfirmation": click the link in the email AWS sends.
resource "aws_sns_topic_subscription" "email" {
  topic_arn = aws_sns_topic.order_notifications.arn
  protocol  = "email"
  endpoint  = var.notification_email
}

# ---------- S3 ----------

resource "aws_s3_bucket" "orders" {
  bucket        = "${var.project}-orders-${data.aws_caller_identity.current.account_id}"
  force_destroy = true # lab: terraform destroy empties the bucket (all versions) first
}

resource "aws_s3_bucket_public_access_block" "orders" {
  bucket                  = aws_s3_bucket.orders.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "orders" {
  bucket = aws_s3_bucket.orders.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "orders" {
  bucket = aws_s3_bucket.orders.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Refuse any request that is not HTTPS.
resource "aws_s3_bucket_policy" "orders" {
  bucket = aws_s3_bucket.orders.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.orders.arn, "${aws_s3_bucket.orders.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.orders]
}

# ---------- ECR ----------

resource "aws_ecr_repository" "app" {
  for_each             = toset(["cart", "order"])
  name                 = "${var.project}/${each.key}"
  image_tag_mutability = "IMMUTABLE" # a tag (git SHA) always means the same image
  force_delete         = true        # lab: destroy removes images too

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = aws_ecr_repository.app
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last 10 images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 10 }
      action       = { type = "expire" }
    }]
  })
}

# ---------- TLS certificate (already exists: omverma.trade + *.omverma.trade) ----------

data "aws_acm_certificate" "wildcard" {
  domain      = var.domain
  statuses    = ["ISSUED"]
  most_recent = true
}
