<#
.SYNOPSIS
  Idempotent bootstrap for the Terraform remote-state Azure Storage backend.

.DESCRIPTION
  Creates the tfstate-rg resource group, the tfstatebbuf01 storage account
  (StorageV2, LRS, TLS1_2, AAD-only auth), the 'tfstate' blob container, and
  grants the running user 'Storage Blob Data Owner' on the container so that
  Terraform can read/write state via Entra ID without any secrets.

  Everything is idempotent. Re-running on a fully-bootstrapped subscription
  prints "ok" for each step and exits 0.

  Auth: relies on `az login` already being performed by the user. We do NOT
  write or rotate any keys.

.PARAMETER ResourceGroup
  Resource group name. Default: tfstate-rg

.PARAMETER StorageAccount
  Storage account name (must be globally unique, 3-24 lowercase alnum chars).
  Default: tfstatebbuf01

.PARAMETER Container
  Blob container name. Default: tfstate

.PARAMETER Location
  Azure region. Default: eastus

.PARAMETER SubscriptionId
  Azure subscription. If omitted, uses the current `az account show` value.

.EXAMPLE
  PS> az login
  PS> .\bootstrap.ps1
#>
[CmdletBinding()]
param(
  [string]$ResourceGroup  = 'tfstate-rg',
  [string]$StorageAccount = 'tfstatebbuf01',
  [string]$Container      = 'tfstate',
  [string]$Location       = 'eastus',
  [string]$SubscriptionId
)

$ErrorActionPreference = 'Continue'

# Native commands (az) write progress and "not found" responses to stderr.
# We rely on $LASTEXITCODE for control flow and ignore stderr text. Don't set
# ErrorActionPreference='Stop' globally — it makes any az stderr write a
# terminating error in Windows PowerShell 5.1, which is not what we want.

function Invoke-Az {
  <#
  .SYNOPSIS
    Runs `az` with the supplied args, returns stdout (string or $null).
    Returns $null if exit code is non-zero so callers can branch on existence
    checks. Throws only when -Throw is set.
  #>
  param([Parameter(Mandatory)][string[]]$Args, [switch]$Throw)
  $stdout = & az @Args 2>$null
  $exit = $LASTEXITCODE
  if ($exit -ne 0) {
    if ($Throw) { throw "az $($Args -join ' ') failed (exit $exit)" }
    return $null
  }
  return $stdout
}

function Write-Step($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "    ok: $msg" -ForegroundColor Green }
function Write-New($msg)  { Write-Host "    created: $msg" -ForegroundColor Yellow }

# --- 1. verify az CLI + login --------------------------------------------------
Write-Step 'verifying az CLI session'
$acctJson = Invoke-Az -Args @('account','show','--output','json')
if (-not $acctJson) { throw 'az CLI is not logged in. Run `az login` first.' }
$acct = $acctJson | ConvertFrom-Json
if ($SubscriptionId) {
  if ($acct.id -ne $SubscriptionId) {
    Write-Host "  switching to subscription $SubscriptionId"
    Invoke-Az -Args @('account','set','--subscription',$SubscriptionId) -Throw | Out-Null
    $acct = Invoke-Az -Args @('account','show','--output','json') -Throw | ConvertFrom-Json
  }
}
$SubscriptionId = $acct.id
$tenantId = $acct.tenantId
Write-Ok "subscription=$($acct.name) ($SubscriptionId)"
Write-Ok "user=$($acct.user.name)"

# --- 2. resource group ---------------------------------------------------------
Write-Step "resource group '$ResourceGroup'"
$rgJson = Invoke-Az -Args @('group','show','--name',$ResourceGroup,'--output','json')
if ($rgJson) {
  $existing = $rgJson | ConvertFrom-Json
  Write-Ok "exists in $($existing.location)"
} else {
  Invoke-Az -Args @('group','create','--name',$ResourceGroup,'--location',$Location,'--output','none') -Throw | Out-Null
  Write-New "$ResourceGroup in $Location"
}

