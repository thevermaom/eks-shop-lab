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
#
# Words used below:
#   cluster       = the whole Kubernetes system: a control plane (the "brain") + worker nodes.
#   control plane = the Kubernetes API and scheduler. AWS runs it for you; you never see its machines.
#   node          = a worker machine (an EC2 virtual machine) where pods actually run.
#   pod           = one running copy of an app (one or more containers sharing an IP).

# Ready-made module that creates the cluster, its IAM roles, security groups and node group.
module "eks" {
  # Public Terraform registry module.
  source = "terraform-aws-modules/eks/aws"
  # Any 20.x version from 20.37 up.
  version = "~> 20.37"

  # The cluster's name: "shop-lab" (used by `aws eks update-kubeconfig --name shop-lab`).
  cluster_name = var.project
  # Kubernetes version; 1.37 is the current EKS default (aws eks describe-cluster-versions).
  cluster_version = "1.37"

  # kubectl from your laptop reaches the API over the internet; access is still IAM-checked.
  cluster_endpoint_public_access = true

  # Who may use the cluster is managed with EKS "access entries" (not the old aws-auth ConfigMap).
  authentication_mode = "API"
  # Whoever runs terraform apply becomes cluster admin (that's you).
  enable_cluster_creator_admin_permissions = true

  # The GitHub Actions role (github.tf) may run `helm upgrade` for the deploy job.
  access_entries = {
    github_actions = {
      principal_arn = aws_iam_role.github_actions.arn
      policy_associations = {
        # "Edit" = the Kubernetes edit ClusterRole: create/change Deployments, Services, ConfigMaps, Secrets
        # (where Helm keeps its release records), Ingresses and, through External Secrets' aggregated
        # rules, ExternalSecrets/ClusterSecretStores. It can NOT change RBAC, nodes or namespaces, so it is
        # not cluster admin. Scope is "cluster", not "namespace": the chart has a ClusterSecretStore, which
        # lives outside any namespace.
        edit = {
          policy_arn   = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSEditPolicy"
          access_scope = { type = "cluster" }
        }
      }
    }
  }

  # Put the cluster in our VPC.
  vpc_id = module.vpc.vpc_id
  # Where nodes and pod IPs live: the private subnets.
  subnet_ids = module.vpc.private_subnets
  # Where EKS puts the control plane's network cards: also private.
  control_plane_subnet_ids = module.vpc.private_subnets

  # AWS-managed add-ons (small system programs every cluster needs).
  cluster_addons = {
    # VPC CNI: gives every pod a real IP address from the VPC. Must exist BEFORE nodes join,
    # otherwise nodes come up without pod networking.
    vpc-cni = { before_compute = true }
    # Pod Identity agent: hands each pod temporary AWS credentials for its IAM role (see iam.tf).
    eks-pod-identity-agent = { before_compute = true }
    # kube-proxy: makes Service IPs (ClusterIP) forward to the right pods on each node.
    kube-proxy = {}
    # CoreDNS: the in-cluster DNS that resolves names like order-service.shop.svc.cluster.local.
    coredns = {}
  }

  # The worker machines, managed by EKS (it patches and replaces them for you).
  eks_managed_node_groups = {
    # The node group's name.
    default = {
      # Operating system image: Amazon Linux 2023 on Intel/AMD.
      ami_type = "AL2023_x86_64_STANDARD"
      # Machine size: 2 vCPU, 4 GiB RAM, up to 17 pods per node.
      instance_types = ["t3.medium"]
      # Never fewer than 2 nodes...
      min_size = 2
      # ...never more than 3...
      max_size = 3
      # ...and start with 2. Subnets default to subnet_ids above (private).
      desired_size = 2
    }
  }
}
