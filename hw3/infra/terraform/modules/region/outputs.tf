output "cluster_name" {
  value = aws_eks_cluster.main.name
}

output "database_endpoint" {
  value = aws_db_instance.catalog.endpoint
}

output "opensearch_endpoint" {
  value = aws_opensearch_domain.discovery.endpoint
}

output "redis_endpoint" {
  value = aws_elasticache_replication_group.insights.primary_endpoint_address
}

output "media_bucket" {
  value = aws_s3_bucket.media.bucket
}

output "staging_bucket" {
  value = aws_s3_bucket.staging.bucket
}

output "media_bucket_arn" {
  value = aws_s3_bucket.media.arn
}

output "media_bucket_domain" {
  value = aws_s3_bucket.media.bucket_regional_domain_name
}

output "vault_bucket" {
  value = aws_s3_bucket.vault.bucket
}

output "vpc_id" {
  value = aws_vpc.main.id
}

output "private_route_table_ids" {
  value = aws_route_table.private[*].id
}

