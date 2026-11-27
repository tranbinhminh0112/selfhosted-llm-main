# Worker move: us-west-1 -> us-east-2, 2026-09-21

## Why

us-west-1 ran out of p5.48xlarge capacity over the weekend; Monday's 08:45
start found nothing and the team had no model from Friday 10:45 UTC.

Placement scores that morning (one `get-spot-placement-scores` call, all three
regions, target capacity 1, single-AZ):

    us-east-2       use2-az1    9      <- chosen
    us-east-2       use2-az2    7
    us-east-2       use2-az3    5
    ap-northeast-1  apne1-az1   4
    ap-northeast-1  apne1-az4   3
    us-west-1       usw1-az3    1      <- confirms the failure

Spot at the same moment: us-east-2c $20.2349, ap-northeast-1a $22.6129,
us-west-1c $22.5729. On-demand is $98.32.

**Tokyo lost despite needing no infra at all and being 110 ms closer.** A score
of 3-4 is the band us-west-1 was in before it went dry (it scored 5 on 09-12),
and this box STOPS EVERY NIGHT -- a stopped spot instance reserves nothing, so
every 08:45 start re-enters the capacity race. Score 9 is what keeps the daily
stop/start viable, and that pattern is worth ~$10K/month against running 24/7.
Price was the smaller argument: $2.38/h, ~$515/month.

## What exists now

    peering          pcx-099a2097046c70f7f   (tagged hub-tokyo-to-worker-useast2)
    retired peering  pcx-0eb5ac7cea46ab3f6   (tagged RETIRED-...-uswest1)
    us-east-2 VPC    vpc-02ca038a01831ea19   172.31.0.0/16  (DEFAULT vpc)
    us-east-2 rtb    rtb-08db38354f7454e82   10.0.0.0/16  -> pcx-099a...
    tokyo rtb        rtb-09e1090968daa1247   172.31.0.0/16 -> pcx-099a...
    security group   sg-0eff75b249efd3e37    8001 from 10.0.0.0/16, no ssh
    subnet (az1)     subnet-0a4ca82638881898f  us-east-2a
    source AMI       ami-0f6dbb1531590a1d5   (us-west-1, from i-001b8f861b5eb67a7)

## The trap in this move

**Both default VPCs are 172.31.0.0/16.** One route table cannot hold two routes
for the same prefix, so Tokyo's route had to be REPLACED, not added -- and the
two peerings are indistinguishable in a listing because they connect identical
CIDRs. Hence the Name tags: pick the wrong one and traffic goes to a dead
region while every command reports success.

## Why an AMI instead of bootstrap.sh

Two days of hand-applied state lives only on the stopped instance's EBS root:
the `vllm-glm-worker@` unit (the repo's rename to `vllm-worker@` never
shipped), `/opt/llmstack/profiles/*.env`, the Mooncake store patch,
`mooncake.json`, `restore-engine.sh/.service`, the spot watcher, the `/run/glm`
gate, and the `mooncake_master` / `glm_worker_nginx` containers. `bootstrap.sh`
is meant to rebuild all of it and HAS NEVER RUN for this profile -- the profile
says its first boot is a watched one. A morning with no model is the wrong time
to find out what it gets wrong.

The AMI also carries `dsv41:flash-0909` in /var/lib/docker, so ECR is not on the
critical path: no repo to create in us-east-2, no `buildx imagetools` push.

NVMe is instance store and is wiped regardless; `restore-engine` re-pulls the
476 GB checkpoint from HuggingFace (measured 208 s on 2026-09-18).
