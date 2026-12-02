# Azure Web App zip deploy (callable)

Use `azure-webapp-zip-deploy.yml` for **direct** zip deploy to a slot (typically `production` on dev).

The deploy step runs `az webapp deploy --type zip`.

Pair it with `azure-app-service-slot-promotion.yml` for production releases:

1. Build and upload a zip artifact in the caller.
2. Call promotion with `package-artifact-name`, `health-check-path`, and optional `manage_deploy_slot_lifecycle: true`.

Pin the caller and `scripts-ref` on promotion to the same ref (`@v4` or `@dev`).

## Example (SPA production)

```yaml
jobs:
  promote-fleet:
    needs: build
    permissions:
      id-token: write
      contents: read
    uses: kgknutsson/github-workflows/.github/workflows/azure-app-service-slot-promotion.yml@v4
    with:
      environment: webapp-prod
      webapp-name: app-example-frontend-prod
      resource-group: rg-example-frontend-prod
      package-artifact-name: webapp-fleet
      health-check-path: /health
      manage_deploy_slot_lifecycle: true
      scripts-ref: v4
    secrets: inherit
```

## Web app name and secret names

`webapp-name` is optional. When it is empty, the job uses the `AZURE_WEBAPP_NAME` secret. The Azure login accepts `CLIENT_ID`, `TENANT_ID`, `SUBSCRIPTION_ID` or the `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID` names. This matches `azure-app-service-slot-promotion.yml`, so `secrets: inherit` works with environment secrets.

## Authenticated health check

Set `health-check-header-name` to send one header on the health check, for example `x-readiness-token`. The value comes from the `HEALTH_CHECK_HEADER_VALUE` secret, or from the Key Vault secret named in `health-check-header-key-vault-secret`. The vault is `health-check-header-key-vault-name`, or the `AZURE_KEY_VAULT_NAME` secret when that input is empty. The job refuses to send the header over a URL that is not `https`. Empty `health-check-header-name` sends no header.

## Runner

`runner` is the runner label. The default is `ubuntu-latest`.

A private endpoint needs a label for a runner that can reach the app.

```yaml
    runner: self-hosted-linux
```

The build job stays in the caller. It can use `ubuntu-latest`. Only the deploy job uses `runner`.
