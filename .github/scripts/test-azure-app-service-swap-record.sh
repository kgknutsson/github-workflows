#!/usr/bin/env bash
# Regression for the durable swap record and the scheduled recovery.
# The record is written before the swap, cleared when the outcome is final, and kept when the
# outcome is not confirmed. The recovery rolls back at most once per record.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
promotion_script="${script_dir}/azure-app-service-slot-promotion.sh"
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT
bin_dir="${work_dir}/bin"
mkdir -p "$bin_dir"

fail() {
  echo "$1" >&2
  exit 1
}

# Fake curl. Site reads return the site JSON, PATCH stores the tags, health returns HEALTH_STATUS.
cat >"${bin_dir}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
hdr=""
method="GET"
data=""
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -D) hdr="$2"; shift 2 ;;
    -X) method="$2"; shift 2 ;;
    -d) data="$2"; shift 2 ;;
    -w | -H | -m | --max-time | --connect-timeout) shift 2 ;;
    -sS | -L | -s | --silent | --show-error | --fail) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [[ "$method" == "PATCH" ]]; then
  printf '%s\n' "$data" >>"${PATCH_LOG:?}"
  patch_count="$(wc -l <"${PATCH_LOG}")"
  status="${PATCH_STATUS:-200}"
  if [[ -n "${PATCH_FAIL_ON_CALL:-}" && "$patch_count" -eq "$PATCH_FAIL_ON_CALL" ]]; then
    status=500
  fi
  if [[ "$status" == "200" ]]; then
    jq -c --argjson p "$data" '.tags = $p.tags' "${SITE_FILE:?}" >"${SITE_FILE}.tmp"
    mv "${SITE_FILE}.tmp" "${SITE_FILE}"
  fi
  printf '%s' "$status"
  exit 0
fi
if [[ "$url" == *"management.azure.com/subscriptions/"* && "$url" != *operations* && "$url" != *slotsswap* ]]; then
  [[ -z "$hdr" ]] || printf 'ETag: "etag-1"\r\n' >"$hdr"
  [[ -z "$out" ]] || cp "${SITE_FILE:?}" "$out"
  exit 0
fi
printf '%s' "${HEALTH_STATUS:-200}"
EOF

# Fake az. Logs every call, so the tests can count swaps.
cat >"${bin_dir}/az" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${AZ_LOG:?}"
case "${1:-} ${2:-}" in
  "webapp show")
    if [[ "$*" == *"--query id"* ]]; then
      printf '/subscriptions/sub-1/resourceGroups/rg-1/providers/Microsoft.Web/sites/app-1\n'
    else
      printf 'prod.example.test\n'
    fi
    ;;
  "account get-access-token") printf 'arm-token\n' ;;
  "monitor activity-log") printf '%s' "${ACTIVITY_JSON:-[]}" ;;
  "webapp deployment") exit 0 ;;
  *) echo "unexpected az invocation: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "${bin_dir}/curl" "${bin_dir}/az"

export PATH="${bin_dir}:${PATH}"
export SITE_FILE="${work_dir}/site.json"
export PATCH_LOG="${work_dir}/patch.log"
export AZ_LOG="${work_dir}/az.log"
export SWAP_STATE_FILE="${work_dir}/swap-state.env"
export WEBAPP_NAME=app-1
export RESOURCE_GROUP=rg-1
export STAGING_SLOT=staging
export TARGET_SLOT=production
export PRODUCTION_HEALTH_CHECK_URL="https://prod.example.test/api/readiness"
export EXPECTED_HTTP_STATUS=200
export RECONCILE_MAX_WAIT_SECONDS=3
export RECONCILE_HEALTH_WAIT_SECONDS=2
export POLL_INTERVAL_SECONDS=1

LOCK_TAG='github-actions-slot-lock'
LOCK_VALUE='run-9-1-job:1700000000'
RECORD_VALUE='11111111-1111-4111-8111-111111111111|2026-01-01T00:00:00Z'

