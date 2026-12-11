# IMAGE BUILDS IN GITHUB ACTIONS (.github/workflows/build-images.yml), no AWS keys stored in GitHub.
#
#   push to main ─→ GitHub Actions job ─OIDC token─→ STS AssumeRoleWithWebIdentity ─→ role shop-lab-github-actions
#                                                                                         │ may ONLY push to
#                                                                                         ▼
#                                                              ECR shop-lab/cart, shop-lab/order
#                                                              + helm upgrade in EKS (access entry, eks.tf)
#
# GitHub signs a short-lived token saying "this is repo X, branch Y". AWS checks the signature with the
# account's OIDC provider for token.actions.githubusercontent.com and the conditions below, then hands
# out 1-hour credentials. Nothing long-lived exists that could leak.
#
# Words used below:
#   OIDC = OpenID Connect, a standard way for one system (GitHub) to prove an identity to another (AWS).
#   STS  = AWS Security Token Service, which hands out temporary credentials.

# The account already has the GitHub OIDC provider (created for an earlier project): only one may
# exist per URL, so look it up instead of creating it.
data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

# Trust policy: who may assume the GitHub Actions role.
data "aws_iam_policy_document" "github_trust" {
  statement {
    # Assume a role by showing a signed token from an identity provider.
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      # The token must come from GitHub's OIDC provider (looked up above).
      type        = "Federated"
      identifiers = [data.aws_iam_openid_connect_provider.github.arn]
    }
    # The token must be meant for AWS STS (its "audience").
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

# Permissions: what the GitHub Actions role may do once assumed.
data "aws_iam_policy_document" "github_push" {
  # Log in to ECR (Docker login).
  statement {
    sid     = "EcrLogin"
    actions = ["ecr:GetAuthorizationToken"]
    # This action has no resource-level permissions, so "*" is required.
    resources = ["*"]
  }
  # Upload image layers and tags, and check which images exist.
  statement {
    sid = "EcrPush"
    actions = [
      "ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload", "ecr:PutImage", "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer",
      "ecr:DescribeImages",
    ]
    # Only on our two repositories (cart and order). The "for" builds a list of their ARNs.
    resources = [for r in aws_ecr_repository.app : r.arn]
  }
  # Deploy job: `aws eks update-kubeconfig` reads the cluster's endpoint and certificate.
  # What the role may do INSIDE the cluster is set by its access entry in eks.tf, not here.
  statement {
    sid       = "EksDescribe"
    actions   = ["eks:DescribeCluster"]
    resources = [module.eks.cluster_arn]
  }
}

# The role itself: shop-lab-github-actions.
resource "aws_iam_role" "github_actions" {
  name = "${var.project}-github-actions"
  # Who may assume it (trust policy above).
  assume_role_policy = data.aws_iam_policy_document.github_trust.json
  # Credentials last at most 1 hour.
  max_session_duration = 3600
}

# Attach the ECR push permissions to the role.
resource "aws_iam_role_policy" "github_actions" {
  name   = "ecr-push"
  role   = aws_iam_role.github_actions.id
  policy = data.aws_iam_policy_document.github_push.json
}
