variable "region" {
  description = "Requester (worker VPC) region."
  type        = string
}

variable "vpc_id" {
  description = "Worker VPC."
  type        = string
}

variable "vpc_cidr" {
  type = string
}

variable "route_table_id" {
  description = "Worker VPC route table that gets the route to the hub."
  type        = string
}

variable "hub_region" {
  type = string
}

variable "hub_vpc_id" {
  type = string
}

variable "hub_vpc_cidr" {
  type = string
}

variable "hub_route_table_ids" {
  description = "Hub route tables that get a route to the worker VPC."
  type        = list(string)
}

variable "tags" {
  type    = map(string)
  default = {}
}
