# Fleet IAM policy documents

JSON cannot carry comments, so the reason for each grant lives here, keyed by
`Sid`. When you change a statement, change its entry.

These files are the single source for both consumers:

- `../iam.tf` reads them with `templatefile()` (the `.tftpl` files) and `file()`
  (`ec2-trust.json`).
- `ops/iam/render-fleet-iam.py` renders the same files, with values read from
  `../variables.tf` and `../terraform.tfvars`, into `ops/iam/fleet/*.json` for
  creating the roles by hand. `--check` fails when the committed copies are stale.

Placeholders are `${name}` only. That is the one syntax both Terraform's
`templatefile()` and Python's `string.Template` understand. Do not add `%{ }`
directives; the renderer cannot evaluate them. `ec2-trust.json` is not a
template, so neither consumer substitutes anything in it.

## `worker.json.tftpl` — `glm-worker`, on every spot worker

No EC2 control of anything.

| Sid | Why |
|---|---|
| `ArtifactsRead` | Read the stack tarball (and, if ever switched back, checkpoints) from the artefacts bucket. Read only. |
| `EcrToken` | `ecr:GetAuthorizationToken` has no resource ARN, so it cannot be scoped. It only issues a login token; the pull itself is scoped below. |
| `EcrPull` | Pull from the fleet's repositories only, in any region (ECR replication keeps repository names). This is the grant `vd-dataplatform-transform` lacks, which is why workers fall back to the Docker Hub digest today. |
| `TagSelf` | Lets bootstrap tag `glm-state=ready`. The condition is on the target's EXISTING tags, and only workers carry `glm-role=worker`, so a worker cannot retag the hub or anything else. |
| `DescribeSelf` | Read its own tags. `Describe*` takes no resource ARN. |

## `hunter.json.tftpl` — `glm-fleet-hunter`, on the hub

Launch, stop and terminate workers, and only workers.

| Sid | Why |
|---|---|
| `Inventory` | Read-only inventory and ranking: instances, spot requests, prices, placement scores, templates, regions. `Describe*` and `GetSpotPlacementScores` take no resource ARN. `DescribeRegions` is used by `ops/fleet/migrate/find-capacity.sh`. |
| `RunInstancesFromFleetTemplates` | `RunInstances` only from launch templates tagged `glm-fleet=<fleet_tag>`. The tag is on the TEMPLATE resource; versions do not carry it. |
| `RunInstancesPlumbing` | `RunInstances` also authorizes subnet, ENI, volume, SG, key pair and image. These carry no tag at request time, so they cannot be tag-conditioned. |
| `RunInstancesTaggedWorker` | The instance and its spot request must be born tagged `glm-role=worker` (`aws:RequestTag`). The template's tag specifications supply it, on BOTH resource types. A launch without it is refused, which is what keeps the hunter from starting anything it could not later stop. |
| `TagOnLaunch` | Tags applied as part of `RunInstances` (instance, volume, ENI, spot request). `ec2:CreateAction` restricts this to launch-time tagging. |
| `TagWorkers` | Later tags (`glm-launched-by`, `glm-state`) on things that are already workers. |
| `ControlWorkers` | Stop, start, terminate: only instances tagged `glm-role=worker`. The hub itself is not, so it cannot stop itself. |
| `CancelWorkerSpotRequests` | Cancel only spot requests tagged `glm-role=worker`. |
| `PassWorkerRole` | The launch template names the `glm-worker` profile, and `RunInstances` needs `iam:PassRole` for it and for nothing else. A template naming any other profile makes every automated launch fail with AccessDenied. |

Managed policies attached to the hunter role (`AmazonSSMManagedInstanceCore`,
`CloudWatchAgentServerPolicy`) are what `vd-dataplatform-transform` gives the
hub today, as far as this stack needs. **The team's tunnel is an SSM session to
the hub**, so SSM is not optional. Anything else the old role carries must be
mirrored as a separate managed policy before the swap;
`ops/iam/swap-hub-profile.sh` refuses until it is.