reset_site() {
  local record_json=""
  if [[ -n "${1:-}" ]]; then
    record_json=",\"github-actions-swap-record\":\"$1\""
  fi
  printf '{"id":"/subscriptions/sub-1/resourceGroups/rg-1/providers/Microsoft.Web/sites/app-1","tags":{"github-actions-slot-lock":"%s"%s}}' \
    "$LOCK_VALUE" "$record_json" >"$SITE_FILE"
  : >"$PATCH_LOG"
  : >"$AZ_LOG"
  unset ACTIVITY_JSON HEALTH_STATUS PATCH_STATUS PATCH_FAIL_ON_CALL
}

record_value() {
  jq -r '.tags["github-actions-swap-record"] // empty' "$SITE_FILE"
}

lock_value() {
  jq -r --arg key "$LOCK_TAG" '.tags[$key] // empty' "$SITE_FILE"
}

swaps() {
  grep -c 'deployment slot swap' "$AZ_LOG" || true
}

# Runs the script as a command. Captures output and exit code.
run_cmd() {
  local rc=0
  OUT="$(bash "$promotion_script" "$@" 2>&1)" || rc=$?
  RC=$rc
}

activity_for() {
  local op='"operationName":{"value":"Microsoft.Web/sites/slots/slotsswap/action"}'
  printf '[{%s,"correlationId":"c1","httpRequest":{"clientRequestId":"%s"},"status":{"value":"Started"},"eventTimestamp":"2026-01-01T00:00:01Z"},{%s,"correlationId":"c1","status":{"value":"%s"},"eventTimestamp":"2026-01-01T00:00:30Z"}]' \
    "$op" "$1" "$op" "$2"
}

# 1. The record is written with the request id and start time. The lock tag is kept.
reset_site
(
  source "$promotion_script"
  swap_record_write 11111111-1111-4111-8111-111111111111 2026-01-01T00:00:00Z
) || fail "swap_record_write failed on a healthy write."
[[ "$(record_value)" == "$RECORD_VALUE" ]] || fail "The record value is wrong: $(record_value)"
[[ "$(lock_value)" == "$LOCK_VALUE" ]] || fail "Writing the record removed the slot lock tag."

# 2. A failed write stops the swap. No record is stored.
reset_site
export PATCH_STATUS=500
if (
  source "$promotion_script"
  swap_record_write 11111111-1111-4111-8111-111111111111 2026-01-01T00:00:00Z
); then
  fail "swap_record_write accepted a failed PATCH."
fi
unset PATCH_STATUS
[[ -z "$(record_value)" ]] || fail "A failed write still stored a record."

# 3. The clear command removes only the record.
reset_site "$RECORD_VALUE"
run_cmd swap-record-clear
[[ "$RC" -eq 0 ]] || fail "swap-record-clear failed: $OUT"
[[ -z "$(record_value)" ]] || fail "swap-record-clear kept the record."
[[ "$(lock_value)" == "$LOCK_VALUE" ]] || fail "swap-record-clear removed the slot lock tag."

# 4. No record: the recovery does nothing and never swaps.
reset_site
run_cmd recover-recorded-swap
[[ "$RC" -eq 0 ]] || fail "Recovery failed with no record: $OUT"
grep -Fq "Nothing to recover" <<<"$OUT" || fail "Recovery did not report an empty state."
[[ "$(swaps)" -eq 0 ]] || fail "Recovery swapped with no record."

# 5. Swap completed and production healthy: no swap, record cleared.
reset_site "$RECORD_VALUE"
export ACTIVITY_JSON="$(activity_for 11111111-1111-4111-8111-111111111111 Succeeded)" HEALTH_STATUS=200
run_cmd recover-recorded-swap
[[ "$RC" -eq 0 ]] || fail "Recovery failed for a healthy swap: $OUT"
[[ "$(swaps)" -eq 0 ]] || fail "Recovery swapped back although production was healthy."
[[ -z "$(record_value)" ]] || fail "Recovery kept the record after a healthy swap."

