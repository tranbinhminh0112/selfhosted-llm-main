# One provider, many regions.
#
# Every regional resource in modules/region and modules/peering sets
# `region = var.region` explicitly (AWS provider >= 6 supports this on all
# regional resources and data sources). That is what makes `var.regions` a
# plain map with `for_each` instead of one provider alias + one module block
# per region: adding a region is one line in variables.tf (or a -var), not a
# code change. The provider's own region is the hub's; global resources
# (iam.tf) and hub-side resources (the accepter, hub routes) use it directly.
provider "aws" {
  region = var.hub_region
}
