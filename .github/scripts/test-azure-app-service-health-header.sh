#!/usr/bin/env bash
# Regression: the health check header goes only to staging and production health
# requests, only over https, and the loader never prints the value.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
promotion_script="${script_dir}/azure-app-service-slot-promotion.sh"
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

cat >"${work_dir}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${CURL_LOG:?}"
printf '200'
EOF
chmod +x "${work_dir}/curl"

cat >"${work_dir}/az" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-} ${2:-} ${3:-}" == "keyvault secret show" ]]; then
  printf 'vault-token\n'
  exit 0
fi
echo "unexpected az invocation: $*" >&2
exit 1
EOF
chmod +x "${work_dir}/az"

export PATH="${work_dir}:${PATH}"
export CURL_LOG="${work_dir}/curl.log"
export WEBAPP_NAME=test-app
export RESOURCE_GROUP=test-rg
export EXPECTED_HTTP_STATUS=200
export STAGING_HEALTH_MAX_WAIT_SECONDS=5
export PRODUCTION_HEALTH_MAX_WAIT_SECONDS=5
export POLL_INTERVAL_SECONDS=1

fail() {
  echo "$1" >&2
  exit 1
}

# Staging health sends the header.
: >"$CURL_LOG"
HEALTH_CHECK_URL="https://staging.example.test/api/readiness" \
  HEALTH_CHECK_HEADER_NAME="x-test-token" \
  HEALTH_CHECK_HEADER_VALUE="secret-value" \
  bash "$promotion_script" staging-health >/dev/null
grep -Fq -- "-H x-test-token: secret-value" "$CURL_LOG" || fail "Staging health did not send the header."

# Production health sends the header.
: >"$CURL_LOG"
PRODUCTION_HEALTH_CHECK_URL="https://prod.example.test/api/readiness" \
  HEALTH_CHECK_HEADER_NAME="x-test-token" \
  HEALTH_CHECK_HEADER_VALUE="secret-value" \
  bash "$promotion_script" production-health >/dev/null
grep -Fq -- "-H x-test-token: secret-value" "$CURL_LOG" || fail "Production health did not send the header."

# The smoke test never sends the header.
: >"$CURL_LOG"
SMOKE_TEST_URL="https://smoke.example.test/" \
  SMOKE_TEST_MAX_WAIT_SECONDS=5 \
  HEALTH_CHECK_HEADER_NAME="x-test-token" \
  HEALTH_CHECK_HEADER_VALUE="secret-value" \
  bash "$promotion_script" smoke-test >/dev/null
if grep -Fq "secret-value" "$CURL_LOG"; then
  fail "The smoke test sent the header."
fi

# No header name means no header.
: >"$CURL_LOG"
HEALTH_CHECK_URL="https://staging.example.test/api/health" \
  HEALTH_CHECK_HEADER_VALUE="secret-value" \
  bash "$promotion_script" staging-health >/dev/null
if grep -Fq "secret-value" "$CURL_LOG"; then
  fail "A header was sent without a header name."
fi

# A header is never sent over plain http.
: >"$CURL_LOG"
if HEALTH_CHECK_URL="http://staging.example.test/api/readiness" \
  HEALTH_CHECK_HEADER_NAME="x-test-token" \
  HEALTH_CHECK_HEADER_VALUE="secret-value" \
  bash "$promotion_script" staging-health >/dev/null 2>&1; then
  fail "The header was allowed over http."
fi
if grep -Fq "secret-value" "$CURL_LOG"; then
  fail "The header was sent over http."
fi

# The loader reads Key Vault, masks the value, and writes GITHUB_ENV without printing the value.
github_env="${work_dir}/github_env"
: >"$github_env"
loader_output="$(
  GITHUB_ENV="$github_env" \
    HEALTH_CHECK_HEADER_NAME="x-test-token" \
    HEALTH_CHECK_HEADER_KEY_VAULT_SECRET="slot-swap-health-token" \
    HEALTH_CHECK_HEADER_KEY_VAULT_NAME="kv-test" \
    bash "$promotion_script" health-header-load
)"
grep -Fq "::add-mask::vault-token" <<<"$loader_output" || fail "The loader did not mask the value."
grep -Fq "vault-token" "$github_env" || fail "The loader did not write the value to GITHUB_ENV."
if grep -v '::add-mask::' <<<"$loader_output" | grep -Fq "vault-token"; then
  fail "The loader printed the value."
fi

