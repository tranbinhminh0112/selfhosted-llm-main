# Fleet infrastructure — worker VPCs, peering, launch templates, IAM

Terraform for work item 2 of the spot-fleet plan. Written here, **applied by
the owner** (the box roles have no EC2/IAM rights, and there are no
credentials in this repo). State goes to `s3://vd-glm-artifacts/tfstate/`
and contains resource ids only.

What one `apply` produces, per region in `var.regions`:

| Thing | Why it is shaped this way |
|---|---|
| VPC `10.<n>.0.0/16`, one **public** /20 per AZ, IGW default route | Workers need egress (ECR, SSM, cross-region S3). Public subnet + IGW instead of NAT because a worker pulls ~300 GB per boot and NAT bills that per GB. No inbound reaches them: see the SG. |
| S3 gateway endpoint | Free; in-region S3 traffic stays off the IGW/public-IP meter. |
| SG `glm-worker` | Inbound TCP 8001 from `10.0.0.0/16` (the hub VPC) only, over peering. No SSH — admin access is SSM. Egress all. |
| Launch template `glm-worker-<profile>` per profile | Latest Ubuntu 24.04 DLAMI base (SSM parameter, per region), spot **persistent + stop**, IMDSv2, instance tags readable from IMDS, 200 GB gp3 root, `glm-worker` instance profile, user-data = `../worker/bootstrap.sh`. **No subnet**: the hunter passes `--subnet-id` for the AZ it chose. |
| Peering to the hub VPC + a route each way | Requester in the region, accepter in Tokyo. The ap-northeast-1 worker VPC is peered the same way, just without `peer_region`. |

Plus, once (global): roles/instance profiles `glm-worker` and
`glm-fleet-hunter` (`iam.tf`). The policy documents live in `policies/`, and
`policies/README.md` explains each grant by `Sid`.

Regions are a plain map because every regional resource sets `region =`
explicitly (AWS provider >= 6). There are no per-region provider aliases to
maintain.

## Before the first apply

1. `s3://vd-glm-artifacts` exists, versioned (work item 0). Terraform cannot
   create the bucket its own state lives in.
2. `ops/fleet/worker/bootstrap.sh` exists — the templates embed it.
3. `cp terraform.tfvars.example terraform.tfvars` and fill in
   `hub_route_table_ids` (lookup command in `variables.tf`).
4. Credentials with EC2 + IAM + S3 rights. The commands below use
   `--profile rs` / `AWS_PROFILE=rs` because that is the owner's admin-side
   profile in this repo; if `rs` turns out to be the SSH-only Roles Anywhere
   role, use whichever profile `access/ADMIN-RUNBOOK.md` step 1 was run with.

## Two ways to create the IAM roles

- **Terraform** (the apply order below creates them), or
- **by hand**, when Terraform cannot run yet (for example the state bucket does
  not exist): `ops/iam/create-fleet-iam.sh`. It renders the same `policies/`
  files and uses the exact names, descriptions and tags `iam.tf` declares. When
  Terraform later runs, set `adopt_hand_made_iam = true` in `terraform.tfvars`
  so `imports.tf` adopts the roles instead of failing with EntityAlreadyExists.
  Leave it `false` on an account where the hand path never ran: an import of a
  missing object aborts the whole plan.

  Read the **importing** plan: it must show only "will be imported" for IAM. An
  "~ update in-place" next to an import means a role differs from `iam.tf`.

## Apply order

```bash
cd ops/fleet/terraform
export AWS_PROFILE=rs
terraform init
terraform fmt -check -recursive && terraform validate

# Step 1 of the rollout: IAM + the ap-northeast-1 worker VPC/templates only.
# (Targets pull in their dependencies, so the roles come with the profiles.)
terraform apply \
  -target=aws_iam_instance_profile.worker \
  -target=aws_iam_instance_profile.hunter \
  -target='module.region["ap-northeast-1"]'

# then the peering + hub routes for it
terraform apply -target='module.peering["ap-northeast-1"]'

# Later rollout steps: everything in var.regions (no -target).
terraform apply

# Hand the result to the hunter (on the hub, /opt/llmstack/fleet-infra.json)
terraform output -json fleet > fleet-infra.json
scp fleet-infra.json llm.rs:/tmp/ && ssh llm.rs 'sudo install -m 0644 /tmp/fleet-infra.json /opt/llmstack/fleet-infra.json'
```

Why IAM first: the launch templates reference the `glm-worker` instance
profile by name, and IAM propagation is eventually consistent — a template
created in the same second as the profile is fine, but a `run-instances` a
few seconds later can still fail with "invalid IAM instance profile". Applying
IAM in its own step, then the region, sidesteps that on the first run.

## Swap the hub instance profile

The hunter runs on the hub under `glm-fleet-hunter`. The hub currently uses
`vd-dataplatform-transform`, which gives it Session Manager and CloudWatch
today. **The team's tunnel is an SSM session to the hub**, so a bad swap locks
everyone out. Use the script; do not type the calls by hand:

```bash
ops/iam/swap-hub-profile.sh              # preflight: what changes, what would be lost
ops/iam/swap-hub-profile.sh --apply      # swap, then verify through a NEW SSM session
ops/iam/swap-hub-profile.sh --rollback   # restore the profile --apply recorded
```

