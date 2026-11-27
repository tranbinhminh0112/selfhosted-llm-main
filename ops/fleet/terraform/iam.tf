# IAM is global; the provider's home region (hub) is where the calls go.
#
# Two roles, deliberately separate:
#   glm-worker        on every spot worker. Read artefacts, pull images, tag
#                     itself (glm-state=ready), SSM for admin shells. No EC2
#                     control of anything.
#   glm-fleet-hunter  on the hub. Launch/stop/terminate workers, and only
#                     instances tagged glm-role=worker. Replaces the hub's
#                     vd-dataplatform-transform profile, so it also carries SSM
#                     + CloudWatch -- see README "Swap the hub instance profile".
#
# POLICY DOCUMENTS LIVE IN policies/, NOT HERE. The same templates are rendered
# by ops/iam/render-fleet-iam.py for creating the roles by hand, and the
# rendered copies are committed under ops/iam/fleet/. One source, two
# consumers, so a hand-made role and this file cannot drift. imports.tf adopts
# the hand-made roles, and `terraform plan` showing no IAM diff afterwards is
# the proof that they match.

data "aws_caller_identity" "this" {}

locals {
  account_id = data.aws_caller_identity.this.account_id

  ec2_trust = file("${path.module}/policies/ec2-trust.json")

  # Everything the policy templates interpolate. ops/iam/render-fleet-iam.py
  # computes the SAME values from the variables.tf defaults -- keep them paired.
  worker_policy_vars = {
    account_id         = local.account_id
    artifacts_bucket   = var.artifacts_bucket
    ecr_repo_arns_json = jsonencode([for r in var.ecr_repositories : "arn:aws:ecr:*:${var.ecr_account}:repository/${r}"])
  }

  common_tags = {
    Owner     = "reserved"
    glm-fleet = var.fleet_tag
  }
}

# ----------------------------------------------------------------- worker

resource "aws_iam_role" "worker" {
  name               = "glm-worker"
  description        = "Spot LLM worker: S3 artefacts read, ECR pull, tag self, SSM"
  assume_role_policy = local.ec2_trust
  tags               = merge(local.common_tags, { glm-role = "worker" })
}

resource "aws_iam_role_policy" "worker" {
  name   = "glm-worker"
  role   = aws_iam_role.worker.id
  policy = templatefile("${path.module}/policies/worker.json.tftpl", local.worker_policy_vars)
}

resource "aws_iam_role_policy_attachment" "worker_ssm" {
  role       = aws_iam_role.worker.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

resource "aws_iam_instance_profile" "worker" {
  name = var.worker_instance_profile_name
  role = aws_iam_role.worker.name
  tags = local.common_tags
}

# ----------------------------------------------------------------- hunter

resource "aws_iam_role" "hunter" {
  name               = "glm-fleet-hunter"
  description        = "LLM hub: launch/stop/terminate spot workers (tag-scoped); SSM + CloudWatch"
  assume_role_policy = local.ec2_trust
  tags               = merge(local.common_tags, { glm-role = "hunter" })
}

resource "aws_iam_role_policy" "hunter" {
  name = "glm-fleet-hunter"
  role = aws_iam_role.hunter.id
  policy = templatefile("${path.module}/policies/hunter.json.tftpl", {
    account_id      = local.account_id
    fleet_tag       = var.fleet_tag
    worker_role_arn = aws_iam_role.worker.arn
  })
}

# What vd-dataplatform-transform gives the box today, as far as this stack
# needs: Session Manager and the CloudWatch agent. Anything else attached to
# that role must be mirrored by hand (README).
resource "aws_iam_role_policy_attachment" "hunter_managed" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore",
    "arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy",
  ])
  role       = aws_iam_role.hunter.name
  policy_arn = each.key
}

resource "aws_iam_instance_profile" "hunter" {
  name = var.hunter_instance_profile_name
  role = aws_iam_role.hunter.name
  tags = local.common_tags
}
