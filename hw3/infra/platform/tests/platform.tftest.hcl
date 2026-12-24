mock_provider "aws" {
  mock_data "aws_eks_cluster" {
    defaults = {
      endpoint              = "https://example.invalid"
      certificate_authority = [{ data = "VGVzdA==" }]
    }
  }
}

mock_provider "helm" {}

run "stack" {
  command = plan
  providers = {
    aws.a  = aws
    aws.b  = aws
    aws.c  = aws
    helm.a = helm
    helm.b = helm
    helm.c = helm
  }
  assert {
    condition     = length(module.b) == (var.environment == "prod" ? 1 : 0) && length(module.c) == length(module.b)
    error_message = "Неверное число кластеров."
  }
}