# 6. Swap completed and production unhealthy: one rollback, record cleared.
reset_site "$RECORD_VALUE"
export ACTIVITY_JSON="$(activity_for 11111111-1111-4111-8111-111111111111 Succeeded)" HEALTH_STATUS=503
run_cmd recover-recorded-swap
[[ "$RC" -ne 0 ]] || fail "Recovery passed although production stayed unhealthy."
[[ "$(swaps)" -eq 1 ]] || fail "Recovery did not roll back exactly once (swaps: $(swaps))."
[[ -z "$(record_value)" ]] || fail "Recovery kept the record after a rollback."

# 7. The next scheduled run finds no record and does not roll back again.
run_cmd recover-recorded-swap
[[ "$RC" -eq 0 ]] || fail "The second recovery run failed: $OUT"
[[ "$(swaps)" -eq 1 ]] || fail "The second recovery run rolled back again."

# 8. Swap failed in Azure: nothing to undo, record cleared.
reset_site "$RECORD_VALUE"
export ACTIVITY_JSON="$(activity_for 11111111-1111-4111-8111-111111111111 Failed)" HEALTH_STATUS=200
run_cmd recover-recorded-swap
[[ "$RC" -eq 0 ]] || fail "Recovery failed for a failed swap: $OUT"
[[ "$(swaps)" -eq 0 ]] || fail "Recovery swapped after a failed swap."
[[ -z "$(record_value)" ]] || fail "Recovery kept the record after a failed swap."

# 9. Outcome not confirmed: fail closed, no swap, record kept for the next run.
reset_site "$RECORD_VALUE"
export ACTIVITY_JSON="[]" HEALTH_STATUS=503
run_cmd recover-recorded-swap
[[ "$RC" -ne 0 ]] || fail "Recovery passed without a confirmed outcome."
grep -Fq "Could not confirm" <<<"$OUT" || fail "Recovery did not report an unconfirmed outcome."
[[ "$(swaps)" -eq 0 ]] || fail "Recovery swapped without a confirmed outcome."
[[ "$(record_value)" == "$RECORD_VALUE" ]] || fail "Recovery removed the record without a confirmed outcome."

# 10. A record for another request does not match this swap: fail closed.
reset_site "$RECORD_VALUE"
export ACTIVITY_JSON="$(activity_for 33333333-3333-4333-8333-333333333333 Succeeded)" HEALTH_STATUS=503
run_cmd recover-recorded-swap
[[ "$RC" -ne 0 ]] || fail "Recovery accepted a swap from another request."
[[ "$(swaps)" -eq 0 ]] || fail "Recovery rolled back for another request."

# 11. A malformed record fails the run and changes nothing.
reset_site "garbage"
run_cmd recover-recorded-swap
[[ "$RC" -ne 0 ]] || fail "Recovery accepted a malformed record."
[[ "$(swaps)" -eq 0 ]] || fail "Recovery swapped for a malformed record."

# 12. A new promotion refuses to overwrite an existing unresolved record.
reset_site "$RECORD_VALUE"
if (
  source "$promotion_script"
  swap_record_write 22222222-2222-4222-8222-222222222222 2026-01-02T00:00:00Z
) >/dev/null 2>&1; then
  fail "swap_record_write overwrote an existing active record."
fi
[[ "$(record_value)" == "$RECORD_VALUE" ]] || fail "swap_record_write changed the existing record: $(record_value)"

# 13. Rollback cleanup failure keeps a rolled-back marker and never triggers a second rollback.
reset_site "$RECORD_VALUE"
export ACTIVITY_JSON="$(activity_for 11111111-1111-4111-8111-111111111111 Succeeded)" HEALTH_STATUS=503 PATCH_FAIL_ON_CALL=2
run_cmd recover-recorded-swap
[[ "$RC" -ne 0 ]] || fail "Recovery passed although production stayed unhealthy."
[[ "$(swaps)" -eq 1 ]] || fail "Recovery did not roll back once when cleanup failed (swaps: $(swaps))."
[[ "$(record_value)" == "rolled-back|${RECORD_VALUE}" ]] || fail "Expected rolled-back marker after failed cleanup, got: $(record_value)"

