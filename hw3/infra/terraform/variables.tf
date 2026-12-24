variable "environment" {
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Выберите dev или prod."
  }
  type = string
}

variable "regions" {
  type = object({
    a = string, b = string, c = string
  })
}

variable "azs" {
  validation {
    condition = var.environment == "prod" ? alltrue([
      for zones in values(var.azs) : length(zones) == 3 && length(distinct(zones)) == 3
    ]) : length(var.azs.a) == 2 && length(distinct(var.azs.a)) == 2
    error_message = "Для EKS и RDS задайте две разные зоны в dev и три на регион в prod."
  }
  type = object({
    a = list(string), b = list(string), c = list(string)
  })
}

variable "node_count" {
  type = number
}

variable "bucket_prefix" {
  type = string
}

variable "db_size" {
  type = number
}

variable "search_size" {
  type = number
}

variable "cache_nodes" {
  type = number
}

variable "cdn_primary_region" {
  type = string
  validation {
    condition     = var.environment == "dev" ? var.cdn_primary_region == "a" : contains(["a", "b", "c"], var.cdn_primary_region)
    error_message = "Выберите существующий регион CDN."
  }
}

variable "cdn_secondary_region" {
  type = string
  validation {
    condition = var.environment == "dev" ? var.cdn_secondary_region == "a" : (
      contains(["a", "b", "c"], var.cdn_secondary_region) &&
      var.cdn_secondary_region != var.cdn_primary_region
    )
    error_message = "В prod резервный регион CDN должен отличаться от основного."
  }
}

variable "vault_account_id" {
  type = string
}

variable "cloudfront_public_key_path" {
  type = string
}

