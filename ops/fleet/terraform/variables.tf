# ---------------------------------------------------------------- hub (Tokyo)

variable "hub_region" {
  description = "Region of the Tokyo box. Also the provider's home region and the peering accepter side."
  type        = string
  default     = "ap-northeast-1"
}

variable "hub_vpc_id" {
  description = "Tokyo VPC the workers must reach (LiteLLM lives there)."
  type        = string
  default     = "vpc-0a1c81c1592795382"
}

variable "hub_vpc_cidr" {
  description = "CIDR of hub_vpc_id. The only source allowed to reach a worker's :8001."
  type        = string
  default     = "10.0.0.0/16"
}

variable "hub_route_table_ids" {
  # No default on purpose: the id is not in the repo and getting it wrong
  # silently leaves the hub unable to reach 10.<n>/16. Look it up with
  #   aws ec2 describe-route-tables --filters Name=association.subnet-id,Values=subnet-025d9d49653f64e26 \
  #     --query 'RouteTables[].RouteTableId' --output text
  # If that prints nothing the subnet uses the VPC main table: filter on
  # Name=association.main,Values=true instead.
  description = "Route tables in the hub VPC that get a route to every worker VPC (the Tokyo subnet's table, at least)."
  type        = list(string)
}

variable "hub_instance_id" {
  description = "The Tokyo box. Only used to print the instance-profile swap commands (output hub_profile_swap)."
  type        = string
  default     = "i-0e3e65d6d93b01d6a"
}

# ------------------------------------------------------------------ artefacts

variable "artifacts_bucket" {
  description = "S3 bucket with checkpoints/, stack/ tarballs and this state. Workers get read access."
  type        = string
  default     = "vd-glm-artifacts"
}

variable "ecr_account" {
  description = "Account that owns the ECR repositories."
  type        = string
  default     = "732453274469"
}

variable "ecr_region" {
  description = "Home region of the ECR repositories (replication fans them out; the pull grant is region-agnostic)."
  type        = string
  default     = "ap-northeast-1"
}

variable "ecr_repositories" {
  description = "Repository names the worker may pull."
  type        = list(string)
  default     = ["glm53-sm120", "glm53-hopper", "deepseek-v41"]
}

# ----------------------------------------------------------------------- fleet

variable "fleet_tag" {
  description = "Value of the glm-fleet tag on every worker and template. Bump to retire a generation of templates."
  type        = string
  default     = "v1"
}

variable "adopt_hand_made_iam" {
  description = "Import the IAM roles created by ops/iam/create-fleet-iam.sh (imports.tf). True only after that script has run."
  type        = bool
  default     = false
}

variable "worker_instance_profile_name" {
  type    = string
  default = "glm-worker"
}

variable "hunter_instance_profile_name" {
  type    = string
  default = "glm-fleet-hunter"
}

variable "root_volume_gb" {
  # DLAMI is ~100 GB; the checkpoint goes to instance-store NVMe, not here.
  # 200 leaves room for the ECR image (~20 GB) and docker logs.
  description = "Root EBS size (gp3) of a worker."
  type        = number
  default     = 200
}

variable "profiles" {
  # One launch template per entry per region. Key = the glm-profile tag the
  # bootstrap reads to pick its checkpoint, image and vLLM unit.
  # max_spot_price: null = no cap = pay up to on-demand. The hunter enforces
  # the $/h budget itself, so a cap here is only a second safety net.
  description = "Worker profiles: instance type and optional spot price cap (USD/h, string)."
  type = map(object({
    instance_type  = string
    max_spot_price = optional(string)
  }))
  default = {
    "sm120-nvfp4-tp4"         = { instance_type = "g7e.24xlarge" } # 4x RTX PRO 6000, today's production config
    "hopper-fp8-tp8"          = { instance_type = "p5.48xlarge" }  # 8x H100, FP8 checkpoint
    "hopper-deepseek-v41-tp8" = { instance_type = "p5.48xlarge" }  # 8x H100, DeepSeek-V4.1-Flash
  }
}

variable "regions" {
  # cidr_index n gives the worker VPC 10.<n>.0.0/16. Never 0: that is the hub.
  # Distinct per region or the peering routes would collide in the hub table.
  # Shortlist from the plan; the hunter only launches where a template exists,
  # so removing a region here is how you take it out of rotation.
  description = "Regions to build worker infrastructure in, with their 10.<n>/16 index."
  type = map(object({
    cidr_index = number
  }))
  default = {
    "ap-northeast-1" = { cidr_index = 1 } # same region as the hub; still peered (separate VPC)
    "ap-northeast-3" = { cidr_index = 2 }
    "ap-northeast-2" = { cidr_index = 3 }
    "ap-southeast-1" = { cidr_index = 4 }
    "us-west-2"      = { cidr_index = 5 }
    "us-east-1"      = { cidr_index = 6 }
  }

  validation {
    condition = alltrue([
      for r in var.regions : r.cidr_index >= 1 && r.cidr_index <= 255
    ])
    error_message = "cidr_index must be 1..255 (0 is the hub VPC 10.0.0.0/16)."
  }

  validation {
    condition     = length(distinct([for r in var.regions : r.cidr_index])) == length(var.regions)
    error_message = "cidr_index values must be distinct across regions."
  }
}
