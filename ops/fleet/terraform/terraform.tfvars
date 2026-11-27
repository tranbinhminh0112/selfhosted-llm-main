# CANARY (2026-09-12): one g7e spot worker in ap-northeast-1 and one p5 spot
# worker in us-west-1, launched by hand from the launch templates; the hunter
# runs with budget 0 (register/deregister only). Widen when signed off.
#
# Why us-west-1 for the p5: placement scores on 2026-09-12 were 5 (usw1-az3),
# 4 (use2-az1) and 1 everywhere else -- Tokyo not even in the top 10 -- and the
# us-west-1c spot price was $23.29/h for 8x H100. p5e (H200) scored 1 in every
# region. Cross-region peering is exactly what the module is for; the
# Tokyo<->California RTT (~110 ms) is noise next to a 20 s TTFT.

# Route table of the Tokyo subnet subnet-025d9d49653f64e26. Look it up with:
#   aws --profile rs --region ap-northeast-1 ec2 describe-route-tables \
#     --filters Name=association.subnet-id,Values=subnet-025d9d49653f64e26 \
#     --query 'RouteTables[].RouteTableId' --output text
# (if empty, the subnet uses the VPC main table:
#   --filters Name=vpc-id,Values=vpc-0a1c81c1592795382 Name=association.main,Values=true)
hub_route_table_ids = ["rtb-CHANGEME"]

regions = {
  "ap-northeast-1" = { cidr_index = 1 }
  "us-west-1"      = { cidr_index = 2 }
}

# Spot caps: g7e at the on-demand rate; p5 at $28 = ~20% over the $23.29
# observed in us-west-1c (a persistent request at the cap simply waits when
# the price spikes; the hunter's budget is the real limiter).
# NOTE: a launch template per profile is free, but the HUNTER keys its `types`
# map by INSTANCE TYPE, so p5.48xlarge resolves to exactly ONE profile at a
# time -- GLM FP8 or DeepSeek-V4.1, not both. Pick in fleet.yaml. Running both
# models concurrently needs either a second instance type or a hunter change
# (types keyed by profile, with the instance type as a field).
profiles = {
  "sm120-nvfp4-tp4"         = { instance_type = "g7e.24xlarge", max_spot_price = "16.6" }
  "hopper-fp8-tp8"          = { instance_type = "p5.48xlarge", max_spot_price = "28" }
  "hopper-deepseek-v41-tp8" = { instance_type = "p5.48xlarge", max_spot_price = "28" }
}
