# Adopt the IAM roles created by hand with ops/iam/create-fleet-iam.sh.
#
# OFF BY DEFAULT. An import block for an object that does not exist aborts the
# whole plan ("Cannot import non-existent remote object"), so unconditional
# imports broke every documented plan and apply on an account where nobody had
# run the hand path -- including a re-apply after `terraform destroy`, which
# deletes the roles these would import. Set
#
#     adopt_hand_made_iam = true      # in terraform.tfvars
#
# ONLY after create-fleet-iam.sh has run. Terraform then takes ownership of the
# existing roles instead of failing with EntityAlreadyExists. Set it back to
# false once they are in state; the blocks are inert after the first import.
#
# READ THE IMPORTING PLAN, not the one after it. It must list only "will be
# imported" for these resources. A "~ update in-place" next to an import means
# the role differs from iam.tf -- a console edit, or a grant someone put inside
# the inline policy. The plan run AFTER the apply is clean by construction, so
# it can never tell you that. (Extra grants belong in separate managed policies:
# both this module and the hand path overwrite the inline policy.)

locals {
  adopt = var.adopt_hand_made_iam ? toset(["adopt"]) : toset([])
}

# ---- worker
import {
  for_each = local.adopt
  to       = aws_iam_role.worker
  id       = "glm-worker"
}
import {
  for_each = local.adopt
  to       = aws_iam_role_policy.worker
  id       = "glm-worker:glm-worker"
}
import {
  for_each = local.adopt
  to       = aws_iam_role_policy_attachment.worker_ssm
  id       = "glm-worker/arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}
import {
  for_each = local.adopt
  to       = aws_iam_instance_profile.worker
  id       = "glm-worker"
}

# ---- hunter
import {
  for_each = local.adopt
  to       = aws_iam_role.hunter
  id       = "glm-fleet-hunter"
}
import {
  for_each = local.adopt
  to       = aws_iam_role_policy.hunter
  id       = "glm-fleet-hunter:glm-fleet-hunter"
}
import {
  for_each = local.adopt
  to       = aws_iam_role_policy_attachment.hunter_managed["arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"]
  id       = "glm-fleet-hunter/arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}
import {
  for_each = local.adopt
  to       = aws_iam_role_policy_attachment.hunter_managed["arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"]
  id       = "glm-fleet-hunter/arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy"
}
import {
  for_each = local.adopt
  to       = aws_iam_instance_profile.hunter
  id       = "glm-fleet-hunter"
}
