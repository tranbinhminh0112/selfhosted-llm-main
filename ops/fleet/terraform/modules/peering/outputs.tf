output "peering_connection_id" {
  value = aws_vpc_peering_connection.this.id
}

output "cross_region" {
  value = local.cross_region
}
