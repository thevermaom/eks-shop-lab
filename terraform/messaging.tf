# MESSAGING + STORAGE + IMAGES: AWS-managed services the pods reach over their regional endpoints.
#
#   order pod ─SendMessage→ SQS order-events ─(3 failed receives)→ SQS order-events-dlq
#                               │ ReceiveMessage (long poll 20 s)
#                               ▼
#                         order-worker pod ─Publish→ SNS order-notifications ─email→ you
#
#   order pod ─PutObject/GetObject→ S3 <project>-orders-<account> (private, via the S3 gateway endpoint)
#
# Words used below:
#   SQS = a queue: the order service drops a message in, the worker picks it up later.
#   DLQ = dead-letter queue: where a message goes after failing too many times, so it isn't lost.
#   SNS = a notification service: publish once, it delivers to every subscriber (here, an email).
#   S3  = file storage ("buckets" of "objects").
#   ECR = a private Docker image registry, where GitHub Actions pushes the app images.
#   ARN = Amazon Resource Name, the unique ID of any AWS resource.

# Looks up who we are logged in as; we use the account ID to make the bucket name unique.
data "aws_caller_identity" "current" {}

# ---------- SQS ----------

# The dead-letter queue: failed messages end up here.
resource "aws_sqs_queue" "order_events_dlq" {
  # Queue name: shop-lab-order-events-dlq.
  name = "${var.project}-order-events-dlq"
  # Keep messages 14 days (the maximum), time to look at what failed.
  message_retention_seconds = 1209600
  # Encrypt messages with an SQS-managed key.
  sqs_managed_sse_enabled = true
}

# The main queue the order service writes "order paid" events to.
resource "aws_sqs_queue" "order_events" {
  # Queue name: shop-lab-order-events.
  name = "${var.project}-order-events"
  # A received message is hidden for 30 s while the worker handles it; if not deleted by then, it reappears.
  visibility_timeout_seconds = 30
  # Long polling: a receive call waits up to 20 s for a message instead of returning empty at once.
  receive_wait_time_seconds = 20
  # Encrypt messages.
  sqs_managed_sse_enabled = true

  # "Redrive": after 3 failed attempts, move the message to the dead-letter queue.
  # jsonencode() turns this Terraform map into the JSON text AWS expects.
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.order_events_dlq.arn
    maxReceiveCount     = 3
  })
}

# ---------- SNS ----------

# The topic the worker publishes order confirmations to.
resource "aws_sns_topic" "order_notifications" {
  name = "${var.project}-order-notifications"
}

# Subscribe your email to the topic.
# The subscription starts "PendingConfirmation": click the link in the email AWS sends.
resource "aws_sns_topic_subscription" "email" {
  # Which topic.
  topic_arn = aws_sns_topic.order_notifications.arn
  # Deliver by email...
  protocol = "email"
  # ...to this address (from terraform.tfvars).
  endpoint = var.notification_email
}

# ---------- S3 ----------

# The bucket for order documents (receipts, uploads). Name must be unique worldwide, so the account ID is added.
resource "aws_s3_bucket" "orders" {
  bucket = "${var.project}-orders-${data.aws_caller_identity.current.account_id}"
  # Lab: terraform destroy empties the bucket (all versions) first instead of failing.
  force_destroy = true
}

# Block every kind of public access: the bucket and its files can never be made public.
resource "aws_s3_bucket_public_access_block" "orders" {
  bucket = aws_s3_bucket.orders.id
  # Reject requests that try to add public permissions to files.
  block_public_acls = true
  # Reject bucket policies that would make it public.
  block_public_policy = true
  # Ignore any public permissions that somehow exist.
  ignore_public_acls = true
  # Only AWS services and this account may access it, even if a policy says otherwise.
  restrict_public_buckets = true
}

# Encrypt every file stored in the bucket.
resource "aws_s3_bucket_server_side_encryption_configuration" "orders" {
  bucket = aws_s3_bucket.orders.id
  rule {
    apply_server_side_encryption_by_default {
      # AES-256 with keys managed by S3.
      sse_algorithm = "AES256"
    }
  }
}

# Keep old versions when a file is overwritten or deleted (protects against mistakes).
resource "aws_s3_bucket_versioning" "orders" {
  bucket = aws_s3_bucket.orders.id
  versioning_configuration {
    status = "Enabled"
  }
}

# Bucket policy: refuse any request that is not HTTPS.
resource "aws_s3_bucket_policy" "orders" {
  bucket = aws_s3_bucket.orders.id
  policy = jsonencode({
    # The IAM policy language version (always this date).
    Version = "2012-10-17"
    Statement = [{
      # A label for this rule.
      Sid = "DenyInsecureTransport"
      # This rule refuses...
      Effect = "Deny"
      # ...anyone...
      Principal = "*"
      # ...any S3 action...
      Action = "s3:*"
      # ...on the bucket and every file in it...
      Resource = [aws_s3_bucket.orders.arn, "${aws_s3_bucket.orders.arn}/*"]
      # ...when the request did NOT use HTTPS.
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  # Create the public-access block first (AWS can reject the policy otherwise).
  depends_on = [aws_s3_bucket_public_access_block.orders]
}

# ---------- ECR ----------

# Two image repositories: shop-lab/cart and shop-lab/order. for_each makes one per item in the set.
resource "aws_ecr_repository" "app" {
  for_each = toset(["cart", "order"])
  # each.key is "cart" or "order".
  name = "${var.project}/${each.key}"
  # A tag (the git commit) can't be overwritten, so it always means the same image.
  image_tag_mutability = "IMMUTABLE"
  # Lab: destroy removes the images too instead of failing.
  force_delete = true

  # Scan each pushed image for known security vulnerabilities.
  image_scanning_configuration {
    scan_on_push = true
  }
}

# Housekeeping: delete old images automatically.
resource "aws_ecr_lifecycle_policy" "app" {
  # One policy per repository above.
  for_each   = aws_ecr_repository.app
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      # Order in which rules run (only one here).
      rulePriority = 1
      description  = "Keep the last 10 images"
      # Pick images (any tag) once there are more than 10...
      selection = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 10 }
      # ...and delete the oldest ones.
      action = { type = "expire" }
    }]
  })
}

# ---------- TLS certificate (already exists: omverma.trade + *.omverma.trade) ----------

# Look up (not create) the existing HTTPS certificate in ACM. The load balancer uses it for https://.
data "aws_acm_certificate" "wildcard" {
  # The certificate's main domain name.
  domain = var.domain
  # Only a certificate that is already issued and valid.
  statuses = ["ISSUED"]
  # If there are several, take the newest.
  most_recent = true
}
