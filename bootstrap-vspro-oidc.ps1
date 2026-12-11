<#
.SYNOPSIS
  Idempotently bootstrap subscription RBAC for the existing mcp-infra OIDC identity.

.DESCRIPTION
  Grants Contributor and a constrained Role Based Access Control Administrator
  assignment on the Visual Studio Professional subscription. Uses an existing
  Azure CLI session; does not create credentials or change the default subscription.

.PARAMETER SubscriptionId
  Target Azure subscription ID. Defaults to the $50/month VS Professional subscription.

.PARAMETER ExpectedTenantId
  Tenant ID that the subscription must belong to.

.PARAMETER ServicePrincipalObjectId
  Entra service principal object ID, not its application (client) ID.

.PARAMETER DryRun
  Inspect role assignments and report planned changes without creating anything.

.EXAMPLE
  PS> .\bootstrap-vspro-oidc.ps1 -DryRun
#>
[CmdletBinding()]
param(
  [string]$SubscriptionId = '6d456794-4f48-4561-853f-b9aa55f599dc',
  [string]$ExpectedTenantId = '3086d9de-9316-49d0-a285-eefe8183cbec',
  [string]$ServicePrincipalObjectId = '4f8a0412-240b-4410-97a8-99fe0cd292ee',
  [switch]$DryRun
)

$ErrorActionPreference = 'Continue'

function Invoke-Az {
  param([Parameter(Mandatory)][string[]]$Arguments)

  # In Windows PowerShell, az can write warnings to stderr with exit code 0.
  $stdout = & az @Arguments
  $exit = $LASTEXITCODE
  if ($exit -ne 0) { throw "az $($Arguments -join ' ') failed (exit $exit)." }
  return ($stdout -join [Environment]::NewLine)
}

function Write-Step($msg) { Write-Host "==> $msg" -ForegroundColor Cyan }
function Write-Ok($msg)   { Write-Host "    ok: $msg" -ForegroundColor Green }
function Write-New($msg)  { Write-Host "    created: $msg" -ForegroundColor Yellow }

function Normalize-Condition([string]$Condition) {
  # Ignore formatting whitespace, but preserve quoted action names verbatim.
  return ($Condition -replace "('[^']*')|\s+", '$1')
}

Write-Step "verifying Azure CLI session for subscription $SubscriptionId"
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
  throw 'Azure CLI (az) was not found on PATH.'
}
try {
  $acct = Invoke-Az -Arguments @('account','show','--subscription',$SubscriptionId,'-o','json') |
    ConvertFrom-Json -ErrorAction Stop
} catch {
  throw "Cannot inspect subscription $SubscriptionId. Check your Azure CLI login and subscription access. $($_.Exception.Message)"
}
if ($acct.id -ne $SubscriptionId) {
  throw "Azure CLI returned subscription '$($acct.id)' instead of '$SubscriptionId'."
}
if ($acct.tenantId -ne $ExpectedTenantId) {
  throw "Subscription $SubscriptionId belongs to tenant '$($acct.tenantId)'; expected '$ExpectedTenantId'."
}
Write-Ok "subscription=$($acct.name) ($SubscriptionId), tenant=$($acct.tenantId)"

$scope = "/subscriptions/$SubscriptionId"
$condition = @'
((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {a97b65f3-24c7-4388-baec-2e87135dc908, 5e0bd9bd-7b93-4f28-af87-19fc36ad61bd, f2dc8367-1007-4938-bd23-fe263f013447})) AND ((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {a97b65f3-24c7-4388-baec-2e87135dc908, 5e0bd9bd-7b93-4f28-af87-19fc36ad61bd, f2dc8367-1007-4938-bd23-fe263f013447}))
'@
$roles = @(
  [pscustomobject]@{
    role = 'Contributor'
    role_definition_id = 'b24988ac-6180-42a0-ab88-20f7382dd24c'
    condition = ''
    status = 'missing'
  }
  [pscustomobject]@{
    role = 'Role Based Access Control Administrator'
    role_definition_id = 'f58310d9-a9f6-439a-9e8d-f62e7b41a168'
    condition = $condition
    status = 'missing'
  }
)

Write-Step "inspecting role assignments for $ServicePrincipalObjectId at $scope"
$rolesJson = Invoke-Az -Arguments @(
  'role','assignment','list',
  '--subscription',$SubscriptionId,
  '--scope',$scope,
  '--assignee-object-id',$ServicePrincipalObjectId,
  '--fill-principal-name','false',
  '--fill-role-definition-name','false',
  '-o','json'
)
if (-not $rolesJson.TrimStart().StartsWith('[')) {
  throw 'Expected an Azure CLI JSON array of role assignments; refusing to treat the response as empty.'
}
$existing = ConvertFrom-Json -InputObject $rolesJson -ErrorAction Stop

# Preflight both roles before making any changes. An unconstrained or differently
# constrained administrator assignment must never count as a successful bootstrap.
foreach ($role in $roles) {
  $direct = @($existing | Where-Object {
    $_.scope -eq $scope -and $_.principalId -eq $ServicePrincipalObjectId -and
      ($_.roleDefinitionId -split '/')[-1] -eq $role.role_definition_id
  })
  if ($direct.Count -eq 0) { continue }

  if ($direct.Count -ne 1 -or $direct[0].principalType -ne 'ServicePrincipal' -or
      (Normalize-Condition $direct[0].condition) -cne (Normalize-Condition $role.condition) -or
      ($role.condition -and $direct[0].conditionVersion -ne '2.0')) {
    $role.status = 'conflict'
    Write-Warning "$($role.role) exists but does not match the required assignment. Review: $($direct.id -join ', ')"
  } else {
    $role.status = 'present'
    Write-Ok "$($role.role) already present"
  }
}

$hasConflict = $roles.status -contains 'conflict'
foreach ($role in $roles | Where-Object { $_.status -eq 'missing' }) {
  if ($hasConflict) {
    Write-Host "    blocked by conflict: $($role.role)"
  } elseif ($DryRun) {
    $role.status = 'would_create'
    Write-Host "    would create: $($role.role)"
  } else {
    $createArgs = @(
      'role','assignment','create',
      '--subscription',$SubscriptionId,
      '--scope',$scope,
      '--assignee-object-id',$ServicePrincipalObjectId,
      '--assignee-principal-type','ServicePrincipal',
      '--role',$role.role_definition_id,
      '-o','none'
    )
    if ($role.condition) {
      $createArgs += @('--condition-version','2.0','--condition',$role.condition)
    }
    Invoke-Az -Arguments $createArgs | Out-Null
    $role.status = 'created'
    Write-New $role.role
  }
}

[ordered]@{
  dry_run = [bool]$DryRun
  subscription_id = $SubscriptionId
  tenant_id = $acct.tenantId
  scope = $scope
  service_principal_object_id = $ServicePrincipalObjectId
  role_assignments = @($roles | Select-Object role, role_definition_id, status)
} | ConvertTo-Json -Depth 4

if ($hasConflict) {
  throw 'No assignments were changed. Resolve the existing RBAC conflict through the reviewed deployment process, then re-run.'
}
