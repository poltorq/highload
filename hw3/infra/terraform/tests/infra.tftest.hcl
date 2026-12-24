mock_provider "aws" {
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012" }
  }
}
run "topology" {
  command = plan
  providers = {
    aws.a       = aws
    aws.b       = aws
    aws.c       = aws
    aws.vault_a = aws
    aws.vault_b = aws
    aws.vault_c = aws
  }
  variables {
    bucket_prefix              = "hw3-local"
    vault_account_id           = "123456789013"
    cloudfront_public_key_path = "tests/public.pem"
  }
  assert {
    condition     = length(module.b) + length(module.c) == (var.environment == "prod" ? 2 : 0)
    error_message = "Число регионов не совпадает с заданным окружением."
  }
  assert {
    condition     = length(module.a.private_route_table_ids) == (var.environment == "prod" ? 3 : 2)
    error_message = "Неверное число приватных подсетей."
  }
  assert {
    condition     = var.node_count == (var.environment == "prod" ? 150 : 1)
    error_message = "Число узлов в зоне расходится с таблицей NODES."
  }
  assert {
    condition     = var.cache_nodes == (var.environment == "prod" ? 3 : 1)
    error_message = "Число узлов Redis расходится с таблицей STORAGE."
  }
  assert {
    condition     = var.db_size == (var.environment == "prod" ? 500 : 20)
    error_message = "Размер диска PostgreSQL расходится с таблицей STORAGE."
  }
  assert {
    condition     = var.search_size == (var.environment == "prod" ? 500 : 10)
    error_message = "Размер диска OpenSearch расходится с таблицей STORAGE."
  }
  assert {
    condition = var.environment == "dev" ? true : (
      one(aws_cloudfront_distribution.media.origin_group).member[0].origin_id == "media-${var.cdn_primary_region}" &&
      one(aws_cloudfront_distribution.media.origin_group).member[1].origin_id == "media-${var.cdn_secondary_region}"
    )
    error_message = "Пара CDN не совпадает с выбранными рабочими регионами."
  }
}
