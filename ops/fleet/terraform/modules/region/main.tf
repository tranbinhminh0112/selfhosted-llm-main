# One worker VPC per region: public subnet per AZ, IGW egress, S3 gateway
# endpoint, one SG, one launch template per profile. No NAT gateway: a worker
# pulls a 300+ GB checkpoint on every boot and NAT would bill ~$0.045/GB for
# it; the S3 gateway endpoint makes in-region S3 traffic free, and the SG (not
# the subnet type) is what keeps the workers unreachable from the internet.

locals {
  vpc_cidr = "10.${var.cidr_index}.0.0/16"

  az_letters = ["a", "b", "c", "d", "e", "f", "g", "h"]

  common_tags = {
    Owner     = "reserved" # dp/dm/be roles scope SSM access by this tag; keep it off the team's roles
    glm-role  = "worker"
    glm-fleet = var.fleet_tag
  }
}

# Local Zones / Wavelength show up as AZs of the parent region; opt-in-not-required
# keeps only the real ones (they are also where g7e/p5 exist).
data "aws_availability_zones" "this" {
  region = var.region
  state  = "available"
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

# ---------------------------------------------------------------------- VPC

resource "aws_vpc" "this" {
  region               = var.region
  cidr_block           = local.vpc_cidr
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = merge(local.common_tags, { Name = "glm-worker-${var.region}" })
}

resource "aws_internet_gateway" "this" {
  region = var.region
  vpc_id = aws_vpc.this.id
  tags   = merge(local.common_tags, { Name = "glm-worker-${var.region}" })
}

# /20 per AZ (4096 addresses each, 16 possible) -- far more than a fleet of a
# few workers needs, but keeps the maths obvious: a = 10.n.0/20, b = 10.n.16/20,
# ... The index comes from the AZ letter, not the position in the AZ list, so
# an AZ AWS enables later cannot shift (= force-replace) the existing subnets.
resource "aws_subnet" "az" {
  for_each = toset(data.aws_availability_zones.this.names)

  region            = var.region
  vpc_id            = aws_vpc.this.id
  availability_zone = each.key
  cidr_block        = cidrsubnet(local.vpc_cidr, 4, index(local.az_letters, substr(each.key, -1, 1)))
  # Public IP at launch is what gives the worker its egress through the IGW
  # (ECR, SSM, cross-region S3). The hunter passes --subnet-id, nothing else.
  map_public_ip_on_launch = true
  tags                    = merge(local.common_tags, { Name = "glm-worker-${each.key}" })
}

resource "aws_route_table" "this" {
  region = var.region
  vpc_id = aws_vpc.this.id
  tags   = merge(local.common_tags, { Name = "glm-worker-${var.region}" })
}

resource "aws_route" "default" {
  region                 = var.region
  route_table_id         = aws_route_table.this.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "az" {
  for_each = aws_subnet.az

  region         = var.region
  subnet_id      = each.value.id
  route_table_id = aws_route_table.this.id
}

# Free. Adds prefix-list routes for S3 to the table above, so the checkpoint
# pull never leaves the AWS network and is not billed as IGW/public-IP egress.
resource "aws_vpc_endpoint" "s3" {
  region            = var.region
  vpc_id            = aws_vpc.this.id
  service_name      = "com.amazonaws.${var.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = [aws_route_table.this.id]
  tags              = merge(local.common_tags, { Name = "glm-worker-s3-${var.region}" })
}

# ----------------------------------------------------------------------- SG

resource "aws_security_group" "worker" {
  region      = var.region
  name        = "glm-worker"
  description = "GLM spot worker: vLLM :8001 from the hub VPC only; no SSH (SSM)"
  vpc_id      = aws_vpc.this.id
  tags        = merge(local.common_tags, { Name = "glm-worker" })
}

resource "aws_vpc_security_group_ingress_rule" "vllm_from_hub" {
  region            = var.region
  security_group_id = aws_security_group.worker.id
  description       = "LiteLLM + Prometheus on the Tokyo box, over peering"
  cidr_ipv4         = var.hub_vpc_cidr
  ip_protocol       = "tcp"
  from_port         = 8001
  to_port           = 8001
  tags              = local.common_tags
}

resource "aws_vpc_security_group_egress_rule" "all" {
  region            = var.region
  security_group_id = aws_security_group.worker.id
  description       = "S3, ECR, SSM, apt"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
  tags              = local.common_tags
}

# ---------------------------------------------------------------- templates

# Latest DLAMI "base" (driver + docker + nvidia-container-toolkit, no
# framework) for Ubuntu 24.04, resolved per region at apply time. A re-apply
# moves the template to the newest AMI; existing workers keep theirs (stop/
# start preserves the root volume), only fresh launches get the new one.
data "aws_ssm_parameter" "dlami" {
  region = var.region
  name   = "/aws/service/deeplearning/ami/x86_64/base-oss-nvidia-driver-gpu-ubuntu-24.04/latest/ami-id"
}

# Only for root_device_name: hardcoding /dev/sda1 would silently create a
# second, unused 200 GB volume if the AMI's root device were named otherwise.
data "aws_ami" "dlami" {
  region = var.region
  filter {
    name   = "image-id"
    values = [data.aws_ssm_parameter.dlami.value]
  }
}

resource "aws_launch_template" "worker" {
  for_each = var.profiles

  region      = var.region
  name        = "glm-worker-${each.key}"
  description = "GLM spot worker, profile ${each.key} (${each.value.instance_type}), fleet ${var.fleet_tag}"
  # The hunter launches "$Latest"; without this a template edit would leave
  # it on the old default version.
  update_default_version = true

  image_id      = data.aws_ami.dlami.id
  instance_type = each.value.instance_type
  user_data     = var.user_data_base64
  # Top-level SG list, no network_interfaces block: a network_interfaces
  # block would pin subnet/AZ here, and the AZ is the hunter's decision.
  vpc_security_group_ids = [aws_security_group.worker.id]

  iam_instance_profile {
    name = var.worker_instance_profile_name
  }

  # persistent + stop = same instance id, private IP and root volume across an
  # interruption; LiteLLM's deployment entry stays valid, the hunter just
  # re-registers it when it is back. NVMe (checkpoint) is lost either way.
  instance_market_options {
    market_type = "spot"
    spot_options {
      spot_instance_type             = "persistent"
      instance_interruption_behavior = "stop"
      max_price                      = each.value.max_spot_price
    }
  }

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required" # IMDSv2 only
    # bootstrap reads its tags from /latest/meta-data/tags/instance -- no
    # DescribeTags call, works before IAM/network are fully up.
    instance_metadata_tags = "enabled"
  }

  block_device_mappings {
    device_name = data.aws_ami.dlami.root_device_name
    ebs {
      volume_size           = var.root_volume_gb
      volume_type           = "gp3"
      delete_on_termination = true
    }
  }

  dynamic "tag_specifications" {
    for_each = toset(["instance", "volume", "spot-instances-request"])
    content {
      resource_type = tag_specifications.key
      tags = merge(local.common_tags, {
        Name                 = "glm-worker-${each.key}"
        glm-profile          = each.key
        glm-artifacts-bucket = var.artifacts_bucket
      })
    }
  }

  tags = merge(local.common_tags, { Name = "glm-worker-${each.key}", glm-profile = each.key })
}
