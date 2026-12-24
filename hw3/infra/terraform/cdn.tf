resource "aws_cloudfront_origin_access_control" "media" {
  provider                          = aws.a
  name                              = "video-${var.environment}-media"
  description                       = "Signed S3 origins for published media"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

resource "aws_cloudfront_public_key" "media" {
  provider    = aws.a
  name        = "video-${var.environment}-viewer-key"
  encoded_key = file(var.cloudfront_public_key_path)
}

resource "aws_cloudfront_key_group" "media" {
  provider = aws.a
  name     = "video-${var.environment}-viewer-keys"
  items    = [aws_cloudfront_public_key.media.id]
}

resource "aws_cloudfront_distribution" "media" {
  provider    = aws.a
  enabled     = true
  comment     = "Published video HLS only; signing required"
  price_class = "PriceClass_All"
  origin {
    domain_name              = module.a.media_bucket_domain
    origin_id                = "media-a"
    origin_access_control_id = aws_cloudfront_origin_access_control.media.id
  }

  dynamic "origin" {
    for_each = var.environment == "prod" ? [1] : []
    content {
      domain_name              = module.b[0].media_bucket_domain
      origin_id                = "media-b"
      origin_access_control_id = aws_cloudfront_origin_access_control.media.id
    }
  }

  dynamic "origin" {
    for_each = var.environment == "prod" ? [1] : []
    content {
      domain_name              = module.c[0].media_bucket_domain
      origin_id                = "media-c"
      origin_access_control_id = aws_cloudfront_origin_access_control.media.id
    }
  }

  dynamic "origin_group" {
    for_each = var.environment == "prod" ? [1] : []
    content {
      origin_id = "media-pair"
      failover_criteria {
        status_codes = [403, 404, 500, 502, 503, 504]
      }

      member {
        origin_id = "media-${var.cdn_primary_region}"
      }

      member {
        origin_id = "media-${var.cdn_secondary_region}"
      }
    }
  }

  default_cache_behavior {
    target_origin_id       = var.environment == "prod" ? "media-pair" : "media-a"
    viewer_protocol_policy = "https-only"
    allowed_methods        = ["GET", "HEAD"]
    cached_methods         = ["GET", "HEAD"]
    trusted_key_groups     = [aws_cloudfront_key_group.media.id]
    forwarded_values {
      query_string = false
      cookies {
        forward = "none"
      }
    }

    min_ttl     = 0
    default_ttl = 3600
    max_ttl     = 86400
    compress    = false
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  viewer_certificate {
    cloudfront_default_certificate = true
  }
}

resource "aws_s3_bucket_policy" "media_a_cdn" {
  provider = aws.a
  bucket   = module.a.media_bucket
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid    = "AllowCloudFrontPublishedOnly"
      Effect = "Allow"
      Principal = {
        Service = "cloudfront.amazonaws.com"
      }

      Action   = ["s3:GetObject"]
      Resource = ["${module.a.media_bucket_arn}/media/*"]
      Condition = {
        StringEquals = {
          "AWS:SourceArn" = aws_cloudfront_distribution.media.arn
        }
      }
    }]
  })
}

resource "aws_s3_bucket_policy" "media_b_cdn" {
  count    = var.environment == "prod" ? 1 : 0
  provider = aws.b
  bucket   = module.b[0].media_bucket
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid    = "AllowCloudFrontPublishedOnly"
      Effect = "Allow"
      Principal = {
        Service = "cloudfront.amazonaws.com"
      }

      Action   = ["s3:GetObject"]
      Resource = ["${module.b[0].media_bucket_arn}/media/*"]
      Condition = {
        StringEquals = {
          "AWS:SourceArn" = aws_cloudfront_distribution.media.arn
        }
      }
    }]
  })
}

resource "aws_s3_bucket_policy" "media_c_cdn" {
  count    = var.environment == "prod" ? 1 : 0
  provider = aws.c
  bucket   = module.c[0].media_bucket
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid    = "AllowCloudFrontPublishedOnly"
      Effect = "Allow"
      Principal = {
        Service = "cloudfront.amazonaws.com"
      }
      Action   = ["s3:GetObject"]
      Resource = ["${module.c[0].media_bucket_arn}/media/*"]
      Condition = {
        StringEquals = {
          "AWS:SourceArn" = aws_cloudfront_distribution.media.arn
        }
      }
    }]
  })
}

