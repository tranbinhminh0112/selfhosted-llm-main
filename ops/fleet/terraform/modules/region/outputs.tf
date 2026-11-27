output "vpc_id" {
  value = aws_vpc.this.id
}

output "vpc_cidr" {
  value = aws_vpc.this.cidr_block
}

output "route_table_id" {
  value = aws_route_table.this.id
}

output "sg_id" {
  value = aws_security_group.worker.id
}

output "subnets_by_az" {
  description = "az -> subnet id. The hunter picks one and passes it as --subnet-id."
  value       = { for az, s in aws_subnet.az : az => s.id }
}

output "launch_templates" {
  description = "profile -> {id, name}."
  value = {
    for p, lt in aws_launch_template.worker : p => { id = lt.id, name = lt.name }
  }
}

output "ami_id" {
  description = "DLAMI resolved for this region at the last apply (informational)."
  value       = data.aws_ami.dlami.id
}
