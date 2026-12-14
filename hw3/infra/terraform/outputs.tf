output "a" {
  value = module.a
}

output "b" {
  value = length(module.b) > 0 ? module.b[0] : null
}

output "c" {
  value = length(module.c) > 0 ? module.c[0] : null
}

output "cdn_domain" {
  value = aws_cloudfront_distribution.media.domain_name
}

output "cdn_key_group_id" {
  value = aws_cloudfront_key_group.media.id
}

