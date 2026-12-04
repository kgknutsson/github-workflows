# Azure App Service slot promotion (reusable workflow)

Reusable workflow: `.github/workflows/azure-app-service-slot-promotion.yml`

Promotion logic lives in `.github/scripts/azure-app-service-slot-promotion.sh`.

For recovery metadata, cron wrappers, and guard patterns see [slot-swap-guards-and-recovery.md](slot-swap-guards-and-recovery.md).

## Caller contract

| Requirement | Detail |
|-------------|--------|
| GitHub Environment | Pass required input `environment` (for example `prod`). The reusable job binds it for approval gates. OIDC secrets `CLIENT_ID`, `TENANT_ID`, `SUBSCRIPTION_ID` must exist on that environment. |
| Azure RBAC | Identity can deploy to the staging slot and run `Microsoft.Web/sites/slots/slotsswap/action`. |
| Terraform | `auto_swap_slot_name` must be **disabled** on the staging slot. AutoSwap drift fails preflight. |
| Runner | `runner` defaults to `ubuntu-latest`. A private health endpoint needs a label for a runner that can reach the app. |
| Health | Staging health must pass before ARM swap. Production health runs after swap. Configure `health-check-url` or `health-check-path` / App Service `healthCheckPath`. |
| Pinning | Pin the reusable workflow ref **and** pass the same ref in `scripts-ref` (for example `dev` or `v4`). |
| Slot lifecycle | Optional `manage_deploy_slot_lifecycle: true` starts the staging slot before deploy or health checks and stops it after production health passes. |
| Warmup settings | Optional. Set `swap-warmup-ping-path` to read warmup app settings on both slots and fail before swap on mismatch. Empty inputs keep the previous behavior. |


## Authenticated health checks

Some apps protect the health path with a header, for example `x-readiness-token`. Set `health-check-header-name` to send that header on the staging health check and the production health check. The smoke test never receives the header. The workflow refuses to send the header over a URL that is not `https`.

The header value comes from one of these sources, in this order:

1. The `HEALTH_CHECK_HEADER_VALUE` secret.
2. The Key Vault secret named in `health-check-header-key-vault-secret`. The job reads it after Azure login. The vault is `health-check-header-key-vault-name`, or the `AZURE_KEY_VAULT_NAME` secret when that input is empty. The Azure identity needs the `Key Vault Secrets User` role on the vault.

The job masks the value and passes it to the later steps through `GITHUB_ENV`. The value is not an output. Empty `health-check-header-name` sends no header and keeps the previous behavior.

```yaml
    with:
      health-check-path: /api/readiness
      production-health-check-path: /api/readiness
      health-check-header-name: x-readiness-token
      health-check-header-key-vault-secret: slot-swap-health-token
```

## Swap warmup settings

Azure slot swap pings every worker. The default ping path is `/`. A path that queries a database can miss the ping deadline. The platform error is `the 'staging' slot did not respond to http ping`.

Set these application settings in Terraform or equivalent platform config. Make each setting sticky on the production slot and on the staging slot. Do not set them with `az webapp config appsettings set` during deploy. That command restarts the app and makes the swap slower.

| Setting | Example | Purpose |
|---------|---------|---------|
| `WEBSITE_SWAP_WARMUP_PING_PATH` | `/api/health/live` | Path the platform pings during swap. |
| `WEBSITE_SWAP_WARMUP_PING_STATUSES` | `200` | HTTP statuses that count as a successful ping. |
| `WEBSITE_WARMUP_PATH` | `/api/health/live` | Path a worker requests while it warms up. |

`/api/health/live` is an example of process liveness. It does not query the database. Callers choose their own fast path. Do not point the ping at a readiness path that queries the database.

Allow the App Service service tag on both slots. The IP restriction uses `service_tag` `AppService` and action Allow. Slot swap can leave each slot with the other slot's rules. A default deny without this allow rule blocks the platform ping.

Set the App Service health check path to the liveness path. A database failure must not evict workers. A public edge probe, such as Front Door, can stay on the readiness path. Set the worker count and the health check path in platform config. This workflow does not write them.

| Input | Default | Behavior |
|-------|---------|----------|
| `swap-warmup-ping-path` | empty | When set, read `WEBSITE_SWAP_WARMUP_PING_PATH` on the production slot and the staging slot. Fail before swap when the value does not match. When empty, skip the check. |
| `swap-warmup-ping-statuses` | empty | Expected `WEBSITE_SWAP_WARMUP_PING_STATUSES` when the ping path input is set. Empty means `200`. |
| `warmup-path` | empty | When set together with the ping path, also require `WEBSITE_WARMUP_PATH` on both slots. When empty, this workflow does not read that setting. |

The check uses `az webapp config appsettings list` only. It does not write application settings and it does not restart the app.

Pass the same ref in `scripts-ref` as the reusable workflow ref.

```yaml
    with:
      swap-warmup-ping-path: /api/health/live
      warmup-path: /api/health/live
      scripts-ref: dev
```

Omit `swap-warmup-ping-statuses` to expect `200`. `azure-webapp-zip-deploy.yml` does not swap slots and does not read these settings. The inline swap in `terraform-java-app-service.yml` does not read these settings. Set the platform config for those paths in the caller repository.

## Example caller (promote only)

Use when the caller already deployed to the staging slot:

