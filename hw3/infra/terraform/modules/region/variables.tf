variable "environment" {
  type = string
}

variable "suffix" {
  type = string
}

variable "cidr" {
  type = string
}

variable "azs" {
  type = list(string)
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

