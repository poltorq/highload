environment                = "dev"
regions                    = { a = "eu-central-1", b = "eu-west-1", c = "eu-north-1" }
azs                        = { a = ["eu-central-1a", "eu-central-1b"], b = ["eu-west-1a"], c = ["eu-north-1a"] }
node_count                 = 1
bucket_prefix              = "REPLACE-WITH-GLOBALLY-UNIQUE-PREFIX"
db_size                    = 20
search_size                = 10
cache_nodes                = 1
cdn_primary_region         = "a"
cdn_secondary_region       = "a"
vault_account_id           = "000000000000" # Укажите номер архивного аккаунта.
cloudfront_public_key_path = "REPLACE-WITH-PUBLIC-KEY-PEM-PATH"
