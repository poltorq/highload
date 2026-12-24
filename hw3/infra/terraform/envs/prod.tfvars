environment                = "prod"
regions                    = { a = "eu-central-1", b = "eu-west-1", c = "eu-north-1" }
azs                        = { a = ["eu-central-1a", "eu-central-1b", "eu-central-1c"], b = ["eu-west-1a", "eu-west-1b", "eu-west-1c"], c = ["eu-north-1a", "eu-north-1b", "eu-north-1c"] }
node_count                 = 150
bucket_prefix              = "REPLACE-WITH-GLOBALLY-UNIQUE-PREFIX"
db_size                    = 500
search_size                = 500
cache_nodes                = 3
cdn_primary_region         = "a"
cdn_secondary_region       = "b"
vault_account_id           = "000000000000" # Укажите номер архивного аккаунта.
cloudfront_public_key_path = "REPLACE-WITH-PUBLIC-KEY-PEM-PATH"
