# llm-tools-bootstrap

One-time bootstrap for the LLM tools Terraform remote-state backend and the Visual Studio Professional subscription's OIDC role assignments.

## What it does

Idempotently creates:

- Resource group `tfstate-rg` (location `eastus`)
- Storage account `tfstatebbuf01` (Standard_LRS, StorageV2, TLS 1.2, AAD-only auth)
- Blob container `tfstate`
- Role assignment `Storage Blob Data Owner` on the container for the running user (so `terraform init -backend=azurerm` with `use_azuread_auth=true` works without secrets)

## Why it exists

Terraform needs a place to store its state. The state can't bootstrap itself (chicken-and-egg). Standard practice is a tiny shell-driven bootstrap that creates exactly the storage account TF will then use as its backend. This repo is that bootstrap.

The state for THIS repo is non-existent: we use plain `az` CLI commands so there's nothing to track. The script is fully idempotent — re-running it on an existing setup is a no-op.

## Usage

```powershell
# One-time, on a machine logged into the right Azure account
az login
.\bootstrap.ps1
```

After it succeeds, the consumer repo (`llm-tools-infra`) configures its backend like this:

```hcl
terraform {
  backend "azurerm" {
    use_azuread_auth     = true
    use_cli              = true
    resource_group_name  = "tfstate-rg"
    storage_account_name = "tfstatebbuf01"
    container_name       = "tfstate"
    key                  = "llm-tools.tfstate"
  }
}
```

No secrets are stored anywhere. Auth flows through `az login` (Entra ID).

## Visual Studio Professional subscription OIDC bootstrap

[`bootstrap-vspro-oidc.ps1`](bootstrap-vspro-oidc.ps1) solves a separate chicken-and-egg problem: `mcp-infra` already signs in through GitHub OIDC, but it needs Azure RBAC before `llm-tools-infra`'s `.github/workflows/terraform-cd.yml` can manage resources in the `$50/month` Visual Studio Professional with MSDN subscription (`6d456794-4f48-4561-853f-b9aa55f599dc`). Terraform state stays in `tfstatebbuf01`; this script does not change the backend or its existing access grants.

The script checks the subscription's tenant and targets the existing `mcp-infra` service principal by **object ID** (`4f8a0412-240b-4410-97a8-99fe0cd292ee`), not by its client ID (`33ad517a-aeda-44d3-b9ea-1b6c7f85c29e`). It ensures two direct subscription-scope assignments:

- **Contributor** to manage Azure resources.
- **Role Based Access Control Administrator**, with an Azure ABAC 2.0 condition that allows assignment writes and deletes only for **Cognitive Services User**, **Cognitive Services OpenAI User**, and **Cognitive Services Speech User**. Checking both actions allows Terraform to replace or destroy those assignments without granting general RBAC administration.

With an existing Azure CLI session that can list role assignments on the target subscription, preview the changes:

```powershell
.\bootstrap-vspro-oidc.ps1 -DryRun
```

The preview reports which assignments would be created or are already present and emits a JSON summary with `"dry_run": true`. The script never changes the Azure CLI default subscription. If a direct assignment exists with a different condition (including an unconstrained administrator grant), the script reports the conflict and makes no changes.

After review and merge, the normal invocation in the approved `terraform-cd.yml` deployment path is:

```powershell
.\bootstrap-vspro-oidc.ps1
```

That invocation needs an already-authorized bootstrap identity with permission to create both assignments at subscription scope; `mcp-infra` cannot grant itself that initial access. Matching assignments are left untouched, so it is safe to rerun after a partial failure. Allow RBAC to propagate before running the Terraform plan and protected `personal-apply` job. This bootstrap does not change the OIDC federation or workflow settings.

## Outputs

`bootstrap.ps1` emits a JSON block at the end with the values needed for the backend block:

```json
{
  "resource_group_name": "tfstate-rg",
  "storage_account_name": "tfstatebbuf01",
  "container_name": "tfstate",
  "subscription_id": "...",
  "tenant_id": "..."
}
```

## When to re-run

- Never, normally. The setup is permanent.
- If you ever delete the storage account by mistake. The script is safe to re-run.
- If you need to grant a second user access, edit `$Principals` at the top of the script.

## Costs

Storage: Standard_LRS holding a few KB of state. Effectively free (well under $0.01/month).

## What it does NOT do

- Does NOT create any LLM-tools workload resources. Those live in `llm-tools-infra`.
- Does NOT manage Terraform itself. Install Terraform separately.
- Does NOT push state. The first `terraform init` in `llm-tools-infra` does that.
