#!/usr/bin/env python3
"""Render the fleet IAM policies for creating the roles BY HAND.

    python3 ops/iam/render-fleet-iam.py           # write ops/iam/fleet/*.json
    python3 ops/iam/render-fleet-iam.py --check   # exit 1 if they are stale

The policy documents live once, in ops/fleet/terraform/policies/. Terraform
reads them through templatefile(); this script substitutes the SAME variables
and writes concrete JSON you can paste into the console or feed to
ops/iam/create-fleet-iam.sh. One source, two consumers, so the role you create
by hand and the role Terraform later adopts (imports.tf) cannot drift. The
proof is `terraform plan` showing no IAM diff after import.

The values come from Terraform's own inputs, not from hand copies:

  artifacts_bucket, ecr_account, ecr_repositories, fleet_tag
      the variables.tf defaults for the matching variable blocks, each
      overridden by a top-level entry of the same name in terraform.tfvars;
  worker_role_arn
      the account_id plus the name = "..." line of the
      resource "aws_iam_role" "worker" block in iam.tf.

The account id itself is not a variable: Terraform reads it from
aws_caller_identity at runtime, so it is kept here as a constant.

Only ${name} placeholders are used in the templates, which is the one syntax
Python's string.Template and Terraform's templatefile() agree on. Do not add
%{ } directives to them -- this renderer cannot evaluate those. ec2-trust.json
is not a template: iam.tf reads it with plain file(), so it is copied verbatim.
"""
import json
import pathlib
import re
import string
import sys

REPO = pathlib.Path(__file__).resolve().parents[2]
TF = REPO / "ops/fleet/terraform"
SRC = TF / "policies"
OUT = REPO / "ops/iam/fleet"

# Comes from data.aws_caller_identity at runtime, not from a variable.
ACCOUNT_ID = "732453274469"

TARGETS = {
    "glm-worker-policy.json": "worker.json.tftpl",
    "glm-fleet-hunter-policy.json": "hunter.json.tftpl",
    "ec2-trust.json": "ec2-trust.json",
}


def _strip_comments(text: str) -> str:
    """Drop # comments, ignoring any that sit inside a quoted string."""
    lines = []
    for line in text.splitlines():
        quote = None
        cut = len(line)
        for i, ch in enumerate(line):
            if quote:
                if ch == quote:
                    quote = None
            elif ch in "\"'":
                quote = ch
            elif ch == "#":
                cut = i
                break
        lines.append(line[:cut])
    return "\n".join(lines)


def _end_of_string(text: str, start: int) -> int:
    """Index just past the closing quote of the string opening at start."""
    i = start + 1
    while i < len(text):
        if text[i] == "\\":
            i += 2
        elif text[i] == '"':
            return i + 1
        else:
            i += 1
    raise ValueError("unterminated string")


def _end_of_bracket(text: str, start: int) -> int:
    """Index just past the ] matching the [ at start."""
    depth = 0
    i = start
    while i < len(text):
        ch = text[i]
        if ch == '"':
            i = _end_of_string(text, i)
            continue
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    raise ValueError("unterminated list")


def _read_value(text: str, pos: int):
    """Read a string or list value at pos. (value, end); (None, pos) otherwise."""
    while pos < len(text) and text[pos] in " \t\r\n":
        pos += 1
    if pos >= len(text):
        return None, pos
    if text[pos] == '"':
        end = _end_of_string(text, pos)
        return json.loads(text[pos:end]), end
    if text[pos] == "[":
        end = _end_of_bracket(text, pos)
        return json.loads(text[pos:end]), end
    return None, pos


def _brace_body(text: str, start: int):
    """Text between the { just before start's enclosing block and its match."""
    depth = 1
    i = start
    while i < len(text):
        ch = text[i]
        if ch == '"':
            i = _end_of_string(text, i)
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[start:i]
        i += 1
    return None


