# DATA LAYER: RDS PostgreSQL + ElastiCache Redis, both in the database subnets (no internet route).
#
#   cart / order pods ──5432──→ RDS     (security group: only from the EKS node security group)
#   cart pods         ──6379──→ Redis   (same rule, TLS on the wire)
#
# With the VPC CNI, pods send traffic from their node's security group, so "allow from the node SG"
# means "allow from pods in this cluster" and nothing else in the VPC.

# ---------- RDS PostgreSQL ----------

resource "aws_security_group" "rds" {
  name        = "${var.project}-rds"
  description = "PostgreSQL from EKS nodes and pods only"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description     = "PostgreSQL from the EKS node security group"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }
}

resource "aws_db_instance" "main" {
  identifier     = "${var.project}-pg"
  engine         = "postgres"
  engine_version = "17" # newest major; AWS picks the latest minor
  instance_class = "db.t4g.micro"

  allocated_storage = 20
  storage_type      = "gp3"
  storage_encrypted = true

  db_name  = "shop"
  username = "shopadmin"
  # RDS creates the password, stores it in Secrets Manager and rotates it (every 7 days).
  # Terraform never sees it, so it is not in state either. External Secrets reads it for the pods.
  manage_master_user_password = true

  db_subnet_group_name   = module.vpc.database_subnet_group_name
  vpc_security_group_ids = [aws_security_group.rds.id]
  publicly_accessible    = false
  multi_az               = false # one AZ is fine for a lab; production: true

  backup_retention_period = 1
  apply_immediately       = true
  # Lab settings so terraform destroy finishes cleanly. Production would keep a final snapshot.
  skip_final_snapshot = true
  deletion_protection = false
}

# ---------- ElastiCache Redis ----------

resource "aws_security_group" "redis" {
  name        = "${var.project}-redis"
  description = "Redis from EKS nodes and pods only"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description     = "Redis from the EKS node security group"
    from_port       = 6379
    to_port         = 6379
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }
}

resource "aws_elasticache_subnet_group" "redis" {
  name       = "${var.project}-redis"
  subnet_ids = module.vpc.database_subnets
}

resource "aws_elasticache_replication_group" "redis" {
  replication_group_id = "${var.project}-redis"
  description          = "Short-lived cart cache (keys expire after 60 s)"
  engine               = "redis"
  engine_version       = "7.1"
  node_type            = "cache.t4g.micro"
  num_cache_clusters   = 1 # one node: a cache can be lost, RDS still has the data

  subnet_group_name  = aws_elasticache_subnet_group.redis.name
  security_group_ids = [aws_security_group.redis.id]

  at_rest_encryption_enabled = true
  transit_encryption_enabled = true # clients must connect with TLS (rediss://)
  apply_immediately          = true
}
