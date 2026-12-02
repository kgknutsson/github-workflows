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

echo "Health check header behavior is correct."
