# NETWORK: one VPC over 2 AZs with three layers of subnets.
#
#   Internet ─ IGW ─┬─ public   10.20.0.0/24, 10.20.1.0/24   ALB + NAT gateway   (tag role/elb → ALB lands here)
#                   │
#             NAT ──┼─ private  10.20.10.0/24, 10.20.11.0/24 EKS worker nodes + pod IPs (outbound via NAT)
#                   │
#                   └─ database 10.20.20.0/24, 10.20.21.0/24 RDS + Redis: NO route to the internet at all
#
# The S3 gateway endpoint adds a route in the private route tables, so pod → S3 traffic never
# leaves AWS's network and skips the NAT gateway (free, and saves NAT data charges).

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.21"

  name = var.project
  cidr = var.vpc_cidr
  azs  = var.azs

  public_subnets   = ["10.20.0.0/24", "10.20.1.0/24"]
  private_subnets  = ["10.20.10.0/24", "10.20.11.0/24"]
  database_subnets = ["10.20.20.0/24", "10.20.21.0/24"]

  # One NAT gateway for both AZs: fine for a lab (~$1.20/day). Production would use one per AZ.
  enable_nat_gateway = true
  single_nat_gateway = true

  # Needed for EKS nodes and for private endpoint DNS names to resolve.
  enable_dns_hostnames = true
  enable_dns_support   = true

  # Database subnets get their own route table with no internet route and a subnet group for RDS.
  create_database_subnet_group           = true
  create_database_subnet_route_table     = true
  create_database_internet_gateway_route = false
  create_database_nat_gateway_route      = false

  # Tags the AWS Load Balancer Controller uses to pick subnets for load balancers.
  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1" # internet-facing ALB goes here
  }
  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
}

# Security group for interface endpoints (only used when enable_interface_endpoints = true):
# HTTPS from inside the VPC only.
resource "aws_security_group" "endpoints" {
  count       = var.enable_interface_endpoints ? 1 : 0
  name        = "${var.project}-vpc-endpoints"
  description = "HTTPS from inside the VPC to AWS interface endpoints"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description = "HTTPS from the VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }
}

module "vpc_endpoints" {
  source  = "terraform-aws-modules/vpc/aws//modules/vpc-endpoints"
  version = "~> 5.21"

  vpc_id = module.vpc.vpc_id

  endpoints = merge(
    {
      # Gateway endpoint: free, just a route-table entry for S3.
      s3 = {
        service         = "s3"
        service_type    = "Gateway"
        route_table_ids = module.vpc.private_route_table_ids
        tags            = { Name = "${var.project}-s3" }
      }
    },
    var.enable_interface_endpoints ? {
      for svc in ["sqs", "sns", "secretsmanager", "sts"] : svc => {
        service             = svc
        private_dns_enabled = true # the normal service hostname resolves to the private endpoint
        subnet_ids          = module.vpc.private_subnets
        security_group_ids  = [aws_security_group.endpoints[0].id]
        tags                = { Name = "${var.project}-${svc}" }
      }
    } : {}
  )
}
