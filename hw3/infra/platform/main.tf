terraform {
  required_version = ">= 1.10.0"
  backend "s3" {}

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.80"
    }

    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.17"
    }
  }
}

variable "environment" {
  type = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Укажите окружение dev или prod."
  }
}

variable "clusters" {
  type = object({
    a = string
    b = string
    c = string
  })
}

variable "regions" {
  type = object({
    a = string
    b = string
    c = string
  })
}

variable "monitoring_values_file" {
  type = string

  validation {
    condition     = var.monitoring_values_file == "monitoring-values-${var.environment}.yaml"
    error_message = "Выберите файл мониторинга для текущего окружения."
  }
}

variable "pair_epoch" {
  type = string
}

variable "active_region" {
  type = string
}

variable "mirror_region" {
  type = string

  validation {
    condition = var.environment == "prod" ? (
      contains(keys(var.clusters), var.active_region) &&
      contains(keys(var.clusters), var.mirror_region) &&
      var.active_region != var.mirror_region
    ) : var.active_region == "a" && var.mirror_region == "a"
    error_message = "В prod выберите два разных региона из a, b, c. В dev доступен только a."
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

data "aws_eks_cluster" "a" {
  provider = aws.a
  name     = var.clusters.a
}

data "aws_eks_cluster" "b" {
  count    = var.environment == "prod" ? 1 : 0
  provider = aws.b
  name     = var.clusters.b
}

data "aws_eks_cluster" "c" {
  count    = var.environment == "prod" ? 1 : 0
  provider = aws.c
  name     = var.clusters.c
}

provider "helm" {
  alias = "a"
  kubernetes {
    host                   = data.aws_eks_cluster.a.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.a.certificate_authority[0].data)
    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", var.clusters.a, "--region", var.regions.a]
    }
  }
}

provider "helm" {
  alias = "b"
  kubernetes {
    host                   = var.environment == "prod" ? data.aws_eks_cluster.b[0].endpoint : "https://localhost"
    cluster_ca_certificate = var.environment == "prod" ? base64decode(data.aws_eks_cluster.b[0].certificate_authority[0].data) : ""
    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", var.clusters.b, "--region", var.regions.b]
    }
  }
}

provider "helm" {
  alias = "c"
  kubernetes {
    host                   = var.environment == "prod" ? data.aws_eks_cluster.c[0].endpoint : "https://localhost"
    cluster_ca_certificate = var.environment == "prod" ? base64decode(data.aws_eks_cluster.c[0].certificate_authority[0].data) : ""
    exec {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", var.clusters.c, "--region", var.regions.c]
    }
  }
}

module "a" {
  source = "./modules/stack"
  providers = {
    helm = helm.a
  }

  monitoring_values_file = "${path.module}/${var.monitoring_values_file}"
  environment            = var.environment
  region_letter          = "a"
  pair_epoch             = var.pair_epoch
  active_region          = var.active_region
  mirror_region          = var.mirror_region
}

module "b" {
  count  = var.environment == "prod" ? 1 : 0
  source = "./modules/stack"
  providers = {
    helm = helm.b
  }

  monitoring_values_file = "${path.module}/${var.monitoring_values_file}"
  environment            = var.environment
  region_letter          = "b"
  pair_epoch             = var.pair_epoch
  active_region          = var.active_region
  mirror_region          = var.mirror_region
}

module "c" {
  count  = var.environment == "prod" ? 1 : 0
  source = "./modules/stack"
  providers = {
    helm = helm.c
  }

  monitoring_values_file = "${path.module}/${var.monitoring_values_file}"
  environment            = var.environment
  region_letter          = "c"
  pair_epoch             = var.pair_epoch
  active_region          = var.active_region
  mirror_region          = var.mirror_region
}

