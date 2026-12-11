# IAM: one role per Kubernetes service account, linked with EKS Pod Identity. No access keys anywhere.
#
#   service account (namespace/name)          role                     may do
#   shop/cart                                  (none)                   nothing in AWS: Redis + RDS are network only
#   shop/order                                 shop-lab-order           S3 put/get on orders/*, SQS send
#   shop/order-worker                          shop-lab-order-worker    SQS receive/delete, SNS publish
#   external-secrets/external-secrets          shop-lab-external-secrets read shop/* + the RDS password secret
#   kube-system/aws-load-balancer-controller   shop-lab-lb-controller   manage ALBs, target groups, SGs
#
# How it works: the pod identity agent on each node hands the pod temporary credentials for its role.
# The trust policy below lets only the EKS Pod Identity service assume these roles.
#
# Words used below:
#   IAM role        = a set of AWS permissions that something can temporarily "wear".
#   trust policy    = who is allowed to wear (assume) the role.
#   service account = a Kubernetes identity given to a pod; linked here to one IAM role.

# Trust policy shared by all pod roles: "only EKS Pod Identity may assume this role".
data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    # Assume the role, and tag the session (Pod Identity tags it with the cluster/namespace/pod).
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      # The one AWS service allowed: EKS Pod Identity.
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

# locals = values computed inside this config. pod_roles describes each role in one place.
locals {
  pod_roles = {
    # Role for the order service.
    order = {
      # The pod's namespace and service account it is linked to.
      namespace       = "shop"
      service_account = "order"
      # What it may do:
      statements = [
        {
          # Upload and download files...
          actions = ["s3:PutObject", "s3:GetObject"]
          # ...only under orders/ in the orders bucket.
          resources = ["${aws_s3_bucket.orders.arn}/orders/*"]
        },
        {
          # Send messages to the order-events queue (and look up its URL).
          actions   = ["sqs:SendMessage", "sqs:GetQueueUrl"]
          resources = [aws_sqs_queue.order_events.arn]
        },
      ]
    }
    # Role for the worker that turns queue messages into emails.
    order-worker = {
      namespace       = "shop"
      service_account = "order-worker"
      statements = [
        {
          # Read messages, delete them when done, extend their hidden time, read queue info.
          actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes", "sqs:GetQueueUrl"]
          resources = [aws_sqs_queue.order_events.arn]
        },
        {
          # Publish to the notifications topic (which emails you).
          actions   = ["sns:Publish"]
          resources = [aws_sns_topic.order_notifications.arn]
        },
      ]
    }
    # Role for External Secrets Operator, which copies secrets from AWS into Kubernetes.
    external-secrets = {
      namespace       = "external-secrets"
      service_account = "external-secrets"
      statements = [
        {
          # Read secret values...
          actions = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
          resources = [
            # ...of any secret whose name starts with shop/ (razorpay, cloudflare)...
            "arn:aws:secretsmanager:${var.region}:${data.aws_caller_identity.current.account_id}:secret:shop/*",
            # ...and the database password secret that RDS created.
            aws_db_instance.main.master_user_secret[0].secret_arn,
          ]
        },
      ]
    }
  }
}

# Turn each role's statements into an IAM policy document (JSON). One per role.
data "aws_iam_policy_document" "pod" {
  # Repeat for order, order-worker, external-secrets.
  for_each = local.pod_roles

  # "dynamic" = write one statement block per item in the list.
  dynamic "statement" {
    for_each = each.value.statements
    content {
      actions   = statement.value.actions
      resources = statement.value.resources
    }
  }
}

# Create the IAM roles: shop-lab-order, shop-lab-order-worker, shop-lab-external-secrets.
resource "aws_iam_role" "pod" {
  for_each = local.pod_roles
  name     = "${var.project}-${each.key}"
  # Who may assume it: only EKS Pod Identity (the trust policy above).
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

# Attach each role's permissions (the policy documents above) to the role.
resource "aws_iam_role_policy" "pod" {
  for_each = local.pod_roles
  # Name of the policy inside the role.
  name = "access"
  # Which role.
  role = aws_iam_role.pod[each.key].id
  # The permissions JSON.
  policy = data.aws_iam_policy_document.pod[each.key].json
}

# Link each Kubernetes service account to its IAM role. Pods using that service account get the role.
resource "aws_eks_pod_identity_association" "pod" {
  for_each = local.pod_roles
  # In this cluster...
  cluster_name = module.eks.cluster_name
  # ...pods in this namespace...
  namespace = each.value.namespace
  # ...running as this service account...
  service_account = each.value.service_account
  # ...get this role.
  role_arn = aws_iam_role.pod[each.key].arn
}

# AWS Load Balancer Controller: its policy is long and maintained upstream, so use the module that ships it.
module "lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 1.12"

  # Role name: shop-lab-lb-controller.
  name = "${var.project}-lb-controller"
  # Attach the official permissions the controller needs to create ALBs, target groups, etc.
  attach_aws_lb_controller_policy = true

  # Link it to the controller's service account.
  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}