# --- 3. storage account --------------------------------------------------------
Write-Step "storage account '$StorageAccount'"
$saJson = Invoke-Az -Args @('storage','account','show','--name',$StorageAccount,'--resource-group',$ResourceGroup,'--output','json')
if ($saJson) {
  $saExisting = $saJson | ConvertFrom-Json
  Write-Ok "exists ($($saExisting.location), $($saExisting.sku.name))"
} else {
  $availJson = Invoke-Az -Args @('storage','account','check-name','--name',$StorageAccount,'--output','json') -Throw
  $avail = $availJson | ConvertFrom-Json
  if (-not $avail.nameAvailable) {
    throw "Storage account name '$StorageAccount' is not available: $($avail.reason) - $($avail.message). Pick a different name with -StorageAccount."
  }
  Invoke-Az -Args @(
    'storage','account','create',
    '--name',$StorageAccount,
    '--resource-group',$ResourceGroup,
    '--location',$Location,
    '--sku','Standard_LRS',
    '--kind','StorageV2',
    '--min-tls-version','TLS1_2',
    '--allow-blob-public-access','false',
    '--allow-shared-key-access','false',
    '--output','none'
  ) -Throw | Out-Null
  Write-New $StorageAccount
}

$saId = (Invoke-Az -Args @('storage','account','show','--name',$StorageAccount,'--resource-group',$ResourceGroup,'--query','id','-o','tsv') -Throw).Trim()

# --- 4. role assignment for caller --------------------------------------------
# 'Storage Blob Data Owner' on the storage account so AAD-only auth works for
# the eventual `terraform init` from llm-tools-infra. Container scope would also
# work but SA scope is simpler and lets us add new containers later.
Write-Step 'role grant: Storage Blob Data Owner'
$callerOid = (Invoke-Az -Args @('ad','signed-in-user','show','--query','id','-o','tsv') -Throw).Trim()
$rolesJson = Invoke-Az -Args @(
  'role','assignment','list',
  '--assignee',$callerOid,
  '--scope',$saId,
  '--role','Storage Blob Data Owner',
  '--output','json'
)
$existingRoles = if ($rolesJson) { $rolesJson | ConvertFrom-Json } else { @() }
if ($existingRoles -and $existingRoles.Count -gt 0) {
  Write-Ok "caller ($callerOid) already has Storage Blob Data Owner"
} else {
  Invoke-Az -Args @(
    'role','assignment','create',
    '--assignee-object-id',$callerOid,
    '--assignee-principal-type','User',
    '--role','Storage Blob Data Owner',
    '--scope',$saId,
    '--output','none'
  ) -Throw | Out-Null
  Write-New "Storage Blob Data Owner -> caller ($callerOid)"
  Write-Host '    (role propagation can take ~30s)'
}

# --- 5. blob container ---------------------------------------------------------
# We have shared-key disabled, so use --auth-mode login. May fail on a brand-new
# account if the role grant from step 4 hasn't propagated yet. Retry up to 6
# times (60s total) before giving up.
Write-Step "blob container '$Container'"
$containerOk = $false
for ($i = 1; $i -le 6; $i++) {
  $showJson = Invoke-Az -Args @(
    'storage','container','show',
    '--name',$Container,
    '--account-name',$StorageAccount,
    '--auth-mode','login',
    '--output','json'
  )
  if ($showJson) {
    Write-Ok 'exists'
    $containerOk = $true
    break
  }
  $createJson = Invoke-Az -Args @(
    'storage','container','create',
    '--name',$Container,
    '--account-name',$StorageAccount,
    '--auth-mode','login',
    '--output','json'
  )
  if ($createJson) {
    Write-New $Container
    $containerOk = $true
    break
  }
  Write-Host "    waiting for role propagation (attempt $i/6)..."
  Start-Sleep -Seconds 10
}
if (-not $containerOk) {
  throw 'Failed to create the tfstate container after 60s of retries. Check that the role assignment in step 4 succeeded, then re-run this script.'
}

# --- 6. emit summary -----------------------------------------------------------
Write-Host ''
Write-Host '=== bootstrap complete ===' -ForegroundColor Green
$summary = [ordered]@{
  resource_group_name  = $ResourceGroup
  storage_account_name = $StorageAccount
  container_name       = $Container
  subscription_id      = $SubscriptionId
  tenant_id            = $tenantId
  location             = $Location
}
$summary | ConvertTo-Json | Write-Host
Write-Host ''
Write-Host 'Use these values in llm-tools-infra/terraform.tf:'
Write-Host @"
  terraform {
    backend "azurerm" {
      use_azuread_auth     = true
      use_cli              = true
      resource_group_name  = "$ResourceGroup"
      storage_account_name = "$StorageAccount"
      container_name       = "$Container"
      key                  = "llm-tools.tfstate"
    }
  }
"@