# The secret value takes precedence over Key Vault.
: >"$github_env"
GITHUB_ENV="$github_env" \
  HEALTH_CHECK_HEADER_NAME="x-test-token" \
  HEALTH_CHECK_HEADER_VALUE="explicit-token" \
  HEALTH_CHECK_HEADER_KEY_VAULT_SECRET="slot-swap-health-token" \
  HEALTH_CHECK_HEADER_KEY_VAULT_NAME="kv-test" \
  bash "$promotion_script" health-header-load >/dev/null
grep -Fq "explicit-token" "$github_env" || fail "The secret value did not take precedence."

# A header name that could split the request is refused.
: >"$github_env"
if GITHUB_ENV="$github_env" HEALTH_CHECK_HEADER_NAME=$'x-test: injected\nx-evil' \
  HEALTH_CHECK_HEADER_VALUE="secret-value" \
  bash "$promotion_script" health-header-load >/dev/null 2>&1; then
  fail "The loader accepted an invalid header name."
fi
if grep -Fq "secret-value" "$github_env"; then
  fail "The loader wrote a value for an invalid header name."
fi

# A missing value fails.
: >"$github_env"
if GITHUB_ENV="$github_env" HEALTH_CHECK_HEADER_NAME="x-test-token" \
  bash "$promotion_script" health-header-load >/dev/null 2>&1; then
  fail "The loader accepted a missing value."
fi

# Reconcile after a cancel: rollback only when the swap completed and production is unhealthy.
rc_dir="$(mktemp -d)"
cat >"${rc_dir}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
out=""
hdr=""
method="GET"
url=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -D) hdr="$2"; shift 2 ;;
    -X) method="$2"; shift 2 ;;
    -d | -w | -H | -m | --max-time | --connect-timeout) shift 2 ;;
    -sS | -L | -s | --silent | --show-error | --fail) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [[ "$method" == "PATCH" ]]; then
  printf '200'
  exit 0
fi
if [[ "$url" == *operations* ]]; then
  [[ -z "$out" ]] || printf '%s' "${POLL_BODY:-}" >"$out"
  printf '200'
elif [[ "$url" == *"management.azure.com/subscriptions/"* ]]; then
  [[ -z "$hdr" ]] || printf 'ETag: "etag-1"\r\n' >"$hdr"
  [[ -z "$out" ]] || printf '{"id":"/subscriptions/sub-1/resourceGroups/test-rg/providers/Microsoft.Web/sites/test-app","tags":{}}' >"$out"
else
  printf '%s' "${HEALTH_STATUS:-200}"
fi
EOF
cat >"${rc_dir}/az" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"${AZ_LOG:?}"
case "${1:-} ${2:-}" in
  "webapp show") printf '/subscriptions/sub-1/resourceGroups/test-rg/providers/Microsoft.Web/sites/test-app\n' ;;
  "account get-access-token") printf 'arm-token\n' ;;
  "monitor activity-log") printf '%s' "${ACTIVITY_JSON:-[]}" ;;
  "webapp deployment") exit 0 ;;
  *) echo "unexpected az invocation: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "${rc_dir}/curl" "${rc_dir}/az"

export AZ_LOG="${rc_dir}/az.log"
export SWAP_STATE_FILE="${rc_dir}/swap-state.env"
export RECONCILE_MAX_WAIT_SECONDS=3
export RECONCILE_HEALTH_WAIT_SECONDS=2
export PRODUCTION_HEALTH_CHECK_URL="https://prod.example.test/api/readiness"

run_reconcile() {
  env PATH="${rc_dir}:${PATH}" POLL_BODY="${1:-}" HEALTH_STATUS="${2:-200}" ACTIVITY_JSON="${3:-[]}" \
    bash "$promotion_script" reconcile-swap 2>&1
}
write_state() {
  printf 'client_request_id=req-1\nswap_started_at=2026-01-01T00:00:00Z\npoll_url=%s\nrejected=%s\n' "$1" "${2:-false}" >"$SWAP_STATE_FILE"
}

# No recorded request: nothing to do.
rm -f "$SWAP_STATE_FILE"
: >"$AZ_LOG"
out="$(run_reconcile)" || fail "Reconcile failed without a recorded request."
grep -Fq "Nothing to reconcile" <<<"$out" || fail "Reconcile did not report an empty state."
if grep -Fq "deployment slot swap" "$AZ_LOG"; then fail "Reconcile swapped without a recorded request."; fi