def _scan_tfvars(text: str) -> dict:
    """Top-level name = scalar-or-list entries; maps and nested keys ignored."""
    text = _strip_comments(text)
    out = {}
    i, n, depth = 0, len(text), 0
    while i < n:
        ch = text[i]
        if ch == '"':
            i = _end_of_string(text, i)
            continue
        if ch in "{[":
            depth += 1
            i += 1
            continue
        if ch in "}]":
            depth -= 1
            i += 1
            continue
        if depth == 0 and (ch.isalpha() or ch == "_"):
            m = re.match(r"[A-Za-z_][A-Za-z0-9_-]*", text[i:])
            j = i + m.end()
            k = j
            while k < n and text[k] in " \t":
                k += 1
            if k < n and text[k] == "=":
                value, i = _read_value(text, k + 1)
                if value is not None:
                    out[m.group(0)] = value
                continue
            i = j
            continue
        i += 1
    return out


def _variable_default(text: str, name: str):
    m = re.search(r'variable\s+"%s"\s*\{' % re.escape(name), text)
    if not m:
        return None
    body = _brace_body(text, m.end())
    if body is None:
        return None
    d = re.search(r"\bdefault\s*=", body)
    if not d:
        return None
    return _read_value(body, d.end())[0]


def _worker_role_name(text: str):
    m = re.search(r'resource\s+"aws_iam_role"\s+"worker"\s*\{', text)
    if not m:
        return None
    body = _brace_body(text, m.end())
    if body is None:
        return None
    n = re.search(r"\bname\s*=", body)
    if not n:
        return None
    return _read_value(body, n.end())[0]


def load_vars() -> dict:
    """The template variables, from variables.tf, overridden by terraform.tfvars."""
    variables = _strip_comments((TF / "variables.tf").read_text())
    tfvars = TF / "terraform.tfvars"
    overrides = _scan_tfvars(tfvars.read_text()) if tfvars.exists() else {}

    def value(name: str):
        got = overrides.get(name, _variable_default(variables, name))
        if got is None:
            raise SystemExit(
                f"render-fleet-iam.py: {name}: no value in variables.tf or terraform.tfvars")
        return got

    role = _worker_role_name(_strip_comments((TF / "iam.tf").read_text()))
    if role is None:
        raise SystemExit(
            'render-fleet-iam.py: no name found in resource "aws_iam_role" "worker" in iam.tf')

    return {
        "account_id": ACCOUNT_ID,
        "artifacts_bucket": value("artifacts_bucket"),
        "ecr_repo_arns_json": json.dumps([
            f"arn:aws:ecr:*:{value('ecr_account')}:repository/{r}"
            for r in value("ecr_repositories")]),
        "fleet_tag": value("fleet_tag"),
        "worker_role_arn": f"arn:aws:iam::{ACCOUNT_ID}:role/{role}",
    }


def render(name: str, variables: dict) -> str:
    text = (SRC / name).read_text()
    if name.endswith(".tftpl"):
        text = string.Template(text).substitute(variables)  # KeyError on an unknown ${var}
    doc = json.loads(text)                                  # proves it is valid JSON
    return json.dumps(doc, indent=2) + "\n"


def main() -> int:
    args = sys.argv[1:]
    if args not in ([], ["--check"]):
        print("usage: render-fleet-iam.py [--check]", file=sys.stderr)
        return 2
    check = args == ["--check"]

    variables = load_vars()
    OUT.mkdir(parents=True, exist_ok=True)
    stale = []
    for dst, src in TARGETS.items():
        want = render(src, variables)
        path = OUT / dst
        if check:
            if not path.exists() or path.read_text() != want:
                stale.append(dst)
        else:
            path.write_text(want)
            print(f"  wrote {path.relative_to(REPO)}")
    if check:
        if stale:
            print("STALE, re-run without --check:", ", ".join(stale))
            return 1
        print("  rendered IAM matches the terraform templates")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
