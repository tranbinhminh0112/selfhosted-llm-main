terraform {
  # use_lockfile (S3-native state locking, no DynamoDB table) needs >= 1.10.
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source = "hashicorp/aws"
      # >= 6.0 for the per-resource `region` argument: it is what lets one
      # provider serve every region and the region list be a plain variable
      # (see providers.tf). 5.x would need one provider alias per region.
      version = ">= 6.0"
    }
  }

  # State holds IDs only (VPCs, subnets, template ids, role ARNs) -- nothing
  # secret. The bucket must exist before `terraform init`; Terraform cannot
  # create the bucket its own state lives in. Bucket versioning doubles as
  # state history.
  backend "s3" {
    bucket       = "vd-glm-artifacts"
    key          = "tfstate/fleet.tfstate"
    region       = "ap-northeast-1"
    use_lockfile = true
  }
}