```yaml
jobs:
  promote:
    needs: build
    permissions:
      id-token: write
      contents: read
    uses: kgknutsson/github-workflows/.github/workflows/azure-app-service-slot-promotion.yml@dev
    with:
      environment: prod
      webapp-name: ${{ vars.WEBAPP_NAME }}
      resource-group: ${{ vars.RESOURCE_GROUP }}
      health-check-path: /api/health
      scripts-ref: dev
    secrets:
      CLIENT_ID: ${{ secrets.CLIENT_ID }}
      TENANT_ID: ${{ secrets.TENANT_ID }}
      SUBSCRIPTION_ID: ${{ secrets.SUBSCRIPTION_ID }}
```

## Example caller (deploy package + promote)

Build and upload the package in one job. The promotion job downloads the artifact (fresh runner).

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - run: ./mvnw -DskipTests package
      - uses: actions/upload-artifact@v4
        with:
          name: app-package
          path: target/*.jar

  release:
    needs: build
    permissions:
      id-token: write
      contents: read
    uses: kgknutsson/github-workflows/.github/workflows/azure-app-service-slot-promotion.yml@dev
    with:
      environment: prod
      webapp-name: ${{ vars.WEBAPP_NAME }}
      resource-group: ${{ vars.RESOURCE_GROUP }}
      package-artifact-name: app-package
      package-artifact-filename: myapp.jar
      health-check-path: /actuator/health
      promotion-max-wait-seconds: 900
      smoke-test-url: https://example.com/api/health
      scripts-ref: dev
    secrets: inherit
```

## Failure behavior

- **409 / 04026**: Fail closed. No retry swap. Do not infer success from a second swap attempt.
- **Production health failure after swap**: Runs `rollback-swap` (CLI swap staging back to production) when ARM promote succeeded but production health failed.
- **Cancel or unconfirmed result after the swap request**: The promote step writes the request (client request id, start time, operation URL) to `${RUNNER_TEMP}/slot-swap-state.env` before it calls ARM. A cancel skips the rollback step because `failure()` is false. The `Reconcile slot swap after cancel or unconfirmed result` step then runs with `always()`. It reads the real result from the operation URL, then from the activity log by client request id.
  - Swap completed and production healthy: no change. The health check uses `production-health-max-wait-seconds`, like the normal check.
  - Swap completed and production unhealthy: swaps back, then fails the step.
  - Swap failed or Azure refused the request (HTTP 4xx): no change.
  - No confirmed result within 150 seconds: fails with an error and does not swap. Check the slots manually.
  - The step needs the runner to stay alive. A runner loss or a force cancel skips it. The durable swap record (below) covers that case.
- **Durable swap record**: Before the ARM POST, the promote step writes the tag `github-actions-swap-record` on the production web app. The value is `<clientRequestId>|<startedAt>`. The tag does not restart the app, unlike an app setting. If a durable swap record already exists or the tag write fails, the job fails before the swap.
  - Before a rollback swap runs, the record is marked `rolled-back|<clientRequestId>|<startedAt>`. If that mark write fails, no rollback starts and the original record stays.
  - The record clears after a healthy production result, after a failed or rejected swap, or after a rollback command succeeds. It stays when the outcome is not confirmed, when the rollback command fails, or when clearing the tag fails. If a `rolled-back|...` record stays, scheduled recovery refuses to roll back a second time and new promotions refuse to start until an operator verifies the app and clears the tag.
  - The `Clear durable swap record` step clears the record after a healthy or rolled-back promotion.
- **Client timeout on ARM POST**: Reconcile via async polling and activity-log correlation only. No blind second swap.
- **Deadline**: `promotion-max-wait-seconds` caps the whole promotion window. Each HTTP call uses the remaining time.
- **`manage_deploy_slot_lifecycle`**: Stops the staging slot only after the ARM swap and the production health check both succeed. A failed deploy, a failed health check, or a rollback leaves the staging slot running.
- **Warmup settings**: When `swap-warmup-ping-path` is set, a mismatch fails the job before the ARM swap. The job does not write the settings. The production site is read without a slot name.

## Idle stop and recovery

A weekly caller can stop a staging slot that is still running. Use `.github/workflows/azure-app-service-staging-slot-idle-stop.yml`. Keep that job out of the deploy concurrency group, because a shared group cancels a deploy that is waiting. Pass `deploy-workflows`. The stop takes the web app tag `github-actions-slot-lock`, checks those workflows again, and then stops the slot. It releases the tag after the stop. A deploy workflow must take the same lock before it changes the slot.

## Scheduled recovery

`.github/workflows/azure-app-service-swap-recovery.yml` is a reusable workflow. It reads the durable swap record and reconciles it with Azure. With no record, it does nothing. It rolls back only when the swap completed and production is unhealthy. It fails closed when the outcome is not confirmed, and it keeps the record in that case.

The caller owns the schedule. Schedule one caller per environment, for example hourly. The job takes the slot mutation lock (`github-actions-slot-lock`), so it does not overlap a deployment. Before rolling back, the script marks the record `rolled-back|<clientRequestId>|<startedAt>`. A successful rollback then clears the record. If clearing the tag fails or the rollback fails after marking, the `rolled-back|...` record stays, and later runs refuse to roll back a second time until an operator checks the app and clears the tag.

Known limit: a slot lock left by a dead runner blocks recovery until it is stale. `LOCK_STALE_SECONDS` defaults to 21600 seconds (6 hours). The recovery job waits up to `LOCK_WAIT_SECONDS` (180 seconds) for the lock and then fails. A rollback can be late by up to 6 hours in that case.

The recovery job does not swap when the record is malformed. It fails and keeps the record for a manual check.

`azure-app-service-slot-swap-recovery-preflight.yml` is a separate read-only check. It reports whether metadata or production health needs reconciliation. It does not swap and it does not stop the slot.

This workflow does not switch production callers by itself. Migrate one non-production environment first.
