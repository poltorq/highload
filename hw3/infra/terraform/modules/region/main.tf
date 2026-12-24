terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws", configuration_aliases = [aws.vault]
    }
  }
}

locals {
  name = "video-${var.environment}-${var.suffix}"
  # В dev вторая частная подсеть нужна EKS и RDS. Узел и NAT остаются в первой зоне.
  worker_az_count = var.environment == "prod" ? length(var.azs) : 1
}

data "aws_region" "current" {}

data "aws_caller_identity" "current" {}

resource "aws_vpc" "main" {
  cidr_block           = var.cidr
  enable_dns_hostnames = true
  tags = {
    Name = local.name, "kubernetes.io/cluster/${local.name}" = "shared"
  }
}

resource "aws_subnet" "public" {
  count                   = local.worker_az_count
  vpc_id                  = aws_vpc.main.id
  availability_zone       = var.azs[count.index]
  cidr_block              = cidrsubnet(var.cidr, 4, count.index)
  map_public_ip_on_launch = true
  tags = {
    Name = "${local.name}-public-${count.index}", "kubernetes.io/role/elb" = "1", "kubernetes.io/cluster/${local.name}" = "shared"
  }
}

resource "aws_subnet" "private" {
  count             = length(var.azs)
  vpc_id            = aws_vpc.main.id
  availability_zone = var.azs[count.index]
  cidr_block        = cidrsubnet(var.cidr, 2, count.index + 1)
  tags = {
    Name = "${local.name}-private-${count.index}", "kubernetes.io/role/internal-elb" = "1", "kubernetes.io/cluster/${local.name}" = "shared"
  }
}

resource "aws_internet_gateway" "main" {
  vpc_id = aws_vpc.main.id
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.main.id
}

resource "aws_route" "public" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.main.id
}

