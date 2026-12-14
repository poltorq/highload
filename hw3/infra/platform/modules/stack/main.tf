terraform {
  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.17"
    }
  }
}

variable "environment" {
  type = string
}

variable "monitoring_values_file" {
  type = string
}

variable "region_letter" {
  type = string
}

variable "pair_epoch" {
  type = string
}

variable "active_region" {
  type = string
}

variable "mirror_region" {
  type = string
}

resource "helm_release" "pair_config" {
  name             = "video-pair"
  chart            = "${path.module}/pair-config"
  namespace        = "video"
  create_namespace = true
  values = [yamlencode({
    region       = var.region_letter
    pairEpoch    = var.pair_epoch
    activeRegion = var.active_region
    mirrorRegion = var.mirror_region
  })]
}

resource "helm_release" "storageclass" {
  name      = "ebs-storageclass"
  chart     = "${path.module}/storageclass"
  namespace = "kube-system"
}

resource "helm_release" "base" {
  name             = "istio-base"
  repository       = "https://blob.istio.io/istio-release/charts"
  chart            = "base"
  version          = "1.31.5"
  namespace        = "istio-system"
  create_namespace = true
}

resource "helm_release" "istiod" {
  name             = "istiod"
  repository       = "https://blob.istio.io/istio-release/charts"
  chart            = "istiod"
  version          = "1.31.5"
  namespace        = "istio-system"
  create_namespace = true
  values           = [file("${path.module}/istiod-values-${var.environment}.yaml")]
  depends_on       = [helm_release.base]
}

resource "helm_release" "gateway" {
  name             = "istio-ingressgateway"
  repository       = "https://blob.istio.io/istio-release/charts"
  chart            = "gateway"
  version          = "1.31.5"
  namespace        = "istio-ingress"
  timeout          = 900
  create_namespace = true
  values           = [file("${path.module}/gateway-values-${var.environment}.yaml")]
  depends_on       = [helm_release.istiod]
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "93.4.0"
  namespace        = "monitoring"
  create_namespace = true
  values           = [file(var.monitoring_values_file)]
  depends_on       = [helm_release.storageclass]
}

