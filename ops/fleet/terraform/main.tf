# Root: one region module + one peering module per entry in var.regions,
# and the outputs the hunter reads. IAM is in iam.tf.

locals {
  # Read once here so every region ships byte-identical user-data. Lives next
  # to this tree in ops/fleet/worker/ (see the worker README for what it does).
  worker_user_data = base64encode(file("${path.module}/../worker/bootstrap.sh"))
}

module "region" {
  for_each = var.regions
  source   = "./modules/region"

  region                       = each.key
  cidr_index                   = each.value.cidr_index
  hub_vpc_cidr                 = var.hub_vpc_cidr
  fleet_tag                    = var.fleet_tag
  artifacts_bucket             = var.artifacts_bucket
  worker_instance_profile_name = aws_iam_instance_profile.worker.name
  root_volume_gb               = var.root_volume_gb
  user_data_base64             = local.worker_user_data
  profiles                     = var.profiles
}

module "peering" {
  for_each = var.regions
  source   = "./modules/peering"

  region              = each.key
  vpc_id              = module.region[each.key].vpc_id
  vpc_cidr            = module.region[each.key].vpc_cidr
  route_table_id      = module.region[each.key].route_table_id
  hub_region          = var.hub_region
  hub_vpc_id          = var.hub_vpc_id
  hub_vpc_cidr        = var.hub_vpc_cidr
  hub_route_table_ids = var.hub_route_table_ids
  tags                = { Owner = "reserved", glm-fleet = var.fleet_tag }
}

# ---------------------------------------------------------------- outputs

# The hunter's view of the world:
#   terraform output -json fleet > /opt/llmstack/fleet-infra.json
# region -> { vpc_id, vpc_cidr, sg_id, subnets_by_az, launch_templates{profile -> {id,name}} }
output "fleet" {
  value = {
    for r, m in module.region : r => {
      vpc_id           = m.vpc_id
      vpc_cidr         = m.vpc_cidr
      sg_id            = m.sg_id
      subnets_by_az    = m.subnets_by_az
      launch_templates = m.launch_templates
    }
  }
}

output "peering" {
  description = "region -> peering connection id (for the routing checks in the README)."
  value       = { for r, m in module.peering : r => m.peering_connection_id }
}

output "amis" {
  description = "region -> DLAMI id the templates currently point at."
  value       = { for r, m in module.region : r => m.ami_id }
}

output "worker_role_arn" {
  value = aws_iam_role.worker.arn
}

output "hunter_instance_profile" {
  value = { name = aws_iam_instance_profile.hunter.name, arn = aws_iam_instance_profile.hunter.arn }
}

output "ecr_registry" {
  description = "Registry host the bootstrap logs into (replicated repos keep the same names in other regions)."
  value       = "${var.ecr_account}.dkr.ecr.${var.ecr_region}.amazonaws.com"
}

# Exact commands for the one manual step this stack cannot do itself: the
# hub already has an instance profile association, and a swap must reference
# that association's id. Printed here so the ids are never retyped.
output "hub_profile_swap" {
  # Used to print a hand runbook. That runbook existed in three diverging copies
  # and its rollback reused the pre-swap association id, which the swap retires
  # -- so rolling back failed exactly when a lockout was suspected. The swap is
  # now one script with a preflight, a refusal on lost grants or a profile
  # without SSM, and a rollback that restores a recorded ARN.
  value = <<-EOT
    ops/iam/swap-hub-profile.sh              # preflight only
    ops/iam/swap-hub-profile.sh --apply      # swap ${var.hub_instance_id} to ${aws_iam_instance_profile.hunter.name}, then verify
    ops/iam/swap-hub-profile.sh --rollback   # restore the recorded profile
  EOT
}
