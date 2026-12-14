environment            = "prod"
clusters               = { a = "video-prod-a", b = "video-prod-b", c = "video-prod-c" }
regions                = { a = "eu-central-1", b = "eu-west-1", c = "eu-north-1" }
monitoring_values_file = "monitoring-values-prod.yaml"
pair_epoch             = "00000000-0000-4000-8000-000000000002"
active_region          = "a"
mirror_region          = "b"
