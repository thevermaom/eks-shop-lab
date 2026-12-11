# EKS: the control plane (run by AWS) + 2 worker nodes in the private subnets.
#
#   kubectl (your laptop) ──HTTPS──→ EKS API endpoint (public, IAM-authenticated)
#                                        │ schedules pods onto
#                                        ▼
#                 node group "default": 2 × t3.medium in private subnets 10.20.10/24, 10.20.11/24
#                 every pod gets a real VPC IP from the VPC CNI → the ALB can send traffic straight to pod IPs
#
# Pods get AWS permissions through EKS Pod Identity (eks-pod-identity-agent add-on + associations in iam.tf):
# no access keys, no OIDC provider needed.

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.37"

  cluster_name    = var.project
  cluster_version = "1.37" # current EKS default (aws eks describe-cluster-versions)

  # kubectl from your laptop reaches the API over the internet; access is still IAM-checked.
  cluster_endpoint_public_access = true

  # Access entries (not the old aws-auth ConfigMap). Whoever runs terraform apply becomes cluster admin.
  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true

  vpc_id                   = module.vpc.vpc_id
  subnet_ids               = module.vpc.private_subnets # where nodes and pod IPs live
  control_plane_subnet_ids = module.vpc.private_subnets # where EKS puts its control-plane ENIs

  # AWS-managed add-ons. vpc-cni and the pod identity agent must exist BEFORE nodes join,
  # otherwise nodes come up without pod networking.
  cluster_addons = {
    vpc-cni                = { before_compute = true }
    eks-pod-identity-agent = { before_compute = true }
    kube-proxy             = {}
    coredns                = {} # the in-cluster DNS that resolves order-service.shop.svc.cluster.local
  }

  eks_managed_node_groups = {
    default = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = ["t3.medium"] # 2 vCPU, 4 GiB, up to 17 pods per node
      min_size       = 2
      max_size       = 3
      desired_size   = 2
      # subnets default to subnet_ids above (private)
    }
  }
}
