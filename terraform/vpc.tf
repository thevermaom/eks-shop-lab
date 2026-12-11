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
#
# Words used below:
#   VPC     = your own private network inside AWS.
#   subnet  = a slice of the VPC's addresses, inside one availability zone.
#   IGW     = internet gateway: the VPC's door to the internet.
#   NAT     = lets private machines call OUT to the internet without being reachable FROM it.

# Use a ready-made, widely used module that creates the VPC, subnets, route tables, IGW and NAT for us.
module "vpc" {
  # Where the module's code comes from (public Terraform registry).
  source = "terraform-aws-modules/vpc/aws"
  # Any 5.x version from 5.21 up.
  version = "~> 5.21"

  # The VPC's name tag: "shop-lab".
  name = var.project
  # The VPC's address range: 10.20.0.0/16.
  cidr = var.vpc_cidr
  # Spread subnets over these two zones.
  azs = var.azs

  # Public subnets (one per zone): the load balancer and NAT gateway live here. 256 addresses each.
  public_subnets = ["10.20.0.0/24", "10.20.1.0/24"]
  # Private subnets: the EKS worker nodes and every pod get their IPs from here.
  private_subnets = ["10.20.10.0/24", "10.20.11.0/24"]
  # Database subnets: RDS Postgres and Redis.
  database_subnets = ["10.20.20.0/24", "10.20.21.0/24"]

  # Create a NAT gateway so private subnets can reach the internet (to pull images, call AWS APIs).
  enable_nat_gateway = true
  # One NAT gateway for both AZs: fine for a lab (~$1.20/day). Production would use one per AZ.
  single_nat_gateway = true

  # Give machines DNS names; needed for EKS nodes and for private endpoint DNS names to resolve.
  enable_dns_hostnames = true
  # Turn on the VPC's built-in DNS server.
  enable_dns_support = true

  # Make an RDS "subnet group" from the database subnets (RDS needs one to know where it may run).
  create_database_subnet_group = true
  # Give database subnets their own route table...
  create_database_subnet_route_table = true
  # ...with NO route to the internet gateway...
  create_database_internet_gateway_route = false
  # ...and NO route to the NAT gateway. The databases can't reach, or be reached from, the internet.
  create_database_nat_gateway_route = false

  # Tags the AWS Load Balancer Controller reads to pick subnets for load balancers.
  public_subnet_tags = {
    # "Put internet-facing load balancers here" (our ALB).
    "kubernetes.io/role/elb" = "1"
  }
  private_subnet_tags = {
    # "Put internal-only load balancers here" (not used, but standard).
    "kubernetes.io/role/internal-elb" = "1"
  }
}

# Firewall rules for interface endpoints. count = 0 means "don't create" when the switch is off.
resource "aws_security_group" "endpoints" {
  # Create 1 copy if enable_interface_endpoints is true, otherwise 0 (none).
  count = var.enable_interface_endpoints ? 1 : 0
  # Name shown in the console.
  name = "${var.project}-vpc-endpoints"
  # What this group is for.
  description = "HTTPS from inside the VPC to AWS interface endpoints"
  # Which VPC it belongs to (an output of the module above).
  vpc_id = module.vpc.vpc_id

  # Inbound rule: allow HTTPS (port 443) from any address inside the VPC, nothing from outside.
  ingress {
    description = "HTTPS from the VPC"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }
}

# VPC endpoints: private paths from the VPC to AWS services.
module "vpc_endpoints" {
  # A sub-module of the same VPC module.
  source  = "terraform-aws-modules/vpc/aws//modules/vpc-endpoints"
  version = "~> 5.21"

  # Attach the endpoints to our VPC.
  vpc_id = module.vpc.vpc_id

  # merge() joins two maps: the S3 endpoint (always) + the four interface endpoints (only if switched on).
  endpoints = merge(
    {
      # Gateway endpoint: free, just a route-table entry for S3.
      s3 = {
        # The AWS service to reach.
        service = "s3"
        # "Gateway" type works by adding a route, not a network card.
        service_type = "Gateway"
        # Add the S3 route to the private subnets' route tables (where the pods are).
        route_table_ids = module.vpc.private_route_table_ids
        # Name tag.
        tags = { Name = "${var.project}-s3" }
      }
    },
    # If the switch is on, build one endpoint per service in the list; otherwise an empty map ({}).
    var.enable_interface_endpoints ? {
      for svc in ["sqs", "sns", "secretsmanager", "sts"] : svc => {
        # Which AWS service.
        service = svc
        # The normal service hostname (e.g. sqs.ap-south-1.amazonaws.com) resolves to the private endpoint.
        private_dns_enabled = true
        # Put the endpoint's network cards in the private subnets.
        subnet_ids = module.vpc.private_subnets
        # Protect them with the HTTPS-from-VPC firewall above.
        security_group_ids = [aws_security_group.endpoints[0].id]
        # Name tag, e.g. shop-lab-sqs.
        tags = { Name = "${var.project}-${svc}" }
      }
    } : {}
  )
}
