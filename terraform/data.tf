# DATA LAYER: RDS PostgreSQL + ElastiCache Redis, both in the database subnets (no internet route).
#
#   cart / order pods ──5432──→ RDS     (security group: only from the EKS node security group)
#   cart pods         ──6379──→ Redis   (same rule, TLS on the wire)
#
# With the VPC CNI, pods send traffic from their node's security group, so "allow from the node SG"
# means "allow from pods in this cluster" and nothing else in the VPC.
#
# Words used below:
#   RDS            = Amazon's managed database service; here it runs PostgreSQL (the permanent store).
#   ElastiCache    = Amazon's managed Redis: a very fast in-memory store, used as the cart cache.
#   security group = a firewall attached to a resource, listing who may connect to which port.

# ---------- RDS PostgreSQL ----------

# Firewall for the database.
resource "aws_security_group" "rds" {
  # Name shown in the console: shop-lab-rds.
  name = "${var.project}-rds"
  # What it is for.
  description = "PostgreSQL from EKS nodes and pods only"
  # It lives in our VPC.
  vpc_id = module.vpc.vpc_id

  # Inbound rule: allow PostgreSQL's port 5432...
  ingress {
    description = "PostgreSQL from the EKS node security group"
    from_port   = 5432
    to_port     = 5432
    protocol    = "tcp"
    # ...but only from machines in the EKS nodes' security group (i.e. our pods). Nobody else.
    security_groups = [module.eks.node_security_group_id]
  }
}

# The PostgreSQL database itself.
resource "aws_db_instance" "main" {
  # The database server's name in AWS: shop-lab-pg.
  identifier = "${var.project}-pg"
  # Database software.
  engine = "postgres"
  # Newest major version; AWS picks the latest minor.
  engine_version = "17"
  # Machine size: the smallest ARM (Graviton) size, 2 vCPU burst, 1 GiB RAM.
  instance_class = "db.t4g.micro"

  # 20 GiB of disk...
  allocated_storage = 20
  # ...on gp3 SSD...
  storage_type = "gp3"
  # ...encrypted at rest.
  storage_encrypted = true

  # Name of the database created inside the server.
  db_name = "shop"
  # The admin login name.
  username = "shopadmin"
  # RDS creates the password, stores it in Secrets Manager and rotates it (every 7 days).
  # Terraform never sees it, so it is not in state either. External Secrets reads it for the pods.
  manage_master_user_password = true

  # Run only in the database subnets (made in vpc.tf).
  db_subnet_group_name = module.vpc.database_subnet_group_name
  # Protect it with the firewall above.
  vpc_security_group_ids = [aws_security_group.rds.id]
  # No public IP address: unreachable from the internet.
  publicly_accessible = false
  # One AZ is fine for a lab; production: true (a standby copy in the second zone).
  multi_az = false

  # Keep automatic backups for 1 day.
  backup_retention_period = 1
  # Apply changes now instead of waiting for the weekly maintenance window.
  apply_immediately = true
  # Lab settings so terraform destroy finishes cleanly. Production would keep a final snapshot...
  skip_final_snapshot = true
  # ...and would block deletion.
  deletion_protection = false
}

# ---------- ElastiCache Redis ----------

# Firewall for Redis.
resource "aws_security_group" "redis" {
  name        = "${var.project}-redis"
  description = "Redis from EKS nodes and pods only"
  vpc_id      = module.vpc.vpc_id

  # Inbound rule: allow Redis's port 6379 only from the EKS nodes (our pods).
  ingress {
    description     = "Redis from the EKS node security group"
    from_port       = 6379
    to_port         = 6379
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }
}

# Tells ElastiCache which subnets it may use: the database subnets.
resource "aws_elasticache_subnet_group" "redis" {
  name       = "${var.project}-redis"
  subnet_ids = module.vpc.database_subnets
}

# The Redis server ("replication group" is ElastiCache's name for a Redis deployment).
resource "aws_elasticache_replication_group" "redis" {
  # Its name in AWS: shop-lab-redis.
  replication_group_id = "${var.project}-redis"
  # What it is for.
  description = "Short-lived cart cache (keys expire after 60 s)"
  # Software and version.
  engine         = "redis"
  engine_version = "7.1"
  # Smallest machine size.
  node_type = "cache.t4g.micro"
  # One node: a cache can be lost, RDS still has the data.
  num_cache_clusters = 1

  # Run in the subnets above...
  subnet_group_name = aws_elasticache_subnet_group.redis.name
  # ...behind the firewall above.
  security_group_ids = [aws_security_group.redis.id]

  # Encrypt data stored on disk.
  at_rest_encryption_enabled = true
  # Encrypt data on the network: clients must connect with TLS (rediss://, note the double s).
  transit_encryption_enabled = true
  # Apply changes now.
  apply_immediately = true
}
