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

variable "vault_account_id" {
  type = string
}

variable "cloudfront_public_key_path" {
  type = string
}

