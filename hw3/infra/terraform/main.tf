terraform {
  required_version = ">= 1.10.0"
  backend "s3" {}

  required_providers {
    aws = {
      source = "hashicorp/aws", version = "~> 5.80"
    }
  }
}

provider "aws" {
  alias  = "a"
  region = var.regions.a
}

provider "aws" {
  alias  = "b"
  region = var.regions.b
}

provider "aws" {
  alias  = "c"
  region = var.regions.c
}

provider "aws" {
  alias  = "vault_a"
  region = var.regions.a
  assume_role {
    role_arn = "arn:aws:iam::${var.vault_account_id}:role/VideoVaultProvisioner"
  }
}

provider "aws" {
  alias  = "vault_b"
  region = var.regions.b
  assume_role {
    role_arn = "arn:aws:iam::${var.vault_account_id}:role/VideoVaultProvisioner"
  }
}

provider "aws" {
  alias  = "vault_c"
  region = var.regions.c
  assume_role {
    role_arn = "arn:aws:iam::${var.vault_account_id}:role/VideoVaultProvisioner"
  }
}

module "a" {
  source = "./modules/region"
  providers = {
    aws = aws.a, aws.vault = aws.vault_a
  }

  environment   = var.environment
  suffix        = "a"
  cidr          = "10.10.0.0/16"
  azs           = var.azs.a
  node_count    = var.node_count
  bucket_prefix = var.bucket_prefix
  db_size       = var.db_size
  search_size   = var.search_size
  cache_nodes   = var.cache_nodes
}

module "b" {
  count  = var.environment == "prod" ? 1 : 0
  source = "./modules/region"
  providers = {
    aws = aws.b, aws.vault = aws.vault_b
  }

  environment   = var.environment
  suffix        = "b"
  cidr          = "10.20.0.0/16"
  azs           = var.azs.b
  node_count    = var.node_count
  bucket_prefix = var.bucket_prefix
  db_size       = var.db_size
  search_size   = var.search_size
  cache_nodes   = var.cache_nodes
}

module "c" {
  count  = var.environment == "prod" ? 1 : 0
  source = "./modules/region"
  providers = {
    aws = aws.c, aws.vault = aws.vault_c
  }

  environment   = var.environment
  suffix        = "c"
  cidr          = "10.30.0.0/16"
  azs           = var.azs.c
  node_count    = var.node_count
  bucket_prefix = var.bucket_prefix
  db_size       = var.db_size
  search_size   = var.search_size
  cache_nodes   = var.cache_nodes
}

