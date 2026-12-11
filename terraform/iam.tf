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

data "aws_iam_policy_document" "pod_identity_trust" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]
    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

locals {
  pod_roles = {
    order = {
      namespace       = "shop"
      service_account = "order"
      statements = [
        {
          actions   = ["s3:PutObject", "s3:GetObject"]
          resources = ["${aws_s3_bucket.orders.arn}/orders/*"]
        },
        {
          actions   = ["sqs:SendMessage", "sqs:GetQueueUrl"]
          resources = [aws_sqs_queue.order_events.arn]
        },
      ]
    }
    order-worker = {
      namespace       = "shop"
      service_account = "order-worker"
      statements = [
        {
          actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:ChangeMessageVisibility", "sqs:GetQueueAttributes", "sqs:GetQueueUrl"]
          resources = [aws_sqs_queue.order_events.arn]
        },
        {
          actions   = ["sns:Publish"]
          resources = [aws_sns_topic.order_notifications.arn]
        },
      ]
    }
    external-secrets = {
      namespace       = "external-secrets"
      service_account = "external-secrets"
      statements = [
        {
          actions = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
          resources = [
            "arn:aws:secretsmanager:${var.region}:${data.aws_caller_identity.current.account_id}:secret:shop/*",
            aws_db_instance.main.master_user_secret[0].secret_arn,
          ]
        },
      ]
    }
  }
}

data "aws_iam_policy_document" "pod" {
  for_each = local.pod_roles

  dynamic "statement" {
    for_each = each.value.statements
    content {
      actions   = statement.value.actions
      resources = statement.value.resources
    }
  }
}

resource "aws_iam_role" "pod" {
  for_each           = local.pod_roles
  name               = "${var.project}-${each.key}"
  assume_role_policy = data.aws_iam_policy_document.pod_identity_trust.json
}

resource "aws_iam_role_policy" "pod" {
  for_each = local.pod_roles
  name     = "access"
  role     = aws_iam_role.pod[each.key].id
  policy   = data.aws_iam_policy_document.pod[each.key].json
}

resource "aws_eks_pod_identity_association" "pod" {
  for_each        = local.pod_roles
  cluster_name    = module.eks.cluster_name
  namespace       = each.value.namespace
  service_account = each.value.service_account
  role_arn        = aws_iam_role.pod[each.key].arn
}

# AWS Load Balancer Controller: its policy is long and maintained upstream, so use the module that ships it.
module "lb_controller_pod_identity" {
  source  = "terraform-aws-modules/eks-pod-identity/aws"
  version = "~> 1.12"

  name                            = "${var.project}-lb-controller"
  attach_aws_lb_controller_policy = true

  associations = {
    this = {
      cluster_name    = module.eks.cluster_name
      namespace       = "kube-system"
      service_account = "aws-load-balancer-controller"
    }
  }
}
