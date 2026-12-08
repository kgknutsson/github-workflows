#!/usr/bin/env bash
# Safe Azure App Service staging → production promotion (ARM REST + activity-log correlation).

set -euo pipefail

require_var() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    echo "::error::Required environment variable $name is not set."
    exit 1
  fi
}

normalize_setting() {
  case "$1" in
    '' | None | null | NULL) printf '' ;;
    *) printf '%s' "$1" ;;
  esac
}

monotonic_seconds() {
  python3 -c 'import time; print(int(time.monotonic()))'
}

cmd_autoswap_check() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  local staging_slot="${STAGING_SLOT:-staging}"

  local auto_swap
  auto_swap="$(az webapp config show \
    --name "$WEBAPP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --slot "$staging_slot" \
    --query autoSwapSlotName \
    --output tsv)"

  auto_swap="$(normalize_setting "$auto_swap")"
  if [[ -n "$auto_swap" ]]; then
    echo "::error::Azure auto-swap is enabled for ${WEBAPP_NAME}/${staging_slot} (target: ${auto_swap}). Disable auto_swap_slot_name in Terraform before GitHub Actions promotion."
    exit 1
  fi
  echo "Verified auto-swap is disabled on ${WEBAPP_NAME}/${staging_slot}."
}

read_slot_app_setting() {
  local slot="$1"
  local name="$2"
  local value slot_name slot_args=()
  slot_name="$(printf '%s' "$slot" | tr '[:upper:]' '[:lower:]')"
  if [[ -z "$slot_name" ]]; then
    echo "::error::App Service slot name is empty." >&2
    return 1
  fi
  # The production site is the app. It has no deployment slot named production.
  if [[ "$slot_name" != "production" ]]; then
    slot_args=(--slot "$slot")
  fi
  if ! value="$(az webapp config appsettings list \
    --name "$WEBAPP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    "${slot_args[@]}" \
    --query "[?name=='${name}'].value | [0]" \
    --output tsv)"; then
    echo "::error::Failed to read App Service setting '${name}' on slot '${slot}'." >&2
    return 1
  fi
  normalize_setting "$value"
}

require_slot_app_setting() {
  local slot="$1"
  local name="$2"
  local expected="$3"
  local current shown
  if ! current="$(read_slot_app_setting "$slot" "$name")"; then
    exit 1
  fi
  if [[ "$current" != "$expected" ]]; then
    shown="${current:-unset}"
    echo "::error::Slot ${slot} ${name} is '${shown}'. Expected ${expected}."
    exit 1
  fi
}

cmd_warmup_settings_check() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  local ping_path="${SWAP_WARMUP_PING_PATH:-}"
  if [[ -z "$ping_path" ]]; then
    echo "Swap warmup ping path is empty. Skipping warmup setting verification."
    return 0
  fi

  local expected_statuses="${SWAP_WARMUP_PING_STATUSES:-}"
  if [[ -z "$expected_statuses" ]]; then
    expected_statuses="200"
  fi
  local warmup_path="${WARMUP_PATH:-}"
  local staging_slot="${STAGING_SLOT:-staging}"
  local slot

  if [[ "$staging_slot" == "production" ]]; then
    echo "::error::STAGING_SLOT must be a non-production slot."
    exit 1
  fi

  for slot in production "$staging_slot"; do
    require_slot_app_setting "$slot" "WEBSITE_SWAP_WARMUP_PING_PATH" "$ping_path"
    require_slot_app_setting "$slot" "WEBSITE_SWAP_WARMUP_PING_STATUSES" "$expected_statuses"
    if [[ -n "$warmup_path" ]]; then
      require_slot_app_setting "$slot" "WEBSITE_WARMUP_PATH" "$warmup_path"
    fi
    echo "Slot ${slot} warmup settings match."
  done
}

