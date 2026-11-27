# Canary: one g7e.24xlarge (ap-northeast-1) + one p5.48xlarge (us-west-1) spot worker

Goal: prove bootstrap, peering (same-region AND cross-region), registration,
drain and dead-worker handling with two hand-launched workers before the
hunter is allowed to spend money. The hunter runs with `budget_usd_per_hour: 0`
(register-only). Placement scores on 2026-09-12 put p5 capacity in us-west-1
(score 5, $23.29/h in us-west-1c) and nowhere near Tokyo; g7e stays in Tokyo.

Owner steps use profile `rs` unless noted. Box steps are run by the operator
over `llm.rs`. Order matters; each step is checkable before the next.

## 1. Bucket + ECR (owner)
```
aws --profile rs --region ap-northeast-1 s3api create-bucket --bucket vd-glm-artifacts \
  --create-bucket-configuration LocationConstraint=ap-northeast-1
aws --profile rs --region ap-northeast-1 s3api put-bucket-versioning --bucket vd-glm-artifacts --versioning-configuration Status=Enabled
aws --profile rs --region ap-northeast-1 s3api put-public-access-block --bucket vd-glm-artifacts \
  --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
for r in glm53-sm120 glm53-hopper; do
  aws --profile rs --region ap-northeast-1 ecr create-repository --repository-name $r --image-tag-mutability IMMUTABLE
done
```
Temporary upload rights for the hub (remove after step 3): attach an inline
policy to the hub's CURRENT role `vd-dataplatform-transform` allowing
`s3:PutObject,s3:ListBucket,s3:GetObject` on the bucket and
`ecr:GetAuthorizationToken` + `ecr:InitiateLayerUpload,UploadLayerPart,CompleteLayerUpload,PutImage,BatchCheckLayerAvailability`
on the two repos. (Alternative: export short-lived keys into the shell that
runs step 2.)

## 2. Artefacts (box, ~25 min: 44+29 GB image push, 191+346 GB checkpoint sync)
```
make -C ops/fleet stack-tarball              # laptop; prints dist/stack-<sha>.tar.gz
scp ops/fleet/dist/stack-<sha>.tar.gz llm.rs:/tmp/
scp ops/fleet/hub/push-artifacts.sh llm.rs:/tmp/
ssh llm.rs 'sudo -n bash /tmp/push-artifacts.sh --stack /tmp/stack-<sha>.tar.gz'
```
Expect: two images in ECR, `checkpoints/{glm-5-3-flash-nvfp4,glm-5-3-flash-fp8}/model.safetensors.index.json`
listed, `stack/latest.tar.gz`, `tools/s5cmd_2.3.0_Linux-64bit.tar.gz`.

## 3. Terraform (owner)
`ops/fleet/terraform/terraform.tfvars` already lists ap-northeast-1 and
us-west-1; fill in `hub_route_table_ids` (lookup command in the file).
```
cd ops/fleet/terraform
terraform init
terraform apply -target=aws_iam_role.worker -target=aws_iam_role.hunter \
  -target='module.region["ap-northeast-1"]'          # IAM + worker VPC/SG/launch templates
terraform apply                                        # us-west-1 VPC/templates + both peerings + routes
terraform output -json fleet > /tmp/fleet-infra.json
terraform output hub_profile_swap                      # prints the profile-swap commands
```
If the IAM roles were already created by hand with `ops/iam/create-fleet-iam.sh`,
set `adopt_hand_made_iam = true` in `terraform.tfvars` first, and read the
importing plan: IAM must show only "will be imported".

Then the profile swap on the hub instance: `ops/iam/swap-hub-profile.sh`
(preflight), then `--apply`. It refuses while `vd-dataplatform-transform`
carries grants the new role lacks; mirror them as separate managed policies.
Detach the temporary upload policy from step 1.

Check from the hub after the swap: `aws sts get-caller-identity` shows
`glm-fleet-hunter`; `aws ec2 describe-launch-templates --region ap-northeast-1`
lists `glm-worker-sm120-nvfp4-tp4` and `glm-worker-hopper-fp8-tp8`, and the
same command with `--region us-west-1` lists the hopper template there.

## 4. Hub install (operator; --apply recreates LiteLLM: pick a quiet minute)
```
FLEET_INFRA=/tmp/fleet-infra.json ops/fleet/hub/install-hub.sh          # stage + diff + hunter dry-run
FLEET_INFRA=/tmp/fleet-infra.json ops/fleet/hub/install-hub.sh --apply  # configs, litellm/prometheus recreate, hunter
```
Checks: LiteLLM liveliness 200, `tcp_syn_retries` = 2 inside the container,
team endpoint 200, `GET /model/info` still lists `glm-primary` and
`glm-primary-fast`, `journalctl -u spot-hunter` shows a tick with 0 workers.