unset PATCH_FAIL_ON_CALL
run_cmd recover-recorded-swap
[[ "$RC" -ne 0 ]] || fail "Recovery passed with a leftover rolled-back marker."
[[ "$(swaps)" -eq 1 ]] || fail "Recovery issued a second rollback after cleanup failed (swaps: $(swaps))."
[[ "$(record_value)" == "rolled-back|${RECORD_VALUE}" ]] || fail "Recovery changed the rolled-back marker."

# A new promotion also refuses to overwrite a leftover rolled-back marker.
if (
  source "$promotion_script"
  swap_record_write 22222222-2222-4222-8222-222222222222 2026-01-02T00:00:00Z
) >/dev/null 2>&1; then
  fail "swap_record_write overwrote a rolled-back marker."
fi
[[ "$(record_value)" == "rolled-back|${RECORD_VALUE}" ]] || fail "swap_record_write changed the rolled-back marker."

# Operator cleanup clears the rolled-back marker.
run_cmd swap-record-clear
[[ "$RC" -eq 0 ]] || fail "swap-record-clear failed on a rolled-back marker: $OUT"
[[ -z "$(record_value)" ]] || fail "swap-record-clear kept the rolled-back marker."

# 14. If marking rolled-back fails before rollback, no rollback starts and the record stays intact.
reset_site "$RECORD_VALUE"
export ACTIVITY_JSON="$(activity_for 11111111-1111-4111-8111-111111111111 Succeeded)" HEALTH_STATUS=503 PATCH_STATUS=500
run_cmd recover-recorded-swap
[[ "$RC" -ne 0 ]] || fail "Recovery passed when marking rolled-back failed."
[[ "$(swaps)" -eq 0 ]] || fail "Recovery swapped although marking rolled-back failed (swaps: $(swaps))."
[[ "$(record_value)" == "$RECORD_VALUE" ]] || fail "Original record was not preserved after mark failure."

# 15. A malformed record with extra pipes fails closed.
reset_site "11111111-1111-4111-8111-111111111111|2026-01-01T00:00:00Z|extra"
run_cmd recover-recorded-swap
[[ "$RC" -ne 0 ]] || fail "Recovery accepted a multi-pipe malformed record."
[[ "$(swaps)" -eq 0 ]] || fail "Recovery swapped for a multi-pipe malformed record."

# 16. Malformed request ID or timestamp fails closed even when activity log has a match.
for bad_record in \
  "request-id|not-a-timestamp" \
  "11111111-1111-4111-8111-111111111111|not-a-timestamp" \
  "11111111-1111-4111-8111-111111111111|2026-02-30T00:00:00Z" \
  "not-a-uuid|2026-01-01T00:00:00Z"; do
  reset_site "$bad_record"
  export ACTIVITY_JSON="$(activity_for 11111111-1111-4111-8111-111111111111 Succeeded)" HEALTH_STATUS=503
  run_cmd recover-recorded-swap
  [[ "$RC" -ne 0 ]] || fail "Recovery accepted malformed record: $bad_record"
  [[ "$(swaps)" -eq 0 ]] || fail "Recovery swapped for malformed record: $bad_record"
done

# 17. swap-record-clear propagates PATCH failure instead of exiting 0.
reset_site "$RECORD_VALUE"
export PATCH_STATUS=500
run_cmd swap-record-clear
[[ "$RC" -ne 0 ]] || fail "swap-record-clear returned 0 when PATCH failed."
[[ "$(record_value)" == "$RECORD_VALUE" ]] || fail "Record disappeared although PATCH failed."

# 18. rollback-swap rejects Production staging slot regardless of casing.
reset_site "$RECORD_VALUE"
STAGING_SLOT=Production run_cmd rollback-swap
[[ "$RC" -ne 0 ]] || fail "rollback-swap accepted STAGING_SLOT=Production."
[[ "$(swaps)" -eq 0 ]] || fail "rollback-swap swapped with STAGING_SLOT=Production."
[[ "$(record_value)" == "$RECORD_VALUE" ]] || fail "rollback-swap modified record when STAGING_SLOT was invalid."

echo "Durable swap record behavior is correct."