resolve_staging_health_url() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  local staging_slot="${STAGING_SLOT:-staging}"

  if [[ -n "${HEALTH_CHECK_URL:-}" ]]; then
    printf '%s' "$HEALTH_CHECK_URL"
    return 0
  fi

  local staging_host health_path
  staging_host="$(az webapp show \
    --name "$WEBAPP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --slot "$staging_slot" \
    --query defaultHostName \
    --output tsv)"
  staging_host="$(normalize_setting "$staging_host")"
  if [[ -z "$staging_host" ]]; then
    echo "::error::Could not resolve staging hostname for ${WEBAPP_NAME}/${staging_slot}." >&2
    exit 1
  fi

  health_path="${HEALTH_CHECK_PATH:-}"
  if [[ -z "$health_path" ]]; then
    health_path="$(az webapp config show \
      --name "$WEBAPP_NAME" \
      --resource-group "$RESOURCE_GROUP" \
      --slot "$staging_slot" \
      --query healthCheckPath \
      --output tsv)"
    health_path="$(normalize_setting "$health_path")"
  fi
  if [[ -z "$health_path" ]]; then
    echo "::error::No health check path configured. Set HEALTH_CHECK_PATH or HEALTH_CHECK_URL." >&2
    exit 1
  fi
  [[ "$health_path" == /* ]] || health_path="/${health_path}"
  printf 'https://%s%s' "$staging_host" "$health_path"
}

resolve_production_health_url() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP

  if [[ -n "${PRODUCTION_HEALTH_CHECK_URL:-}" ]]; then
    printf '%s' "$PRODUCTION_HEALTH_CHECK_URL"
    return 0
  fi

  local prod_host health_path
  prod_host="$(az webapp show \
    --name "$WEBAPP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --query defaultHostName \
    --output tsv)"
  prod_host="$(normalize_setting "$prod_host")"
  if [[ -z "$prod_host" ]]; then
    echo "::error::Could not resolve production hostname for ${WEBAPP_NAME}." >&2
    exit 1
  fi

  health_path="${PRODUCTION_HEALTH_CHECK_PATH:-${HEALTH_CHECK_PATH:-}}"
  if [[ -z "$health_path" ]]; then
    health_path="$(az webapp config show \
      --name "$WEBAPP_NAME" \
      --resource-group "$RESOURCE_GROUP" \
      --query healthCheckPath \
      --output tsv)"
    health_path="$(normalize_setting "$health_path")"
  fi
  if [[ -z "$health_path" ]]; then
    echo "::error::No production health check path configured." >&2
    exit 1
  fi
  [[ "$health_path" == /* ]] || health_path="/${health_path}"
  printf 'https://%s%s' "$prod_host" "$health_path"
}

# Send the optional health check header on staging and production health requests only.
# USE_HEALTH_HEADER is a dynamic local set by the staging and production health commands.
# The smoke test URL is caller supplied and never receives the header.
health_header_enabled() {
  [[ "${USE_HEALTH_HEADER:-false}" == "true" \
    && -n "${HEALTH_CHECK_HEADER_NAME:-}" \
    && -n "${HEALTH_CHECK_HEADER_VALUE:-}" ]]
}

require_https_for_health_header() {
  local url="$1"
  if health_header_enabled && [[ "$url" != https://* ]]; then
    echo "::error::Refusing to send the health check header over a URL that is not https." >&2
    exit 1
  fi
}

curl_health_status() {
  local timeout="$1"
  local url="$2"
  local -a header_args=()
  if health_header_enabled; then
    header_args=(-H "${HEALTH_CHECK_HEADER_NAME}: ${HEALTH_CHECK_HEADER_VALUE}")
  fi
  curl -sS -m "$timeout" -o /dev/null -w '%{http_code}' ${header_args[@]+"${header_args[@]}"} "$url"
}

cmd_health_header_load() {
  require_var HEALTH_CHECK_HEADER_NAME
  require_var GITHUB_ENV
  if [[ ! "$HEALTH_CHECK_HEADER_NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "::error::health-check-header-name must be a valid HTTP header name."
    exit 1
  fi
  local value="${HEALTH_CHECK_HEADER_VALUE:-}"
  if [[ -z "$value" && -n "${HEALTH_CHECK_HEADER_KEY_VAULT_SECRET:-}" ]]; then
    require_var HEALTH_CHECK_HEADER_KEY_VAULT_NAME
    if ! value="$(az keyvault secret show \
      --vault-name "$HEALTH_CHECK_HEADER_KEY_VAULT_NAME" \
      --name "$HEALTH_CHECK_HEADER_KEY_VAULT_SECRET" \
      --query value \
      --output tsv)"; then
      echo "::error::Could not read the health check header value from Key Vault."
      exit 1
    fi
  fi
  if [[ -z "$value" ]]; then
    echo "::error::health-check-header-name is set, but no header value is available. Pass the HEALTH_CHECK_HEADER_VALUE secret or set health-check-header-key-vault-secret."
    exit 1
  fi
  if [[ "$value" == *$'\n'* || "$value" == *$'\r'* ]]; then
    echo "::error::The health check header value must be a single line."
    exit 1
  fi
  echo "::add-mask::${value}"
  local delimiter
  delimiter="ghadelimiter_$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')"
  {
    printf 'HEALTH_CHECK_HEADER_VALUE<<%s\n' "$delimiter"
    printf '%s\n' "$value"
    printf '%s\n' "$delimiter"
  } >>"$GITHUB_ENV"
  echo "Loaded the health check header value for ${HEALTH_CHECK_HEADER_NAME}."
}

wait_for_http() {
  local url="$1"
  local max_wait="$2"
  local poll_interval="$3"
  local expected="${EXPECTED_HTTP_STATUS:-200}"
  local label="$4"
  local deadline remaining curl_timeout status curl_exit sleep_seconds

  deadline=$(( $(monotonic_seconds) + max_wait ))
  echo "Waiting for ${label}: ${url} (expect HTTP ${expected}, budget ${max_wait}s)"

  while true; do
    remaining=$(( deadline - $(monotonic_seconds) ))
    if [[ "$remaining" -le 0 ]]; then
      break
    fi
    curl_timeout=30
    [[ "$curl_timeout" -le "$remaining" ]] || curl_timeout="$remaining"
    set +e
    status="$(curl_health_status "$curl_timeout" "$url")"
    curl_exit=$?
    set -e
    if [[ "$curl_exit" -eq 0 && "$status" == "$expected" ]]; then
      echo "${label} passed with HTTP ${status}."
      return 0
    fi
    echo "${label} returned HTTP ${status} ($(( max_wait - remaining ))s / ${max_wait}s)."
    remaining=$(( deadline - $(monotonic_seconds) ))
    if [[ "$remaining" -le 0 ]]; then
      break
    fi
    sleep_seconds="$poll_interval"
    [[ "$sleep_seconds" -le "$remaining" ]] || sleep_seconds="$remaining"
    sleep "$sleep_seconds"
  done
  echo "::error::${label} did not return HTTP ${expected} within ${max_wait}s: ${url}"
  exit 1
}


wait_for_http_attempts() {
  local url="$1"
  local attempts="$2"
  local request_timeout="$3"
  local poll_interval="$4"
  local label="$5"
  local expected="${EXPECTED_HTTP_STATUS:-200}"
  local i status curl_exit
  if [[ ! "$attempts" =~ ^[1-9][0-9]*$ ]]; then
    echo "::error::Health attempts must be a positive integer."
    exit 1
  fi
  if [[ ! "$request_timeout" =~ ^[1-9][0-9]*$ ]]; then
    echo "::error::Health request timeout must be a positive integer."
    exit 1
  fi
  echo "Waiting for ${label}: ${url} (expect HTTP ${expected}, ${attempts} attempts, ${request_timeout}s each)"
  for i in $(seq 1 "$attempts"); do
    set +e
    status="$(curl_health_status "$request_timeout" "$url")"
    curl_exit=$?
    set -e
    if [[ "$curl_exit" -eq 0 && "$status" == "$expected" ]]; then
      echo "${label} passed with HTTP ${status} on attempt ${i}/${attempts}."
      return 0
    fi
    echo "${label} attempt ${i}/${attempts} returned HTTP ${status}."
    if [[ "$i" -lt "$attempts" ]]; then
      sleep "$poll_interval"
    fi
  done
  echo "::error::${label} did not return HTTP ${expected} after ${attempts} attempts: ${url}"
  exit 1
}

cmd_staging_health() {
  local url
  local USE_HEALTH_HEADER=true
  url="$(resolve_staging_health_url)"
  require_https_for_health_header "$url"
  if [[ -n "${STAGING_HEALTH_ATTEMPTS:-}" ]]; then
    wait_for_http_attempts "$url" "$STAGING_HEALTH_ATTEMPTS" "${HEALTH_REQUEST_TIMEOUT_SECONDS:-10}" "${POLL_INTERVAL_SECONDS:-10}" "Staging health check"
    return
  fi
  local max_wait="${STAGING_HEALTH_MAX_WAIT_SECONDS:-600}"
  local poll="${POLL_INTERVAL_SECONDS:-15}"
  wait_for_http "$url" "$max_wait" "$poll" "Staging health check"
}

cmd_production_health() {
  local url
  local USE_HEALTH_HEADER=true
  url="$(resolve_production_health_url)"
  require_https_for_health_header "$url"
  if [[ -n "${PRODUCTION_HEALTH_ATTEMPTS:-}" ]]; then
    wait_for_http_attempts "$url" "$PRODUCTION_HEALTH_ATTEMPTS" "${HEALTH_REQUEST_TIMEOUT_SECONDS:-10}" "${POLL_INTERVAL_SECONDS:-10}" "Production health check"
    return
  fi
  local max_wait="${PRODUCTION_HEALTH_MAX_WAIT_SECONDS:-600}"
  local poll="${POLL_INTERVAL_SECONDS:-15}"
  wait_for_http "$url" "$max_wait" "$poll" "Production health check"
}

cmd_smoke_test() {
  require_var SMOKE_TEST_URL
  local max_wait="${SMOKE_TEST_MAX_WAIT_SECONDS:-600}"
  local poll="${POLL_INTERVAL_SECONDS:-15}"
  wait_for_http "$SMOKE_TEST_URL" "$max_wait" "$poll" "Smoke test"
}

remove_temp_file() {
  local path="${1:-}"
  if [[ -n "$path" ]]; then
    rm -f -- "$path"
  fi
}

wait_for_slot_state() {
  local desired_state="$1"
  local label="$2"
  local attempt slot_state error_file
  error_file="$(mktemp)"

  for attempt in $(seq 1 12); do
    if ! slot_state="$(az webapp show \
      --name "$WEBAPP_NAME" \
      --resource-group "$RESOURCE_GROUP" \
      --slot "$STAGING_SLOT" \
      --query state \
      --output tsv 2>"$error_file")"; then
      echo "::error::Failed to query slot '${STAGING_SLOT}' state for app '${WEBAPP_NAME}' (attempt ${attempt})"
      cat "$error_file"
      remove_temp_file "$error_file"
      return 1
    fi
    if [[ "$slot_state" == "$desired_state" ]]; then
      echo "${label}: slot '${STAGING_SLOT}' is ${desired_state}"
      remove_temp_file "$error_file"
      return 0
    fi
    sleep 10
  done

  echo "::error::Slot '${STAGING_SLOT}' for app '${WEBAPP_NAME}' did not reach ${desired_state} state in time (last: ${slot_state})"
  remove_temp_file "$error_file"
  return 1
}

cmd_slot_start() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  STAGING_SLOT="${STAGING_SLOT:-staging}"
  local slot_state error_file
  error_file="$(mktemp)"

  if ! slot_state="$(az webapp show \
    --name "$WEBAPP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --slot "$STAGING_SLOT" \
    --query state \
    --output tsv 2>"$error_file")"; then
    echo "::error::Failed to query slot '${STAGING_SLOT}' state for app '${WEBAPP_NAME}'"
    cat "$error_file"
    remove_temp_file "$error_file"
    exit 1
  fi
  if [[ "$slot_state" == "Running" ]]; then
    echo "Deploy slot '${STAGING_SLOT}' is already Running"
    remove_temp_file "$error_file"
    exit 0
  fi

  echo "Starting deploy slot '${STAGING_SLOT}' (zip deploy does not start a stopped slot on its own)"
  if ! az webapp start \
    --name "$WEBAPP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --slot "$STAGING_SLOT" 2>"$error_file"; then
    echo "::error::Failed to start slot '${STAGING_SLOT}' for app '${WEBAPP_NAME}'"
    cat "$error_file"
    remove_temp_file "$error_file"
    exit 1
  fi
  remove_temp_file "$error_file"
  wait_for_slot_state "Running" "Start deploy slot"
}

cmd_slot_stop() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  STAGING_SLOT="${STAGING_SLOT:-staging}"
  local slot_state error_file slot_name
  slot_name="$(printf '%s' "$STAGING_SLOT" | tr '[:upper:]' '[:lower:]')"
  if [[ -z "$slot_name" || "$slot_name" == "production" ]]; then
    echo "::error::staging-slot must be a non-production slot name."
    exit 1
  fi
  error_file="$(mktemp)"

  if ! slot_state="$(az webapp show \
    --name "$WEBAPP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --slot "$STAGING_SLOT" \
    --query state \
    --output tsv 2>"$error_file")"; then
    echo "::error::Failed to query slot '${STAGING_SLOT}' state for app '${WEBAPP_NAME}'"
    cat "$error_file"
    remove_temp_file "$error_file"
    exit 1
  fi
  if [[ "$slot_state" == "Stopped" ]]; then
    echo "Deploy slot '${STAGING_SLOT}' is already Stopped"
    remove_temp_file "$error_file"
    exit 0
  fi

  echo "Stopping deploy slot '${STAGING_SLOT}' to free App Service plan memory until the next release"
  if ! az webapp stop \
    --name "$WEBAPP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --slot "$STAGING_SLOT" 2>"$error_file"; then
    echo "::error::Failed to stop slot '${STAGING_SLOT}' for app '${WEBAPP_NAME}'"
    cat "$error_file"
    remove_temp_file "$error_file"
    exit 1
  fi
  remove_temp_file "$error_file"
  wait_for_slot_state "Stopped" "Stop deploy slot"
}

cmd_rollback_swap() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  local staging_slot="${STAGING_SLOT:-staging}"
  local target_slot="${TARGET_SLOT:-production}"
  if [[ -z "$staging_slot" || "${staging_slot,,}" == "production" ]]; then
    echo "::error::STAGING_SLOT must be a non-production slot name."
    exit 1
  fi
  swap_record_mark_rolled_back
  echo "Rolling back — swapping ${staging_slot} (previous production) back to ${target_slot}..."
  az webapp deployment slot swap \
    --name "$WEBAPP_NAME" \
    --resource-group "$RESOURCE_GROUP" \
    --slot "$staging_slot" \
    --target-slot "$target_slot"
  echo "Rollback swap submitted for ${WEBAPP_NAME}."
}

# The promote step records the swap request here before it calls ARM. The reconcile step
# reads it after a cancel or an unconfirmed result. RUNNER_TEMP is local to the job.
swap_state_file() {
  printf '%s' "${SWAP_STATE_FILE:-${RUNNER_TEMP:-/tmp}/slot-swap-state.env}"
}

write_swap_state() {
  local state_file
  state_file="$(swap_state_file)"
  {
    printf 'client_request_id=%s\n' "$1"
    printf 'swap_started_at=%s\n' "$2"
    printf 'poll_url=%s\n' "${3:-}"
    printf 'rejected=%s\n' "${4:-false}"
  } >"$state_file"
}

read_swap_state() {
  sed -n "s/^$1=//p" "$(swap_state_file)" | tail -n 1 | tr -d '\r'
}

# Print one word on stdout: succeeded, failed or unknown. Progress goes to stderr.
reconcile_swap_outcome() {
  local client_request_id="$1" swap_started_at="$2" poll_url="$3" max_wait="$4" poll_interval="$5"
  local work_dir deadline now remaining query_budget poll_budget token="" body_file status_file result=""
  work_dir="$(mktemp -d)"
  body_file="${work_dir}/poll-body"
  status_file="${work_dir}/poll-status"
  deadline=$(( $(monotonic_seconds) + max_wait ))
  token="$(timeout --signal=TERM "${max_wait}s" az account get-access-token --resource https://management.azure.com/ --query accessToken --output tsv 2>/dev/null || true)"

  while true; do
    if [[ -n "$poll_url" && -n "$token" ]]; then
      : >"$body_file"
      : >"$status_file"
      poll_budget=$(( deadline - $(monotonic_seconds) ))
      [[ "$poll_budget" -ge 1 ]] || poll_budget=1
      [[ "$poll_budget" -le 20 ]] || poll_budget=20
      curl -sS -L --connect-timeout 10 --max-time "$poll_budget" \
        -H "Authorization: Bearer ${token}" -H "Accept: application/json" \
        -o "$body_file" -w '%{http_code}' "$poll_url" >"$status_file" 2>/dev/null || true
      if [[ "$(cat "$status_file" 2>/dev/null || true)" == "200" ]]; then
        result="$(python3 - "$body_file" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        payload = json.load(handle)
except (OSError, json.JSONDecodeError):
    raise SystemExit(0)
if not isinstance(payload, dict):
    raise SystemExit(0)
status = payload.get("status")
if not status and isinstance(payload.get("properties"), dict):
    status = payload["properties"].get("status")
if not status:
    status = payload.get("state")
status = str(status or "").lower()
if status in ("succeeded", "success", "completed"):
    print("succeeded")
elif status in ("failed", "canceled", "cancelled"):
    print("failed")
PY
)"
      fi
    fi

    if [[ -z "$result" ]]; then
      # Bound the query by the time left so a stalled call cannot pass the deadline.
      query_budget=$(( deadline - $(monotonic_seconds) ))
      [[ "$query_budget" -ge 1 ]] || query_budget=1
      result="$(timeout --signal=TERM "${query_budget}s" az monitor activity-log list \
        --resource-group "$RESOURCE_GROUP" \
        --start-time "$(date -u -d "${swap_started_at} - 5 minutes" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "$swap_started_at")" \
        --max-events 200 \
        --output json 2>/dev/null | python3 -c '
import json
import sys

client_request_id = sys.argv[1]
try:
    events = json.load(sys.stdin)
except json.JSONDecodeError:
    raise SystemExit(0)
if not isinstance(events, list):
    raise SystemExit(0)
terminal = {"succeeded": "succeeded", "failed": "failed", "canceled": "failed", "cancelled": "failed"}
matching = set()
for event in events:
    operation = str((event.get("operationName") or {}).get("value") or "").lower().replace("/", "")
    if "slotsswap" not in operation:
        continue
    if (event.get("httpRequest") or {}).get("clientRequestId") == client_request_id:
        correlation = event.get("correlationId") or event.get("operationId")
        if correlation:
            matching.add(correlation)
found = []
for event in events:
    operation = str((event.get("operationName") or {}).get("value") or "").lower().replace("/", "")
    if "slotsswap" not in operation:
        continue
    if (event.get("correlationId") or event.get("operationId")) not in matching:
        continue
    status = event.get("status") or {}
    value = str(status.get("value") or status.get("localizedValue") or "").lower()
    if value in terminal:
        found.append((str(event.get("eventTimestamp") or ""), terminal[value]))
if found:
    print(max(found)[1])
' "$client_request_id" || true)"
    fi

    if [[ -n "$result" ]]; then
      rm -rf "$work_dir"
      printf '%s' "$result"
      return 0
    fi
    now="$(monotonic_seconds)"
    remaining=$(( deadline - now ))
    if [[ "$remaining" -le 0 ]]; then
      break
    fi
    echo "Waiting for the slot swap result (${remaining}s left)..." >&2
    [[ "$poll_interval" -le "$remaining" ]] || poll_interval="$remaining"
    sleep "$poll_interval"
  done
  rm -rf "$work_dir"
  printf 'unknown'
}

# Durable swap record: a web app tag, written before the ARM swap request.
# The runner can die after the request. The tag stays in Azure, so the scheduled recovery
# can find it later. A tag does not restart the app. An app setting would restart it.
swap_record_tag() {
  printf 'github-actions-swap-record'
}

swap_record_read_value() {
  jq -r --arg key "$(swap_record_tag)" '.tags[$key] // empty' "$SLOT_LOCK_BODY"
}

is_valid_swap_request_id() {
  [[ "${1:-}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

is_valid_utc_timestamp() {
  local ts="${1:-}"
  [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
  python3 - "$ts" <<'PY' >/dev/null 2>&1
import datetime, sys
datetime.datetime.strptime(sys.argv[1], "%Y-%m-%dT%H:%M:%SZ")
PY
}

# Writes the record and reads it back. Refuses to overwrite an existing record.
# The caller must not start a swap when this fails.
swap_record_write() {
  local request_id="$1" started_at="$2" value existing payload http stored
  if ! is_valid_swap_request_id "$request_id" || ! is_valid_utc_timestamp "$started_at"; then
    echo "::error::Invalid durable swap record values (request_id='${request_id}', started_at='${started_at}'). No swap was started."
    exit 1
  fi
  value="${request_id}|${started_at}"
  slot_lock_read || exit 1
  existing="$(swap_record_read_value)"
  if [[ -n "$existing" ]]; then
    rm -f "$SLOT_LOCK_BODY"
    echo "::error::An unresolved durable swap record already exists for ${WEBAPP_NAME} (${existing}). Reconcile or clear it before starting a new promotion."
    exit 1
  fi
  payload="$(jq -cn --arg key "$(swap_record_tag)" --arg value "$value" \
    --slurpfile body "$SLOT_LOCK_BODY" \
    '{tags: ((($body[0].tags) // {}) + {($key): $value})}')"
  rm -f "$SLOT_LOCK_BODY"
  http="$(slot_lock_patch "$payload")"
  if [[ "$http" != 2* ]]; then
    echo "::error::Could not write the durable swap record (HTTP ${http}). No swap was started."
    exit 1
  fi
  slot_lock_read || exit 1
  stored="$(swap_record_read_value)"
  rm -f "$SLOT_LOCK_BODY"
  if [[ "$stored" != "$value" ]]; then
    echo "::error::The durable swap record did not persist. No swap was started."
    exit 1
  fi
}

# Marks an active durable swap record as rolled-back before the rollback swap runs.
# Refuses if a rollback was already recorded. Fails closed if the marker cannot be persisted,
# so a later cleanup failure or runner loss cannot trigger a second rollback.
swap_record_mark_rolled_back() {
  local existing target payload http stored
  slot_lock_read || exit 1
  existing="$(swap_record_read_value)"
  if [[ -z "$existing" ]]; then
    rm -f "$SLOT_LOCK_BODY"
    return 0
  fi
  if [[ "$existing" == rolled-back\|* ]]; then
    rm -f "$SLOT_LOCK_BODY"
    echo "::error::A rollback was already recorded for ${WEBAPP_NAME} (${existing}). Refusing to roll back a second time. Check ${WEBAPP_NAME} manually and clear the durable swap record once verified."
    exit 1
  fi
  target="rolled-back|${existing}"
  payload="$(jq -cn --arg key "$(swap_record_tag)" --arg value "$target" \
    --slurpfile body "$SLOT_LOCK_BODY" \
    '{tags: ((($body[0].tags) // {}) + {($key): $value})}')"
  rm -f "$SLOT_LOCK_BODY"
  http="$(slot_lock_patch "$payload")"
  if [[ "$http" != 2* ]]; then
    echo "::error::Could not mark the durable swap record as rolled back (HTTP ${http}). No rollback was started."
    exit 1
  fi
  slot_lock_read || exit 1
  stored="$(swap_record_read_value)"
  rm -f "$SLOT_LOCK_BODY"
  if [[ "$stored" != "$target" ]]; then
    echo "::error::The rolled-back marker did not persist on the durable swap record. No rollback was started."
    exit 1
  fi
}

# Removes the record. A leftover record is safe: active records reconcile again, and
# rolled-back records block a second rollback until cleared.
swap_record_clear() {
  local payload http
  if ! slot_lock_read; then
    echo "::warning::Could not read web app tags to clear the durable swap record."
    return 1
  fi
  if [[ -z "$(swap_record_read_value)" ]]; then
    rm -f "$SLOT_LOCK_BODY"
    return 0
  fi
  payload="$(jq -cn --arg key "$(swap_record_tag)" --slurpfile body "$SLOT_LOCK_BODY" \
    '{tags: ((($body[0].tags) // {}) | del(.[$key]))}')"
  rm -f "$SLOT_LOCK_BODY"
  http="$(slot_lock_patch "$payload")"
  if [[ "$http" != 2* ]]; then
    echo "::warning::Could not clear the durable swap record (HTTP ${http})."
    return 1
  fi
  return 0
}

cmd_swap_record_clear() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  swap_record_clear
}

# Scheduled recovery. Reads the durable record, then runs the same reconcile as the promote job.
# With no record, it does nothing. The record stays until the outcome is confirmed.
cmd_recover_recorded_swap() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  local value request_id started_at
  slot_lock_read || exit 1
  value="$(swap_record_read_value)"
  rm -f "$SLOT_LOCK_BODY"
  if [[ -z "$value" ]]; then
    echo "No durable swap record for ${WEBAPP_NAME}. Nothing to recover."
    return 0
  fi
  if [[ "$value" == rolled-back\|* ]]; then
    echo "::error::A rollback was already recorded for ${WEBAPP_NAME} (${value}), so scheduled recovery will not roll back again. Check ${WEBAPP_NAME} manually and clear the durable swap record once verified."
    exit 1
  fi
  request_id="${value%%|*}"
  started_at="${value#*|}"
  if [[ -z "$request_id" || -z "$started_at" || "$started_at" == "$value" || "$started_at" == *"|"* ]] \
    || ! is_valid_swap_request_id "$request_id" \
    || ! is_valid_utc_timestamp "$started_at"; then
    echo "::error::The durable swap record for ${WEBAPP_NAME} is malformed. Check the app manually."
    exit 1
  fi
  printf 'client_request_id=%s\nswap_started_at=%s\npoll_url=\nrejected=false\n' \
    "$request_id" "$started_at" >"$(swap_state_file)"
  echo "Recovering the recorded slot swap ${request_id} (started ${started_at}) for ${WEBAPP_NAME}."
  cmd_reconcile_swap
}

# Run after a cancel or an unconfirmed result. It reads the real swap outcome from Azure.
# If the swap completed and production is unhealthy, it swaps back. It never guesses.
cmd_reconcile_swap() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  local state_file
  state_file="$(swap_state_file)"
  if [[ ! -s "$state_file" ]]; then
    echo "No slot swap request was recorded on this runner. Nothing to reconcile."
    return 0
  fi
  local client_request_id swap_started_at poll_url
  client_request_id="$(read_swap_state client_request_id)"
  swap_started_at="$(read_swap_state swap_started_at)"
  poll_url="$(read_swap_state poll_url)"
  if [[ -z "$client_request_id" || -z "$swap_started_at" ]]; then
    echo "::error::The recorded slot swap state is incomplete. Check ${WEBAPP_NAME} manually."
    exit 1
  fi
  if [[ "$(read_swap_state rejected)" == "true" ]]; then
    echo "Azure refused the slot swap request. No swap started. Nothing to reconcile."
    swap_record_clear
    return 0
  fi
  local max_wait="${RECONCILE_MAX_WAIT_SECONDS:-150}"
  # The workflow passes production-health-max-wait-seconds, so a slow start gets the same
  # window as the normal check and is not swapped back by mistake.
  local health_wait="${RECONCILE_HEALTH_WAIT_SECONDS:-${PRODUCTION_HEALTH_MAX_WAIT_SECONDS:-600}}"
  local poll_interval="${POLL_INTERVAL_SECONDS:-15}"
  local name
  for name in max_wait health_wait poll_interval; do
    if ! [[ "${!name}" =~ ^[1-9][0-9]*$ ]]; then
      echo "::error::${name} must be a positive integer (got '${!name}')."
      exit 1
    fi
  done

  echo "Reconciling the slot swap request ${client_request_id} for ${WEBAPP_NAME}..."
  local outcome
  outcome="$(reconcile_swap_outcome "$client_request_id" "$swap_started_at" "$poll_url" "$max_wait" "$poll_interval")"
  case "$outcome" in
    failed)
      echo "Azure reports that the slot swap did not complete. Production was not changed. No rollback is needed."
      swap_record_clear
      return 0
      ;;
    succeeded)
      echo "Azure confirms that the slot swap completed. Checking production health..."
      if (PRODUCTION_HEALTH_MAX_WAIT_SECONDS="$health_wait"; cmd_production_health); then
        echo "Production is healthy after the swap. No rollback is needed."
        swap_record_clear
        return 0
      fi
      echo "::warning::Production is unhealthy after the swap. Rolling back."
      cmd_rollback_swap
      # cmd_rollback_swap marked the durable record as rolled-back before swapping, so even if
      # clearing the tag fails here, a later recovery run refuses to roll back a second time.
      swap_record_clear || true
      if (PRODUCTION_HEALTH_MAX_WAIT_SECONDS="$health_wait"; cmd_production_health); then
        echo "Production is healthy after the rollback."
      else
        echo "::error::Production is still unhealthy after the rollback. Check ${WEBAPP_NAME} manually."
      fi
      echo "::error::The slot swap was rolled back because the run ended before production was verified."
      exit 1
      ;;
    *)
      echo "::error::Could not confirm the slot swap result within ${max_wait}s. No rollback was done. Check the production and ${STAGING_SLOT:-staging} slots of ${WEBAPP_NAME} manually."
      exit 1
      ;;
  esac
}

cmd_promote() {
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  rm -f -- "$(swap_state_file)"
  local staging_slot="${STAGING_SLOT:-staging}"
  local target_slot="${TARGET_SLOT:-production}"
  local max_wait="${PROMOTION_MAX_WAIT_SECONDS:-900}"
  local poll_interval="${POLL_INTERVAL_SECONDS:-15}"
  local swap_request_timeout="${SWAP_REQUEST_TIMEOUT_SECONDS:-60}"
  if ! [[ "$swap_request_timeout" =~ ^[1-9][0-9]*$ ]]; then
    echo "::error::SWAP_REQUEST_TIMEOUT_SECONDS must be a positive integer (got '${swap_request_timeout}')."
    exit 1
  fi

  local site_id access_token
  site_id="$(az webapp show --name "$WEBAPP_NAME" --resource-group "$RESOURCE_GROUP" --query id --output tsv)"
  access_token="$(az account get-access-token --resource https://management.azure.com/ --query accessToken --output tsv)"
  if [[ -z "$site_id" || -z "$access_token" ]]; then
    echo "::error::Could not prepare an authenticated ARM slot-swap request for ${WEBAPP_NAME}."
    exit 1
  fi

  local swap_url swap_body auth_header work_dir
  swap_url="https://management.azure.com${site_id}/slots/${staging_slot}/slotsswap?api-version=2024-11-01"
  swap_body="{\"targetSlot\":\"${target_slot}\",\"preserveVnet\":true}"
  auth_header="Authorization: Bearer ${access_token}"
  work_dir="$(mktemp -d)"
  trap 'rm -rf "$work_dir"' EXIT

  local deadline_monotonic=0
  remaining_seconds() {
    local now
    now="$(monotonic_seconds)"
    if [[ "$deadline_monotonic" -le "$now" ]]; then
      echo 0
    else
      echo $((deadline_monotonic - now))
    fi
  }

  local swap_started_at="" swap_lookback_at="" client_request_id="" poll_url=""
  local curl_status=0 http_status=""

  operation_status() {
    if [[ -z "$poll_url" ]]; then
      return 0
    fi
    local poll_status poll_curl_status=0 poll_timeout remaining
    remaining="$(remaining_seconds)"
    [[ "$remaining" -gt 0 ]] || return 0
    poll_timeout=30
    [[ "$poll_timeout" -le "$remaining" ]] || poll_timeout="$remaining"
    : >"$work_dir/poll-body"
    : >"$work_dir/poll-status"
    : >"$work_dir/poll-error"
    curl -sS -L \
      --connect-timeout 10 \
      --max-time "$poll_timeout" \
      -H "$auth_header" \
      -H "Accept: application/json" \
      -o "$work_dir/poll-body" \
      -w '%{http_code}' \
      "$poll_url" >"$work_dir/poll-status" 2>"$work_dir/poll-error" || poll_curl_status=$?
    poll_status="$(cat "$work_dir/poll-status" 2>/dev/null || true)"
    if [[ "$poll_curl_status" -ne 0 || "$poll_status" != "200" ]]; then
      return 0
    fi
    python3 - "$work_dir/poll-body" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        payload = json.load(handle)
except (OSError, json.JSONDecodeError):
    raise SystemExit(0)

if not isinstance(payload, dict):
    raise SystemExit(0)

status = payload.get("status")
if not status and isinstance(payload.get("properties"), dict):
    status = payload["properties"].get("status")
if not status:
    status = payload.get("state")
if status:
    print(str(status).lower())
PY
  }

  activity_status() {
    local activity_file="$work_dir/activity.json"
    local remaining
    remaining="$(remaining_seconds)"
    [[ "$remaining" -gt 0 ]] || return 0
    : >"$activity_file"
    if ! timeout --signal=TERM "${remaining}s" az monitor activity-log list \
      --resource-group "$RESOURCE_GROUP" \
      --start-time "$swap_lookback_at" \
      --max-events 200 \
      --output json >"$activity_file" 2>"$work_dir/activity-error"; then
      return 0
    fi
    python3 - "$activity_file" "$client_request_id" "$swap_started_at" <<'PY'
import json
import sys
from datetime import datetime, timezone

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        events = json.load(handle)
except (OSError, json.JSONDecodeError):
    raise SystemExit(0)

if not isinstance(events, list):
    raise SystemExit(0)

terminal_statuses = {"succeeded", "failed", "canceled", "cancelled"}
expected_client_request_id = sys.argv[2]
request_started_at = sys.argv[3]

def timestamp(value):
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (AttributeError, ValueError):
        return datetime.min.replace(tzinfo=timezone.utc)

def event_status(event):
    status = event.get("status") or {}
    return str(status.get("value") or status.get("localizedValue") or "").lower()

def correlation_id(event):
    return event.get("correlationId") or event.get("operationId") or ""

swap_events = []
for event in events:
    operation = event.get("operationName") or {}
    operation_name = str(operation.get("value") or "").lower()
    if "slotsswap" not in operation_name.replace("/", ""):
        continue
    event["normalized_timestamp"] = timestamp(event.get("eventTimestamp"))
    event["normalized_status"] = event_status(event)
    swap_events.append(event)

if not swap_events:
    raise SystemExit(0)

matching_correlations = {
    correlation_id(event)
    for event in swap_events
    if (event.get("httpRequest") or {}).get("clientRequestId") == expected_client_request_id
    and correlation_id(event)
}

if matching_correlations:
    candidates = [
        event
        for event in swap_events
        if correlation_id(event) in matching_correlations
        and event["normalized_status"] in terminal_statuses
        and event["normalized_timestamp"] >= timestamp(request_started_at)
    ]
    if candidates:
        print(max(candidates, key=lambda event: event["normalized_timestamp"])["normalized_status"])
    raise SystemExit(0)
PY
  }

  wait_for_swap() {
    local current_status="" current_activity_status=""
    while [[ "$(remaining_seconds)" -gt 0 ]]; do
      current_status="$(operation_status)"

      case "$current_status" in
        succeeded | success | completed)
          echo "Azure confirmed the slot swap completed."
          return 0
          ;;
        failed | canceled | cancelled)
          echo "::error::Azure reported that the slot swap failed for ${WEBAPP_NAME}."
          cat "$work_dir/poll-body" 2>/dev/null || true
          return 1
          ;;
      esac

      current_activity_status="$(activity_status)"
      case "$current_activity_status" in
        succeeded | success | completed)
          echo "Azure activity logs confirmed the slot swap completed."
          return 0
          ;;
        failed | canceled | cancelled)
          echo "::error::Azure activity logs reported that the slot swap failed for ${WEBAPP_NAME}."
          return 1
          ;;
      esac

      local remaining sleep_seconds
      remaining="$(remaining_seconds)"
      [[ "$remaining" -gt 0 ]] || break
      sleep_seconds="$poll_interval"
      [[ "$sleep_seconds" -le "$remaining" ]] || sleep_seconds="$remaining"
      echo "Waiting for Azure to complete the slot swap ($((max_wait - remaining))s / ${max_wait}s)..."
      sleep "$sleep_seconds"
    done

    if [[ -s "$work_dir/activity-error" ]]; then
      echo "::warning::Azure activity-log reconciliation queries failed."
      sed -n '1,5p' "$work_dir/activity-error"
    fi
    echo "::error::The slot-swap request for ${WEBAPP_NAME} has no confirmed terminal result within the ${max_wait}s deadline. No retry was attempted because Azure may have completed the swap."
    return 2
  }

  submit_swap_request() {
    local request_timeout remaining
    curl_status=0
    swap_started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    swap_lookback_at="$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)"
    client_request_id="$(python3 -c 'import uuid; print(uuid.uuid4())')"
    remaining="$(remaining_seconds)"
    if [[ "$remaining" -le 0 ]]; then
      curl_status=124
      return 0
    fi
    # The durable record must exist before the ARM request. If one already exists or the write fails, no swap starts.
    swap_record_write "$client_request_id" "$swap_started_at"
    remaining="$(remaining_seconds)"
    if [[ "$remaining" -le 0 ]]; then
      swap_record_clear || true
      curl_status=124
      return 0
    fi
    # Record the request on the runner before the call so a cancel can be reconciled.
    write_swap_state "$client_request_id" "$swap_started_at" ""
    request_timeout="$swap_request_timeout"
    [[ "$request_timeout" -le "$remaining" ]] || request_timeout="$remaining"

    : >"$work_dir/response-headers"
    : >"$work_dir/response-body"
    : >"$work_dir/response-status"
    : >"$work_dir/response-error"
    curl -sS \
      --connect-timeout 15 \
      --max-time "$request_timeout" \
      -X POST \
      -H "$auth_header" \
      -H "x-ms-client-request-id: ${client_request_id}" \
      -H "Content-Type: application/json" \
      -H "Accept: application/json" \
      --data "$swap_body" \
      -D "$work_dir/response-headers" \
      -o "$work_dir/response-body" \
      -w '%{http_code}' \
      "$swap_url" >"$work_dir/response-status" 2>"$work_dir/response-error" || curl_status=$?

    http_status="$(cat "$work_dir/response-status" 2>/dev/null || true)"
    [[ -n "$http_status" ]] || http_status=000
    poll_url="$(awk -F': ' 'tolower($1) == "azure-asyncoperation" { gsub("\r", "", $2); print $2 }' "$work_dir/response-headers" | tail -n 1)"
    if [[ -z "$poll_url" ]]; then
      poll_url="$(awk -F': ' 'tolower($1) == "location" { gsub("\r", "", $2); print $2 }' "$work_dir/response-headers" | tail -n 1)"
    fi
    if [[ "$poll_url" == /* ]]; then
      poll_url="https://management.azure.com${poll_url}"
    fi
    # An HTTP 4xx answer means Azure refused the request, so no swap started.
    local rejected=false
    [[ "$http_status" =~ ^4[0-9][0-9]$ ]] && rejected=true
    write_swap_state "$client_request_id" "$swap_started_at" "$poll_url" "$rejected"
  }

  deadline_monotonic=$(( $(monotonic_seconds) + max_wait ))
  echo "Submitting non-blocking ARM slot swap for ${WEBAPP_NAME} ${staging_slot} -> ${target_slot}..."
  submit_swap_request

  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
      echo "client-request-id=${client_request_id}"
      echo "swap-started-at=${swap_started_at}"
    } >>"$GITHUB_OUTPUT"
  fi

  if [[ "$curl_status" -ne 0 || "$http_status" == "000" ]]; then
    echo "The ARM request did not return cleanly (curl exit ${curl_status}). Checking Azure before deciding whether the swap completed..."
    set +e
    wait_for_swap
    WAIT_STATUS=$?
    set -e
    exit "$WAIT_STATUS"
  fi

  if [[ "$http_status" =~ ^2[0-9][0-9]$ ]]; then
    if [[ "$http_status" == "200" && -z "$poll_url" ]]; then
      echo "Azure accepted and completed the slot swap."
      exit 0
    fi
    set +e
    wait_for_swap
    WAIT_STATUS=$?
    set -e
    exit "$WAIT_STATUS"
  fi

  if [[ "$http_status" == "409" ]] && grep -Eqi 'another operation is in progress|04026' "$work_dir/response-body"; then
    echo "::error::Azure reports another slot operation is in progress (HTTP 409 / 04026). The workflow will not retry or infer success because that could reverse an external or earlier swap. Reconcile the active operation before rerunning."
    cat "$work_dir/response-body" 2>/dev/null || true
    cat "$work_dir/response-error" 2>/dev/null || true
    exit 1
  fi

  echo "::error::Slot swap request failed for ${WEBAPP_NAME} with HTTP ${http_status}."
  cat "$work_dir/response-body" 2>/dev/null || true
  cat "$work_dir/response-error" 2>/dev/null || true
  exit 1
}

cmd_deploy_busy() {
  local raw file status count
  if [[ -z "${DEPLOY_WORKFLOWS:-}" ]]; then
    echo "::error::Set deploy-workflows so the stop can see an active deploy."
    exit 1
  fi
  if [[ -z "${GH_TOKEN:-}" ]]; then
    echo "::error::GH_TOKEN is not set."
    exit 1
  fi
  IFS=',' read -ra files <<< "$DEPLOY_WORKFLOWS"
  for raw in "${files[@]}"; do
    file="${raw#"${raw%%[![:space:]]*}"}"
    file="${file%"${file##*[![:space:]]}"}"
    [[ -n "$file" ]] || continue
    for status in queued in_progress waiting requested pending; do
      count="$(gh api "repos/${GITHUB_REPOSITORY}/actions/workflows/${file}/runs?status=${status}&per_page=1" --jq '.total_count')"
      if [[ "${count}" != "0" ]]; then
        echo "A deploy is active. ${file} has a ${status} run."
        exit 2
      fi
    done
  done
  echo "No named deploy is queued or running."
}

slot_lock_tag() {
  printf 'github-actions-slot-lock'
}

slot_lock_owner() {
  local owner
  if [[ -n "${LOCK_OWNER:-}" ]]; then
    owner="$LOCK_OWNER"
  else
    owner="${GITHUB_RUN_ID:-}:${GITHUB_RUN_ATTEMPT:-1}:${GITHUB_JOB:-}"
  fi
  if [[ -z "$owner" || "$owner" == ":"* ]]; then
    echo "::error::Set LOCK_OWNER to a unique id for this job."
    exit 1
  fi
  printf '%s' "$owner"
}

slot_lock_read() {
  local site_id token url header_file body_file etag
  require_var WEBAPP_NAME
  require_var RESOURCE_GROUP
  site_id="$(az webapp show --name "$WEBAPP_NAME" --resource-group "$RESOURCE_GROUP" --query id --output tsv)" || return 1
  token="$(az account get-access-token --resource https://management.azure.com/ --query accessToken --output tsv)" || return 1
  if [[ -z "$site_id" || -z "$token" ]]; then
    echo "::error::Could not read the web app for the slot lock."
    return 1
  fi
  url="https://management.azure.com${site_id}?api-version=2024-11-01"
  header_file="$(mktemp)"
  body_file="$(mktemp)"
  if ! curl --silent --show-error --fail \
    -D "$header_file" \
    -o "$body_file" \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: application/json" \
    "$url"; then
    rm -f "$header_file" "$body_file"
    echo "::error::Could not read web app tags for the slot lock."
    return 1
  fi
  etag="$(sed -n 's/\r$//; s/^[Ee][Tt][Aa][Gg]:[[:space:]]*//p' "$header_file" | head -n 1)"
  rm -f "$header_file"
  if [[ -z "$etag" ]]; then
    rm -f "$body_file"
    echo "::error::The web app response did not include an ETag."
    return 1
  fi
  SLOT_LOCK_URL="$url"
  SLOT_LOCK_TOKEN="$token"
  SLOT_LOCK_ETAG="$etag"
  SLOT_LOCK_BODY="$body_file"
}

slot_lock_value() {
  local body="$1"
  jq -r --arg key "$(slot_lock_tag)" '.tags[$key] // empty' "$body"
}

slot_lock_held_by_us() {
  local value="$1"
  local owner
  owner="$(slot_lock_owner)"
  [[ "$value" == "${owner}:"* ]]
}

slot_lock_is_stale() {
  local value="$1"
  local epoch now stale_seconds age
  stale_seconds="${LOCK_STALE_SECONDS:-21600}"
  epoch="${value##*:}"
  if [[ ! "$epoch" =~ ^[0-9]+$ ]]; then
    return 0
  fi
  now="$(date +%s)"
  age=$((now - epoch))
  [[ "$age" -gt "$stale_seconds" ]]
}

slot_lock_patch() {
  local payload http err_file
  payload="$1"
  err_file="$(mktemp)"
  # Microsoft.Web/sites rejects concrete If-Match ETags on tag-only PATCH (HTTP 412).
  # If-Match: * only requires the resource to exist; it is not compare-and-swap.
  # Callers must verify ownership with a read after a successful write.
  http="$(curl --silent --show-error \
    -o "$err_file" \
    -w "%{http_code}" \
    -X PATCH \
    -H "Authorization: Bearer ${SLOT_LOCK_TOKEN}" \
    -H "Content-Type: application/json" \
    -H "If-Match: *" \
    -d "$payload" \
    "$SLOT_LOCK_URL")" || true
  rm -f "$err_file"
  printf '%s' "$http"
}

cmd_lock_acquire() {
  local wait_seconds deadline now value owner payload http key
  wait_seconds="${LOCK_WAIT_SECONDS:-180}"
  if [[ ! "$wait_seconds" =~ ^[0-9]+$ ]]; then
    echo "::error::LOCK_WAIT_SECONDS must be a non-negative integer."
    exit 1
  fi
  key="$(slot_lock_tag)"
  owner="$(slot_lock_owner)"
  deadline=$(( $(date +%s) + wait_seconds ))
  while true; do
    slot_lock_read
    value="$(slot_lock_value "$SLOT_LOCK_BODY")"
    now="$(date +%s)"
    if [[ -z "$value" || $(slot_lock_held_by_us "$value" && echo yes || echo no) == yes || $(slot_lock_is_stale "$value" && echo yes || echo no) == yes ]]; then
      payload="$(jq -c --arg key "$key" --arg value "${owner}:${now}" '
        {tags: ((.tags // {}) + {($key): $value})}
      ' "$SLOT_LOCK_BODY")"
      http="$(slot_lock_patch "$payload")"
      rm -f "$SLOT_LOCK_BODY"
      if [[ "$http" == "200" || "$http" == "201" ]]; then
        # Confirm we still own the tag; another writer can win under If-Match: *.
        slot_lock_read
        value="$(slot_lock_value "$SLOT_LOCK_BODY")"
        rm -f "$SLOT_LOCK_BODY"
        if slot_lock_held_by_us "$value"; then
          echo "Acquired the slot lock."
          exit 0
        fi
        echo "Lost the slot lock race after PATCH; retrying."
      elif [[ "$http" != "412" ]]; then
        echo "::error::Could not write the slot lock. HTTP ${http}."
        exit 1
      fi
    else
      rm -f "$SLOT_LOCK_BODY"
    fi
    if [[ "$now" -ge "$deadline" ]]; then
      echo "The slot lock is held by another run."
      exit 2
    fi
    sleep 5
  done
}

cmd_lock_release() {
  local value payload http key
  key="$(slot_lock_tag)"
  slot_lock_read
  value="$(slot_lock_value "$SLOT_LOCK_BODY")"
  if ! slot_lock_held_by_us "$value"; then
    rm -f "$SLOT_LOCK_BODY"
    echo "This run does not hold the slot lock."
    exit 0
  fi
  payload="$(jq -c --arg key "$key" '
    {tags: ((.tags // {}) | del(.[$key]))}
  ' "$SLOT_LOCK_BODY")"
  http="$(slot_lock_patch "$payload")"
  rm -f "$SLOT_LOCK_BODY"
  if [[ "$http" == "200" || "$http" == "201" ]]; then
    # Re-read: if another owner holds the lock, leave their value alone.
    slot_lock_read
    value="$(slot_lock_value "$SLOT_LOCK_BODY")"
    rm -f "$SLOT_LOCK_BODY"
    if [[ -n "$value" ]] && ! slot_lock_held_by_us "$value"; then
      echo "Released the slot lock; another run holds it now."
      exit 0
    fi
    if slot_lock_held_by_us "$value"; then
      echo "::error::The slot lock is still held by this run after release."
      exit 1
    fi
    echo "Released the slot lock."
    exit 0
  fi
  if [[ "$http" == "412" ]]; then
    echo "::error::The slot lock changed before it could be released."
    exit 1
  fi
  echo "::error::Could not release the slot lock. HTTP ${http}."
  exit 1
}

usage() {
  echo "Usage: $0 {autoswap-check|warmup-settings-check|health-header-load|slot-start|slot-stop|staging-health|promote|production-health|smoke-test|rollback-swap|reconcile-swap|swap-record-clear|recover-recorded-swap|lock-acquire|lock-release|deploy-busy}" >&2
  exit 1
}

main() {
  [[ $# -eq 1 ]] || usage
  case "$1" in
    autoswap-check) cmd_autoswap_check ;;
    warmup-settings-check) cmd_warmup_settings_check ;;
    health-header-load) cmd_health_header_load ;;
    slot-start) cmd_slot_start ;;
    slot-stop) cmd_slot_stop ;;
    staging-health) cmd_staging_health ;;
    promote) cmd_promote ;;
    production-health) cmd_production_health ;;
    smoke-test) cmd_smoke_test ;;
    rollback-swap) cmd_rollback_swap ;;
    reconcile-swap) cmd_reconcile_swap ;;
    swap-record-clear) cmd_swap_record_clear ;;
    recover-recorded-swap) cmd_recover_recorded_swap ;;
    lock-acquire) cmd_lock_acquire ;;
    lock-release) cmd_lock_release ;;
    deploy-busy) cmd_deploy_busy ;;
    *) usage ;;
  esac
}

# Sourcing the script (the swap record tests do) loads the functions without running a command.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