**And the live worker must survive that tick.** Since 2026-09-23 the production
p5 is registered in LiteLLM under its instance id (`i-0243e2350f50a670a`,
us-east-2), and the YAML entry is `blocked: true`, so it is the ONLY routable
deployment. It is outside the hunter's inventory (us-east-2 is not in its region
list, and it has no `glm-fleet` tag). The hunter now deletes a deployment only
when it can confirm the instance is gone, and logs `reconcile: NOT deleting ...`
instead. Check both after the first tick:
```
journalctl -u spot-hunter --since -10min | grep "NOT deleting"
curl -s localhost:4000/model/info -H "Authorization: Bearer $LITELLM_MASTER_KEY" \
  | python3 -c 'import json,sys; print([m["model_info"]["id"] for m in json.load(sys.stdin)["data"] if not m["model_info"].get("blocked")])'
```
If the instance id is missing from the second list, `systemctl stop spot-hunter`
and re-register it before anything else.

## 5. Launch the two workers (owner)
AZ names for the scored AZ ids (ids are global, names are per account):
```
aws --profile rs --region us-west-1 ec2 describe-availability-zones --query 'AvailabilityZones[].[ZoneId,ZoneName]' --output table
aws --profile rs --region ap-northeast-1 ec2 describe-availability-zones --query 'AvailabilityZones[].[ZoneId,ZoneName]' --output table
```
`fleet-infra.json` maps AZ name → subnet id per region. Then:
```
# g7e in Tokyo (1c scored fine and was $13/h)
aws --profile rs --region ap-northeast-1 ec2 run-instances \
  --launch-template LaunchTemplateName=glm-worker-sm120-nvfp4-tp4 --subnet-id <subnet of ap-northeast-1c> \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=glm-launched-by,Value=canary}]'
# p5 in us-west-1 (usw1-az3 -> us-west-1c, score 5, $23.29/h)
aws --profile rs --region us-west-1 ec2 run-instances \
  --launch-template LaunchTemplateName=glm-worker-hopper-fp8-tp8 --subnet-id <subnet of us-west-1c> \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=glm-launched-by,Value=canary}]'
```
Watch both regions until `glm-state=ready`:
```
for r in ap-northeast-1 us-west-1; do aws --profile rs --region $r ec2 describe-instances \
  --filters Name=tag:glm-role,Values=worker \
  --query 'Reservations[].Instances[].[InstanceId,State.Name,PrivateIpAddress,Tags[?Key==`glm-state`].Value|[0]]' --output table; done
```
g7e ≈ 12 min. The p5 pulls the 29 GB image and the 306 GB FP8 checkpoint
**cross-region from the Tokyo bucket/registry** (bootstrap falls back to the
home-region ECR when the region has no replica): budget ≈ 20-30 min and ~$7 of
transfer per cold boot. If the p5 proves out, add us-west-1 to the S3 CRR and
ECR replication rules so re-boots after interruptions are in-region.
`failed:<step>` means bootstrap died — SSM into the worker (`AWS_REGION` of
the worker in the ProxyCommand) and read `/var/log/worker-bootstrap.log`.

## 6. Verify (operator)
- Hub → worker over peering: `curl http://<ip>:8001/health` 200 for both
  (the us-west-1 one proves the cross-region path; expect ~110 ms).
- Hunter tick registers 4 deployments (`<id>`, `<id>-fast` ×2): `GET /model/info`.
- Grafana: `box` variable lists primary + both ids; Requests/s by deployment
  shows traffic on all three boxes within a few minutes of team use.
- p5 first-boot numbers: on the worker `ab-measure.sh` + `prefill.py` (from the
  stack tarball) against `127.0.0.1:8001`; record in `ops/box/nvfp4-test/README.md`
  style. Then pin `--kv-cache-memory` in `profiles/hopper-fp8-tp8.env`.
- Drain test on the g7e worker: `touch /run/llm/drain` during a long
  streaming request through the hub → stream completes, the next pinned
  request retries on another box invisibly, hunter blocks the deployment
  within one tick; `rm` → unblocked.
- Dead-worker test: `aws ec2 stop-instances` on the g7e worker → one request
  stalls ≈14 s then succeeds elsewhere; hunter deletes the deployment; start
  → bootstrap re-runs (NVMe is wiped), `ready`, re-registered.
- Real interruption (optional): FIS `aws:ec2:send-spot-instance-interruptions`.

## 7. Sign-off → widen
Set `budget_usd_per_hour` and `max_workers` in `/opt/llmstack/fleet.yaml`,
`systemctl restart spot-hunter`; add regions in `terraform.tfvars` and
re-export `fleet-infra.json`. The canary workers stay (persistent spot).
