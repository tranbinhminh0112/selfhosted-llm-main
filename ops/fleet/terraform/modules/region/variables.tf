variable "region" {
  description = "Region every resource here is created in."
  type        = string
}

variable "cidr_index" {
  description = "n in 10.<n>.0.0/16."
  type        = number
  validation {
    condition     = var.cidr_index >= 1 && var.cidr_index <= 255
    error_message = "cidr_index must be 1..255; 0 is the hub."
  }
}

variable "hub_vpc_cidr" {
  description = "Only source allowed to reach :8001 on a worker."
  type        = string
}

variable "fleet_tag" {
  type = string
}

variable "artifacts_bucket" {
  type = string
}

variable "worker_instance_profile_name" {
  type = string
}

variable "root_volume_gb" {
  type = number
}

variable "user_data_base64" {
  description = "bootstrap.sh, already base64-encoded (done once at the root)."
  type        = string
}

variable "profiles" {
  type = map(object({
    instance_type  = string
    max_spot_price = optional(string)
  }))
}
