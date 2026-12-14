resource "aws_vpc_peering_connection" "ab" {
  count       = var.environment == "prod" ? 1 : 0
  provider    = aws.a
  vpc_id      = module.a.vpc_id
  peer_vpc_id = module.b[0].vpc_id
  peer_region = var.regions.b
  auto_accept = false
}

resource "aws_vpc_peering_connection_accepter" "ab" {
  count                     = var.environment == "prod" ? 1 : 0
  provider                  = aws.b
  vpc_peering_connection_id = aws_vpc_peering_connection.ab[0].id
  auto_accept               = true
}

resource "aws_vpc_peering_connection_options" "ab_a_dns" {
  count                     = var.environment == "prod" ? 1 : 0
  provider                  = aws.a
  vpc_peering_connection_id = aws_vpc_peering_connection.ab[0].id
  requester {
    allow_remote_vpc_dns_resolution = true
  }

  depends_on = [aws_vpc_peering_connection_accepter.ab]
}

resource "aws_vpc_peering_connection_options" "ab_b_dns" {
  count                     = var.environment == "prod" ? 1 : 0
  provider                  = aws.b
  vpc_peering_connection_id = aws_vpc_peering_connection.ab[0].id
  accepter {
    allow_remote_vpc_dns_resolution = true
  }

  depends_on = [aws_vpc_peering_connection_accepter.ab]
}

resource "aws_route" "ab_a" {
  count                     = var.environment == "prod" ? length(module.a.private_route_table_ids) : 0
  provider                  = aws.a
  route_table_id            = module.a.private_route_table_ids[count.index]
  destination_cidr_block    = "10.20.0.0/16"
  vpc_peering_connection_id = aws_vpc_peering_connection.ab[0].id
  depends_on                = [aws_vpc_peering_connection_accepter.ab]
}

resource "aws_route" "ab_b" {
  count                     = var.environment == "prod" ? length(module.b[0].private_route_table_ids) : 0
  provider                  = aws.b
  route_table_id            = module.b[0].private_route_table_ids[count.index]
  destination_cidr_block    = "10.10.0.0/16"
  vpc_peering_connection_id = aws_vpc_peering_connection.ab[0].id
  depends_on                = [aws_vpc_peering_connection_accepter.ab]
}

resource "aws_vpc_peering_connection" "bc" {
  count       = var.environment == "prod" ? 1 : 0
  provider    = aws.b
  vpc_id      = module.b[0].vpc_id
  peer_vpc_id = module.c[0].vpc_id
  peer_region = var.regions.c
  auto_accept = false
}

resource "aws_vpc_peering_connection_accepter" "bc" {
  count                     = var.environment == "prod" ? 1 : 0
  provider                  = aws.c
  vpc_peering_connection_id = aws_vpc_peering_connection.bc[0].id
  auto_accept               = true
}

resource "aws_vpc_peering_connection_options" "bc_b_dns" {
  count                     = var.environment == "prod" ? 1 : 0
  provider                  = aws.b
  vpc_peering_connection_id = aws_vpc_peering_connection.bc[0].id
  requester {
    allow_remote_vpc_dns_resolution = true
  }

  depends_on = [aws_vpc_peering_connection_accepter.bc]
}

resource "aws_vpc_peering_connection_options" "bc_c_dns" {
  count                     = var.environment == "prod" ? 1 : 0
  provider                  = aws.c
  vpc_peering_connection_id = aws_vpc_peering_connection.bc[0].id
  accepter {
    allow_remote_vpc_dns_resolution = true
  }

  depends_on = [aws_vpc_peering_connection_accepter.bc]
}

resource "aws_route" "bc_b" {
  count                     = var.environment == "prod" ? length(module.b[0].private_route_table_ids) : 0
  provider                  = aws.b
  route_table_id            = module.b[0].private_route_table_ids[count.index]
  destination_cidr_block    = "10.30.0.0/16"
  vpc_peering_connection_id = aws_vpc_peering_connection.bc[0].id
  depends_on                = [aws_vpc_peering_connection_accepter.bc]
}

resource "aws_route" "bc_c" {
  count                     = var.environment == "prod" ? length(module.c[0].private_route_table_ids) : 0
  provider                  = aws.c
  route_table_id            = module.c[0].private_route_table_ids[count.index]
  destination_cidr_block    = "10.20.0.0/16"
  vpc_peering_connection_id = aws_vpc_peering_connection.bc[0].id
  depends_on                = [aws_vpc_peering_connection_accepter.bc]
}

resource "aws_vpc_peering_connection" "ac" {
  count       = var.environment == "prod" ? 1 : 0
  provider    = aws.a
  vpc_id      = module.a.vpc_id
  peer_vpc_id = module.c[0].vpc_id
  peer_region = var.regions.c
  auto_accept = false
}

resource "aws_vpc_peering_connection_accepter" "ac" {
  count                     = var.environment == "prod" ? 1 : 0
  provider                  = aws.c
  vpc_peering_connection_id = aws_vpc_peering_connection.ac[0].id
  auto_accept               = true
}

resource "aws_vpc_peering_connection_options" "ac_a_dns" {
  count                     = var.environment == "prod" ? 1 : 0
  provider                  = aws.a
  vpc_peering_connection_id = aws_vpc_peering_connection.ac[0].id
  requester {
    allow_remote_vpc_dns_resolution = true
  }

  depends_on = [aws_vpc_peering_connection_accepter.ac]
}

resource "aws_vpc_peering_connection_options" "ac_c_dns" {
  count                     = var.environment == "prod" ? 1 : 0
  provider                  = aws.c
  vpc_peering_connection_id = aws_vpc_peering_connection.ac[0].id
  accepter {
    allow_remote_vpc_dns_resolution = true
  }

  depends_on = [aws_vpc_peering_connection_accepter.ac]
}

resource "aws_route" "ac_a" {
  count                     = var.environment == "prod" ? length(module.a.private_route_table_ids) : 0
  provider                  = aws.a
  route_table_id            = module.a.private_route_table_ids[count.index]
  destination_cidr_block    = "10.30.0.0/16"
  vpc_peering_connection_id = aws_vpc_peering_connection.ac[0].id
  depends_on                = [aws_vpc_peering_connection_accepter.ac]
}

resource "aws_route" "ac_c" {
  count                     = var.environment == "prod" ? length(module.c[0].private_route_table_ids) : 0
  provider                  = aws.c
  route_table_id            = module.c[0].private_route_table_ids[count.index]
  destination_cidr_block    = "10.10.0.0/16"
  vpc_peering_connection_id = aws_vpc_peering_connection.ac[0].id
  depends_on                = [aws_vpc_peering_connection_accepter.ac]
}