resource "aws_route_table_association" "public" {
  count          = local.worker_az_count
  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

resource "aws_eip" "nat" {
  count  = local.worker_az_count
  domain = "vpc"
}

resource "aws_nat_gateway" "main" {
  count         = local.worker_az_count
  allocation_id = aws_eip.nat[count.index].id
  subnet_id     = aws_subnet.public[count.index].id
  depends_on    = [aws_internet_gateway.main]
}

resource "aws_route_table" "private" {
  count  = length(var.azs)
  vpc_id = aws_vpc.main.id
}

resource "aws_route" "private" {
  count                  = length(var.azs)
  route_table_id         = aws_route_table.private[count.index].id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.main[count.index % local.worker_az_count].id
}

resource "aws_route_table_association" "private" {
  count          = length(var.azs)
  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private[count.index].id
}

resource "aws_vpc_endpoint" "s3" {
  vpc_id          = aws_vpc.main.id
  service_name    = "com.amazonaws.${data.aws_region.current.name}.s3"
  route_table_ids = aws_route_table.private[*].id
}

resource "aws_iam_role" "eks" {
  name = "${local.name}-eks"
  assume_role_policy = jsonencode({
    Version = "2012-10-17", Statement = [{
      Action = "sts:AssumeRole", Effect = "Allow", Principal = {
        Service = "eks.amazonaws.com"
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "eks" {
  role       = aws_iam_role.eks.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "main" {
  name     = local.name
  role_arn = aws_iam_role.eks.arn
  version  = "1.36"
  vpc_config {
    subnet_ids              = aws_subnet.private[*].id
    endpoint_private_access = true
    endpoint_public_access  = true
  }

  depends_on = [aws_iam_role_policy_attachment.eks]
}

resource "aws_iam_role" "nodes" {
  name = "${local.name}-nodes"
  assume_role_policy = jsonencode({
    Version = "2012-10-17", Statement = [{
      Action = "sts:AssumeRole", Effect = "Allow", Principal = {
        Service = "ec2.amazonaws.com"
      }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "node_worker" {
  role       = aws_iam_role.nodes.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy"
}

resource "aws_iam_role_policy_attachment" "node_cni" {
  role       = aws_iam_role.nodes.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy"
}

resource "aws_iam_role_policy_attachment" "node_registry" {
  role       = aws_iam_role.nodes.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryPullOnly"
}

resource "aws_eks_node_group" "main" {
  count           = local.worker_az_count
  cluster_name    = aws_eks_cluster.main.name
  node_group_name = "${local.name}-${count.index}"
  node_role_arn   = aws_iam_role.nodes.arn
  subnet_ids      = [aws_subnet.private[count.index].id]
  instance_types  = [var.environment == "prod" ? "m7i.24xlarge" : "m7i.12xlarge"]
  capacity_type   = "ON_DEMAND"
  disk_size       = 100
  scaling_config {
    desired_size = var.node_count
    min_size     = var.node_count
    max_size     = var.node_count
  }

  update_config {
    max_unavailable = 1
  }

  depends_on = [
    aws_iam_role_policy_attachment.node_worker,
    aws_iam_role_policy_attachment.node_cni,
    aws_iam_role_policy_attachment.node_registry,
    aws_route.private, aws_route_table_association.private,
    aws_route.public, aws_route_table_association.public
  ]
}

resource "aws_eks_addon" "ebs_csi" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "aws-ebs-csi-driver"
  depends_on   = [aws_eks_pod_identity_association.workload, aws_iam_role_policy_attachment.ebs]
}

resource "aws_eks_addon" "metrics_server" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "metrics-server"
  depends_on   = [aws_eks_node_group.main]
}

resource "aws_security_group" "data" {
  name   = "${local.name}-data"
  vpc_id = aws_vpc.main.id
  dynamic "ingress" {
    for_each = [443, 5432, 6379]
    content {
      from_port   = ingress.value
      to_port     = ingress.value
      protocol    = "tcp"
      cidr_blocks = var.environment == "prod" ? ["10.10.0.0/16", "10.20.0.0/16", "10.30.0.0/16"] : [var.cidr]
    }
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }
}

resource "aws_db_subnet_group" "main" {
  name       = local.name
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_db_instance" "catalog" {
  identifier                  = "${local.name}-catalog"
  engine                      = "postgres"
  engine_version              = "16"
  availability_zone           = var.environment == "prod" ? null : var.azs[0]
  instance_class              = var.environment == "prod" ? "db.r7i.4xlarge" : "db.t4g.medium"
  allocated_storage           = var.db_size
  max_allocated_storage       = var.db_size * 2
  storage_type                = "gp3"
  storage_encrypted           = true
  db_name                     = "video"
  username                    = "video_admin"
  manage_master_user_password = true
  multi_az                    = var.environment == "prod"
  db_subnet_group_name        = aws_db_subnet_group.main.name
  vpc_security_group_ids      = [aws_security_group.data.id]
  backup_retention_period     = 30
  deletion_protection         = var.environment == "prod"
  skip_final_snapshot         = var.environment != "prod"
  final_snapshot_identifier   = var.environment == "prod" ? "${local.name}-catalog-final" : null
}

resource "aws_opensearch_domain" "discovery" {
  domain_name    = "${local.name}-search"
  engine_version = "OpenSearch_2.17"
  cluster_config {
    instance_type                 = var.environment == "prod" ? "r6g.2xlarge.search" : "t3.small.search"
    instance_count                = var.environment == "prod" ? 3 : 1
    zone_awareness_enabled        = var.environment == "prod"
    multi_az_with_standby_enabled = var.environment == "prod"
    dedicated_master_enabled      = var.environment == "prod"
    dedicated_master_type         = var.environment == "prod" ? "m6g.large.search" : null
    dedicated_master_count        = var.environment == "prod" ? 3 : null
    dynamic "zone_awareness_config" {
      for_each = var.environment == "prod" ? [1] : []
      content {
        availability_zone_count = 3
      }
    }
  }

  ebs_options {
    ebs_enabled = true
    volume_type = "gp3"
    volume_size = var.search_size
  }

  vpc_options {
    subnet_ids         = var.environment == "prod" ? aws_subnet.private[*].id : [aws_subnet.private[0].id]
    security_group_ids = [aws_security_group.data.id]
  }

  encrypt_at_rest {
    enabled = true
  }

  node_to_node_encryption {
    enabled = true
  }

  domain_endpoint_options {
    enforce_https       = true
    tls_security_policy = "Policy-Min-TLS-1-2-2019-07"
  }
}

resource "aws_elasticache_subnet_group" "main" {
  name       = local.name
  subnet_ids = aws_subnet.private[*].id
}

resource "aws_elasticache_replication_group" "insights" {
  replication_group_id        = "${local.name}-redis"
  description                 = "Recoverable popularity cache"
  engine                      = "redis"
  node_type                   = var.environment == "prod" ? "cache.r7g.large" : "cache.t4g.micro"
  num_cache_clusters          = var.cache_nodes
  preferred_cache_cluster_azs = slice(var.azs, 0, var.cache_nodes)
  automatic_failover_enabled  = var.cache_nodes > 1
  multi_az_enabled            = var.cache_nodes > 1
  subnet_group_name           = aws_elasticache_subnet_group.main.name
  security_group_ids          = [aws_security_group.data.id]
  at_rest_encryption_enabled  = true
  transit_encryption_enabled  = true
}

resource "aws_s3_bucket" "media" {
  bucket        = "${var.bucket_prefix}-${local.name}-media"
  force_destroy = false
}

resource "aws_s3_bucket_public_access_block" "media" {
  bucket                  = aws_s3_bucket.media.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "media" {
  bucket = aws_s3_bucket.media.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "media" {
  bucket = aws_s3_bucket.media.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket" "staging" {
  bucket        = "${var.bucket_prefix}-${local.name}-staging"
  force_destroy = false
}

resource "aws_s3_bucket_public_access_block" "staging" {
  bucket                  = aws_s3_bucket.staging.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "staging" {
  bucket = aws_s3_bucket.staging.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "staging" {
  bucket = aws_s3_bucket.staging.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "staging" {
  bucket = aws_s3_bucket.staging.id
  rule {
    id     = "expire-unfinished-parts"
    status = "Enabled"
    filter {
      prefix = "staging/"
    }

    expiration {
      days = 2
    }

    noncurrent_version_expiration {
      noncurrent_days = 2
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 2
    }
  }

  depends_on = [aws_s3_bucket_versioning.staging]
}

resource "aws_s3_bucket" "vault" {
  provider            = aws.vault
  bucket              = "${var.bucket_prefix}-${local.name}-vault"
  object_lock_enabled = true
  force_destroy       = false
}

resource "aws_s3_bucket_versioning" "vault" {
  provider = aws.vault
  bucket   = aws_s3_bucket.vault.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_object_lock_configuration" "vault" {
  provider   = aws.vault
  bucket     = aws_s3_bucket.vault.id
  depends_on = [aws_s3_bucket_versioning.vault]
  rule {
    default_retention {
      mode = "COMPLIANCE"
      days = 30
    }
  }
}

resource "aws_s3_bucket_public_access_block" "vault" {
  provider                = aws.vault
  bucket                  = aws_s3_bucket.vault.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "vault" {
  provider = aws.vault
  bucket   = aws_s3_bucket.vault.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

locals {
  archive_access = {
    Principal = { AWS = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:root" }
    Condition = {
      ArnEquals = {
        "aws:PrincipalArn" = [
          for suffix in local.region_suffixes :
          "arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/video-${var.environment}-${suffix}-archive"
        ]
      }
    }
  }
}

resource "aws_s3_bucket_policy" "vault_writer" {
  provider = aws.vault
  bucket   = aws_s3_bucket.vault.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      merge(local.archive_access, {
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:ListBucketVersions"]
        Resource = aws_s3_bucket.vault.arn
      }),
      merge(local.archive_access, {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:GetObjectVersion", "s3:GetObjectRetention", "s3:PutObjectRetention", "s3:GetObjectLegalHold"]
        Resource = "${aws_s3_bucket.vault.arn}/backups/*"
      }),
      merge(local.archive_access, {
        Effect   = "Allow"
        Action   = "s3:PutObjectLegalHold"
        Resource = "${aws_s3_bucket.vault.arn}/backups/src/*"
      }),
      {
        Sid       = "RequireSourceLegalHold"
        Effect    = "Deny"
        Principal = "*"
        Action    = ["s3:PutObject", "s3:PutObjectLegalHold"]
        Resource  = "${aws_s3_bucket.vault.arn}/backups/src/*"
        Condition = {
          StringNotEquals = { "s3:object-lock-legal-hold" = "ON" }
          ArnEquals       = local.archive_access.Condition.ArnEquals
        }
      },
      {
        Sid       = "LimitRetention"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObjectRetention"
        Resource  = "${aws_s3_bucket.vault.arn}/*"
        Condition = {
          NumericGreaterThan = { "s3:object-lock-remaining-retention-days" = "31" }
        }
      },
      {
        Sid       = "KeepMinimumRetention"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObjectRetention"
        Resource  = "${aws_s3_bucket.vault.arn}/*"
        Condition = {
          NumericLessThan = { "s3:object-lock-remaining-retention-days" = "30" }
        }
      }
    ]
  })
}