# Rejected request: nothing to do.
write_state "" true
: >"$AZ_LOG"
out="$(run_reconcile)" || fail "Reconcile failed after a rejected request."
if grep -Fq "deployment slot swap" "$AZ_LOG"; then fail "Reconcile swapped after a rejected request."; fi

# Swap failed: no rollback.
write_state "https://management.azure.test/operations/1"
: >"$AZ_LOG"
out="$(run_reconcile '{"status":"Failed"}')" || fail "Reconcile failed after a failed swap."
if grep -Fq "deployment slot swap" "$AZ_LOG"; then fail "Reconcile swapped back after a failed swap."; fi

# Swap succeeded and production is healthy: no rollback.
write_state "https://management.azure.test/operations/1"
: >"$AZ_LOG"
out="$(run_reconcile '{"status":"Succeeded"}' 200)" || fail "Reconcile failed for a healthy production."
grep -Fq "No rollback is needed" <<<"$out" || fail "Reconcile did not report a healthy production."
if grep -Fq "deployment slot swap" "$AZ_LOG"; then fail "Reconcile swapped back although production was healthy."; fi

# Swap succeeded and production is unhealthy: roll back and fail the step.
write_state "https://management.azure.test/operations/1"
: >"$AZ_LOG"
if out="$(run_reconcile '{"status":"Succeeded"}' 503)"; then
  fail "Reconcile did not fail after a rollback."
fi
grep -Fq "deployment slot swap" "$AZ_LOG" || fail "Reconcile did not swap back an unhealthy production."

# No confirmed result: fail and never swap.
write_state "https://management.azure.test/operations/1"
: >"$AZ_LOG"
if out="$(run_reconcile '{"status":"InProgress"}')"; then
  fail "Reconcile passed without a confirmed result."
fi
grep -Fq "Could not confirm" <<<"$out" || fail "Reconcile did not report an unconfirmed result."
if grep -Fq "deployment slot swap" "$AZ_LOG"; then fail "Reconcile swapped without a confirmed result."; fi
# Activity-log fallback: the operation URL is absent, so the client request id decides.
swap_op='"operationName":{"value":"Microsoft.Web/sites/slots/slotsswap/action"}'
activity_for() {
  printf '[{%s,"correlationId":"c1","httpRequest":{"clientRequestId":"%s"},"status":{"value":"Started"},"eventTimestamp":"2026-01-01T00:00:01Z"},{%s,"correlationId":"c1","status":{"value":"%s"},"eventTimestamp":"2026-01-01T00:00:30Z"}]' \
    "$swap_op" "$1" "$swap_op" "$2"
}

write_state ""
: >"$AZ_LOG"
out="$(run_reconcile '' 200 "$(activity_for req-1 Succeeded)")" || fail "Reconcile failed for a healthy production from the activity log."
grep -Fq "Azure confirms that the slot swap completed" <<<"$out" || fail "Reconcile did not read the swap result from the activity log."
if grep -Fq "deployment slot swap" "$AZ_LOG"; then fail "Reconcile swapped back although production was healthy (activity log)."; fi

write_state ""
: >"$AZ_LOG"
if out="$(run_reconcile '' 503 "$(activity_for req-1 Succeeded)")"; then
  fail "Reconcile did not fail after a rollback (activity log)."
fi
grep -Fq "deployment slot swap" "$AZ_LOG" || fail "Reconcile did not swap back an unhealthy production (activity log)."

write_state ""
: >"$AZ_LOG"
out="$(run_reconcile '' 200 "$(activity_for req-1 Failed)")" || fail "Reconcile failed after a failed swap (activity log)."
grep -Fq "did not complete" <<<"$out" || fail "Reconcile did not report a failed swap (activity log)."
if grep -Fq "deployment slot swap" "$AZ_LOG"; then fail "Reconcile swapped back after a failed swap (activity log)."; fi

# A swap with another client request id is not ours: fail closed.
write_state ""
: >"$AZ_LOG"
if out="$(run_reconcile '' 200 "$(activity_for other-request Succeeded)")"; then
  fail "Reconcile accepted a swap from another request."
fi
grep -Fq "Could not confirm" <<<"$out" || fail "Reconcile did not report an unconfirmed result for another request."
if grep -Fq "deployment slot swap" "$AZ_LOG"; then fail "Reconcile swapped back for another request."; fi
rm -rf "$rc_dir"

echo "Health check header behavior is correct."
