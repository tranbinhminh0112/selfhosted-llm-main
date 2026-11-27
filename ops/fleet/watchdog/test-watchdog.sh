#!/usr/bin/env bash
# test-watchdog.sh -- exercise worker-watchdog.sh's "is this outage expected?" rules.
#
#     bash ops/fleet/watchdog/test-watchdog.sh
#
# No AWS and no worker: `aws` is a stub on PATH that answers with a canned
# StateTransitionReason, the worker address is a closed local port, and the clock
# is pinned with WATCHDOG_NOW. Every case below is a morning or a night that has
# actually happened, or the review finding that motivated the rule.
set -uo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
WD="$HERE/worker-watchdog.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

# Stub aws: records its arguments, answers the reason query with $STUB_REASON
# and the state query with $STUB_STATE. Empty output = what an AccessDenied
# produces once the script's 2>/dev/null has swallowed the error.
cat > "$T/bin/aws" <<'SH'
#!/bin/sh
echo "$*" >> "$STUB_LOG"
case "$*" in
  *StateTransitionReason*) printf '%s\n' "${STUB_REASON:-}" ;;
  *) printf '%s\n' "${STUB_STATE:-}" ;;
esac
SH
chmod +x "$T/bin/aws"

fails=0
epoch() { date -u -d "$1 UTC" +%s; }   # explicit UTC: see worker-watchdog.sh on uutils date

case_() {  # label, now, reason, want(ESCALATE|QUIET), [extra env...]
  local label=$1 now=$2 reason=$3 want=$4; shift 4
  rm -rf "$T/state"; mkdir -p "$T/state"; : > "$T/aws.log"
  out=$(env PATH="$T/bin:$PATH" STUB_LOG="$T/aws.log" STUB_REASON="$reason" \
        WATCHDOG_NOW="$(epoch "$now")" WORKER=127.0.0.1:9 STATE_DIR="$T/state" \
        TEXTFILE="$T/state/x.prom" GRACE_SECONDS=0 QUIET_FILE="$T/no-such-file" \
        "$@" bash "$WD" 2>&1)
  if echo "$out" | grep -q "RECOVERY REQUIRED"; then got=ESCALATE; else got=QUIET; fi
  if [ "$got" = "$want" ]; then
    echo "  ok    $label"
  else
    echo "  FAIL  $label: want $want, got $got"; echo "$out" | sed 's/^/        /'
    fails=$((fails + 1))
  fi
}

echo "the review finding: last night's planned stop must not excuse a failed morning start"
case_ "03:00, stopped by a person at 11:13 yesterday" \
      "2026-09-23 03:00" "User initiated (2026-09-22 11:13:23 GMT)" ESCALATE
case_ "10:30, same, still down late morning" \
      "2026-09-23 10:30" "User initiated (2026-09-22 11:13:23 GMT)" ESCALATE

echo "a deliberate daytime stop is expected"
case_ "03:00, stopped by a person at 02:30 today" \
      "2026-09-23 03:00" "User initiated (2026-09-23 02:30:00 GMT)" QUIET

echo "outside the working window nothing escalates"
case_ "23:00, stopped by a person this evening" \
      "2026-09-23 23:00" "User initiated (2026-09-23 11:13:23 GMT)" QUIET
case_ "01:30, before the window opens" \
      "2026-09-23 01:30" "User initiated (2026-09-22 11:13:23 GMT)" QUIET

echo "a reclaim during working hours escalates"
case_ "03:00, Service initiated" \
      "2026-09-23 03:00" "Service initiated (2026-09-23 02:50:00 GMT)" ESCALATE

echo "no EC2 rights (empty answer): the clock rule alone"
case_ "03:00, lookup denied" "2026-09-23 03:00" "" ESCALATE
case_ "22:00, lookup denied" "2026-09-23 22:00" "" QUIET

echo "a reason with no parseable time is not an excuse"
case_ "03:00, User initiated with no timestamp" "2026-09-23 03:00" "User initiated" ESCALATE

echo "planned maintenance marker"
touch "$T/quiet"
case_ "03:00, quiet file present" "2026-09-23 03:00" "" QUIET QUIET_FILE="$T/quiet"

echo "the lookup is scoped to this worker"
case_ "scope probe" "2026-09-23 03:00" "" ESCALATE
if grep -q "Name=private-ip-address,Values=127.0.0.1" "$T/aws.log"; then
  echo "  ok    describe-instances filters on the worker's private IP"
else
  echo "  FAIL  describe-instances is not scoped to the worker's IP:"; sed 's/^/        /' "$T/aws.log"
  fails=$((fails + 1))
fi

echo
if [ "$fails" -ne 0 ]; then echo "$fails FAILED"; exit 1; fi
echo "all cases passed"
