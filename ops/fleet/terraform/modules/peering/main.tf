# Worker VPC <-> hub VPC peering, requester on the worker side, accepter in
# the hub, plus the route in each direction. Same account, so no owner id
# and auto_accept works. The ap-northeast-1 worker VPC is a separate VPC in
# the hub's own region: still a peering connection, just with no peer_region
# (setting it equal to the requester's region is rejected by the API).

locals {
  cross_region = var.region != var.hub_region
}

resource "aws_vpc_peering_connection" "this" {
  region      = var.region
  vpc_id      = var.vpc_id
  peer_vpc_id = var.hub_vpc_id
  peer_region = local.cross_region ? var.hub_region : null
  tags        = merge(var.tags, { Name = "glm-worker-${var.region}-to-hub" })
}

resource "aws_vpc_peering_connection_accepter" "hub" {
  region                    = var.hub_region
  vpc_peering_connection_id = aws_vpc_peering_connection.this.id
  auto_accept               = true
  tags                      = merge(var.tags, { Name = "glm-worker-${var.region}-to-hub" })
}

# Routes only after the accepter: a pending-acceptance pcx is not a valid
# route target and the apply would fail on the first run.
resource "aws_route" "to_hub" {
  region                    = var.region
  route_table_id            = var.route_table_id
  destination_cidr_block    = var.hub_vpc_cidr
  vpc_peering_connection_id = aws_vpc_peering_connection.this.id
  depends_on                = [aws_vpc_peering_connection_accepter.hub]
}

resource "aws_route" "from_hub" {
  for_each = toset(var.hub_route_table_ids)

  region                    = var.hub_region
  route_table_id            = each.key
  destination_cidr_block    = var.vpc_cidr
  vpc_peering_connection_id = aws_vpc_peering_connection.this.id
  depends_on                = [aws_vpc_peering_connection_accepter.hub]
}
