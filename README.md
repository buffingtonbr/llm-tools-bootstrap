# llm-tools-bootstrap

One-time bootstrap for the Terraform remote-state backend used by the LLM tools workload (`rg-llm-tools` resource group, OpenAI, AI Search, Storage, etc.).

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

## Outputs

The script emits a JSON block at the end with the values needed for the backend block:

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
