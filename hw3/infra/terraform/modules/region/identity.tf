locals {
  workloads = {
    ebs-csi-controller-sa = "ebs"
    video-api             = "api"
    video-upload          = "media"
    video-worker-encode   = "media"
    video-worker-backup   = "archive"
    video-worker-jobs     = "archive"
  }
  region_suffixes = var.environment == "prod" ? ["a", "b", "c"] : ["a"]
  bucket_arns = {
    for kind in ["media", "staging", "vault"] : kind => flatten([
      for suffix in local.region_suffixes : [
        "arn:aws:s3:::${var.bucket_prefix}-video-${var.environment}-${suffix}-${kind}",
        "arn:aws:s3:::${var.bucket_prefix}-video-${var.environment}-${suffix}-${kind}/*"
      ]
    ])
  }
}

resource "aws_eks_addon" "identity" {
  cluster_name = aws_eks_cluster.main.name
  addon_name   = "eks-pod-identity-agent"
  depends_on   = [aws_eks_node_group.main]
}

resource "aws_iam_role" "workload" {
  for_each = toset(values(local.workloads))
  name     = "${local.name}-${each.key}"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = ["sts:AssumeRole", "sts:TagSession"]
      Principal = { Service = "pods.eks.amazonaws.com" }
      Condition = {
        StringEquals = { "aws:RequestTag/eks-cluster-name" = local.name }
      }
    }]
  })
}

resource "aws_eks_pod_identity_association" "workload" {
  for_each        = local.workloads
  cluster_name    = aws_eks_cluster.main.name
  namespace       = each.value == "ebs" ? "kube-system" : "video"
  service_account = each.key
  role_arn        = aws_iam_role.workload[each.value].arn
  depends_on      = [aws_eks_addon.identity]
}

resource "aws_iam_role_policy_attachment" "ebs" {
  role       = aws_iam_role.workload["ebs"].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy"
}

resource "aws_iam_role_policy" "objects" {
  for_each = {
    api     = ["media", "staging"]
    media   = ["media", "staging"]
    archive = ["media", "staging", "vault"]
  }
  name = "${local.name}-objects"
  role = aws_iam_role.workload[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["s3:GetObject", "s3:PutObject", "s3:ListBucket", "s3:GetObjectVersion", "s3:ListBucketVersions"]
      Resource = flatten([for kind in each.value : local.bucket_arns[kind]])
    }]
  })
}

resource "aws_iam_role_policy" "search" {
  for_each = toset(["api", "archive"])
  name     = "${local.name}-search"
  role     = aws_iam_role.workload[each.key].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["es:ESHttpGet", "es:ESHttpHead", "es:ESHttpPost", "es:ESHttpPut", "es:ESHttpDelete"]
      Resource = "${aws_opensearch_domain.discovery.arn}/*"
    }]
  })
}

resource "aws_iam_role_policy" "archive_retention" {
  name = "${local.name}-retention"
  role = aws_iam_role.workload["archive"].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["s3:GetObjectRetention", "s3:PutObjectRetention", "s3:GetObjectLegalHold"]
      Resource = [for arn in local.bucket_arns.vault : arn if endswith(arn, "/*")]
      }, {
      Effect   = "Allow"
      Action   = "s3:PutObjectLegalHold"
      Resource = [for arn in local.bucket_arns.vault : "${arn}/backups/src/*" if !endswith(arn, "/*")]
      Condition = {
        StringEquals = { "s3:object-lock-legal-hold" = "ON" }
      }
    }]
  })
}