`--apply` refuses when the new profile is empty or lacks
`AmazonSSMManagedInstanceCore`, and when the old role carries grants the new
one lacks. Mirror those as **separate** managed policies (both the hand path and
this module overwrite the inline policy), or pass `FORCE=1` once you have. It
records the old profile ARN before swapping. `--rollback` looks up the
**current** association: the swap retires the old association id, which is why
the earlier "run the same command with the old name" rollback could not work.
No reboot. The SSM agent re-reads credentials when its cached ones expire, so
keep the rollback state until a session opened an hour later also succeeds.

**Once the hub has EC2 rights, two things start acting that could not before:**

- `worker-watchdog.sh` can read the worker's stop reason. It treats a person's
  stop as expected only if it happened after today's working window opened, so
  last night's planned stop does not silence a failed morning start.
- `spot-hunter`, if installed, reconciles LiteLLM. It now deletes a deployment
  only when the instance behind it is confirmed gone; a live worker outside its
  inventory (another region, no `glm-fleet` tag) keeps its deployment.

## Adding or removing a region

Add a line to `var.regions` (in `terraform.tfvars` or `variables.tf`) with an
unused `cidr_index` (1..255, distinct; 0 is the hub), then `terraform apply`.
That is the whole change: VPC, subnets, templates and peering all key off the
map. The hunter only launches where `fleet-infra.json` lists a template, so
re-export the output afterwards.

Pick candidates from where the instance types actually exist:

```bash
for r in $(aws ec2 describe-regions --query 'Regions[].RegionName' --output text); do
  aws ec2 describe-instance-type-offerings --region $r --location-type availability-zone \
    --filters Name=instance-type,Values=g7e.24xlarge,p5.48xlarge \
    --query 'InstanceTypeOfferings[].[InstanceType,Location]' --output text | sed "s/^/$r /"
done
```

Removing a region from the map destroys its VPC on the next apply. Terraform
will refuse while workers are still running in it (instances hold the subnet)
— stop/terminate them first, and cancel their persistent spot requests, or
the requests re-launch into a subnet that is about to disappear.

## How the hunter consumes this

`terraform output -json fleet` is exactly the map the hunter needs:

```json
{ "ap-northeast-1": { "vpc_id": "vpc-…", "vpc_cidr": "10.1.0.0/16", "sg_id": "sg-…",
    "subnets_by_az": { "ap-northeast-1a": "subnet-…", "ap-northeast-1c": "subnet-…" },
    "launch_templates": { "sm120-nvfp4-tp4": { "id": "lt-…", "name": "glm-worker-sm120-nvfp4-tp4" },
                          "hopper-fp8-tp8":  { "id": "lt-…", "name": "glm-worker-hopper-fp8-tp8" } } }, … }
```

A launch is then one call, AZ chosen by placement score and price:

```bash
aws ec2 run-instances --region ap-northeast-1 \
  --launch-template LaunchTemplateId=lt-…,Version='$Latest' \
  --subnet-id subnet-… \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=glm-launched-by,Value=hunter}]'
```

Everything else (tags, SG, profile, spot options, user-data) is in the
template, and the hunter's IAM grant only lets it launch from templates tagged
`glm-fleet=<fleet_tag>` with `glm-role=worker` on the resulting instance.

## Checking a region by hand

```bash
terraform output -json peering            # region -> pcx-…
aws ec2 describe-vpc-peering-connections --region ap-northeast-3 --vpc-peering-connection-ids pcx-… \
  --query 'VpcPeeringConnections[0].Status.Code'          # active
aws ec2 describe-route-tables --region ap-northeast-1 --route-table-ids rtb-… \
  --query 'RouteTables[0].Routes[?DestinationCidrBlock==`10.2.0.0/16`]'   # the hub-side route, state active
ssh llm.rs 'curl -s -m 3 http://10.2.x.y:8001/health'     # once a worker is up
```

If `/health` times out from the hub but works from the worker itself, check
in this order: the hub route table id in `terraform.tfvars` is the one the
Tokyo **subnet** actually uses (main table vs explicit association); the
worker's SG rule (8001 from 10.0.0.0/16); the worker nginx binds
`<private-ip>:8001`, not `127.0.0.1`.

## Cost notes

With no worker running this stack costs nothing: VPCs, subnets, IGWs, gateway
endpoints, peering connections, templates and roles are all free to hold.

* **Public IPv4**: $0.005/h per address, only while a worker is up.
* **Peering data transfer**: same-AZ free, cross-AZ within a region
  $0.01/GB each way, **cross-region billed as inter-region transfer**
  (~$0.02–0.09/GB each way depending on the pair). What crosses it: request/response bodies (tiny), `/metrics` scrapes
  (~100 KB every 15 s ≈ 0.6 GB/day per worker), and nothing else — the
  checkpoint pull is S3 → worker, not through the hub.
* **IGW / public egress**: free inbound; outbound from the worker is
  negligible (ECR/S3 pulls are inbound). Cross-region S3 reads are billed by
  S3 (~$4–6 per launch, plan item 0), independent of this stack.
* **No NAT gateway** (would add ~$0.045/GB on the 300+ GB checkpoint pull plus
  $0.045/h per AZ). Not created on purpose.
* **VPC endpoints**: only the gateway type (free). No interface endpoints for
  SSM/ECR (~$7/month each per AZ) — the public path works for these and the
  fleet is idle most of the time.
* Instances themselves: the hunter's budget, not Terraform's.

## Destroy

`terraform destroy` removes VPCs, peering, templates and both roles. It fails
while any worker is running; that is the intended guard. The state file and
the bucket stay. Set `adopt_hand_made_iam = false` before the next apply: the
roles it would import no longer exist.
