"""Tests for ops/iam/render-fleet-iam.py.

    python3 -m pytest -q ops/iam/test_render_fleet_iam.py

The renderer exists so the IAM roles created by hand match what Terraform would
create. The values it substitutes must therefore come from Terraform's own
inputs -- variables.tf defaults, overridden by terraform.tfvars -- and not from
hand copies. A hand copy passes its own --check while Terraform has moved on,
which is the drift the renderer is meant to prevent.

Each test runs the script on a scratch copy of the repo tree, so nothing here
touches the committed files except test_committed_render_is_current, which
only reads.
"""
import json
import pathlib
import shutil
import subprocess
import sys

REPO = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = "ops/iam/render-fleet-iam.py"
TF = "ops/fleet/terraform"
OUT = "ops/iam/fleet"


def scratch(tmp_path: pathlib.Path) -> pathlib.Path:
    """Copy just the inputs and outputs the renderer uses, same layout."""
    root = tmp_path / "repo"
    for rel in (f"{TF}/variables.tf", f"{TF}/terraform.tfvars", f"{TF}/iam.tf", SCRIPT):
        dst = root / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(REPO / rel, dst)
    shutil.copytree(REPO / TF / "policies", root / TF / "policies")
    shutil.copytree(REPO / OUT, root / OUT)
    return root


def run(root: pathlib.Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(root / SCRIPT), *args],
                          capture_output=True, text=True)


def policy(root: pathlib.Path, name: str) -> dict:
    return json.loads((root / OUT / name).read_text())


def stmt(doc: dict, sid: str) -> dict:
    return next(s for s in doc["Statement"] if s.get("Sid") == sid)


def test_committed_render_is_current():
    r = subprocess.run([sys.executable, str(REPO / SCRIPT), "--check"],
                       capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr


def test_fleet_tag_follows_tfvars_override(tmp_path):
    root = scratch(tmp_path)
    with open(root / TF / "terraform.tfvars", "a") as f:
        f.write('\nfleet_tag = "v9"\n')
    assert run(root, "--check").returncode == 1, "an override must make the render stale"
    assert run(root).returncode == 0
    cond = stmt(policy(root, "glm-fleet-hunter-policy.json"),
                "RunInstancesFromFleetTemplates")["Condition"]["StringEquals"]
    assert cond["ec2:ResourceTag/glm-fleet"] == "v9"


def test_artifacts_bucket_follows_tfvars_override(tmp_path):
    root = scratch(tmp_path)
    with open(root / TF / "terraform.tfvars", "a") as f:
        f.write('\nartifacts_bucket = "other-bucket"\n')
    assert run(root).returncode == 0
    res = stmt(policy(root, "glm-worker-policy.json"), "ArtifactsRead")["Resource"]
    assert res == ["arn:aws:s3:::other-bucket", "arn:aws:s3:::other-bucket/*"]


def test_ecr_repositories_follow_variables_default(tmp_path):
    root = scratch(tmp_path)
    v = root / TF / "variables.tf"
    text = v.read_text()
    old = 'default     = ["glm53-sm120", "glm53-hopper", "deepseek-v41"]'
    assert old in text, "fixture drifted: update this test"
    v.write_text(text.replace(
        old, 'default     = ["glm53-sm120", "glm53-hopper", "deepseek-v41", "newrepo"]'))
    assert run(root, "--check").returncode == 1, "a variables.tf change must make the render stale"
    assert run(root).returncode == 0
    res = stmt(policy(root, "glm-worker-policy.json"), "EcrPull")["Resource"]
    assert "arn:aws:ecr:*:732453274469:repository/newrepo" in res
    assert len(res) == 4


def test_ecr_account_follows_tfvars_override(tmp_path):
    root = scratch(tmp_path)
    with open(root / TF / "terraform.tfvars", "a") as f:
        f.write('\necr_account = "111122223333"\n')
    assert run(root).returncode == 0
    res = stmt(policy(root, "glm-worker-policy.json"), "EcrPull")["Resource"]
    assert all(a.startswith("arn:aws:ecr:*:111122223333:repository/") for a in res)


def test_worker_role_name_comes_from_iam_tf(tmp_path):
    root = scratch(tmp_path)
    iam = root / TF / "iam.tf"
    text = iam.read_text()
    old = 'resource "aws_iam_role" "worker" {\n  name               = "glm-worker"'
    assert old in text, "fixture drifted: update this test"
    iam.write_text(text.replace(old, old.replace('"glm-worker"', '"glm-worker-x"')))
    assert run(root).returncode == 0
    res = stmt(policy(root, "glm-fleet-hunter-policy.json"), "PassWorkerRole")["Resource"]
    assert res == "arn:aws:iam::732453274469:role/glm-worker-x"


def test_unknown_argument_is_rejected_and_writes_nothing(tmp_path):
    root = scratch(tmp_path)
    target = root / OUT / "glm-worker-policy.json"
    target.write_text("stale on purpose\n")
    for bad in ("--dry-run", "--chek", "-n", "extra"):
        r = run(root, bad)
        assert r.returncode != 0, f"{bad!r} must be rejected"
        assert target.read_text() == "stale on purpose\n", f"{bad!r} must not write"


def test_trust_policy_is_copied_not_templated(tmp_path):
    """iam.tf reads ec2-trust.json with plain file(), so the renderer must not
    apply $-substitution to it either -- otherwise the two consumers disagree."""
    root = scratch(tmp_path)
    trust = root / TF / "policies" / "ec2-trust.json"
    doc = json.loads(trust.read_text())
    doc["Statement"][0]["Condition"] = {
        "StringEquals": {"aws:SourceAccount": "${account_id}"},
        "ArnLike": {"aws:SourceArn": "${aws:SourceAccount}"},
    }
    trust.write_text(json.dumps(doc, indent=2))
    assert run(root).returncode == 0
    got = policy(root, "ec2-trust.json")["Statement"][0]["Condition"]
    assert got["StringEquals"]["aws:SourceAccount"] == "${account_id}"
    assert got["ArnLike"]["aws:SourceArn"] == "${aws:SourceAccount}"
