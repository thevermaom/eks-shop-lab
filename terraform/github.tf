# IMAGE BUILDS IN GITHUB ACTIONS (.github/workflows/build-images.yml), no AWS keys stored in GitHub.
#
#   push to main ─→ GitHub Actions job ─OIDC token─→ STS AssumeRoleWithWebIdentity ─→ role shop-lab-github-actions
#                                                                                         │ may ONLY push to
#                                                                                         ▼
#                                                              ECR shop-lab/cart, shop-lab/order
#
# GitHub signs a short-lived token saying "this is repo X, branch Y". AWS checks the signature with the
# account's OIDC provider for token.actions.githubusercontent.com and the conditions below, then hands
# out 1-hour credentials. Nothing long-lived exists that could leak.

# The account already has the GitHub OIDC provider (created for an earlier project): only one may
# exist per URL, so look it up instead of creating it.
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

data "aws_iam_policy_document" "github_trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    # Only workflows running on this repo's main branch. A fork, another repo or a feature branch gets nothing.
    # The subject uses GitHub's immutable format (owner and repo IDs, see variables.tf), which is
    # what this repo's tokens carry; the plain name form would be refused.
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["${var.github_oidc_subject_prefix}:ref:refs/heads/main"]
    }
  }
}

data "aws_iam_policy_document" "github_push" {
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"] # this action has no resource-level permissions
  }
  statement {
    sid = "EcrPush"
    actions = [
      "ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
    ]
    resources = [for r in aws_ecr_repository.app : r.arn]
  }
}

resource "aws_iam_role" "github_actions" {
  name                 = "${var.project}-github-actions"
  assume_role_policy   = data.aws_iam_policy_document.github_trust.json
  max_session_duration = 3600
}

resource "aws_iam_role_policy" "github_actions" {
  name   = "ecr-push"
  role   = aws_iam_role.github_actions.id
  policy = data.aws_iam_policy_document.github_push.json
}
