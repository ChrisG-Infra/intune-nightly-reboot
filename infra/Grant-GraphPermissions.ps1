#Requires -Version 7.2
#Requires -Modules Microsoft.Graph.Authentication, Microsoft.Graph.Applications
<#
.SYNOPSIS
    Grants the Microsoft Graph application permissions the runbook needs to the
    Automation account's managed identity.

.DESCRIPTION
    ARM and Bicep cannot assign Entra ID app roles, so this runs once after the
    Bicep deployment. It is idempotent: permissions that are already granted are
    skipped. Supports -WhatIf.

    Run it as someone who can grant admin consent for application permissions
    (for example Privileged Role Administrator).

.PARAMETER ManagedIdentityObjectId
    The managedIdentityPrincipalId output of infra/main.bicep.

.EXAMPLE
    ./infra/Grant-GraphPermissions.ps1 -ManagedIdentityObjectId <principal-id> -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ [guid]::TryParse($_, [ref][guid]::Empty) })]
    [string]$ManagedIdentityObjectId
)

$ErrorActionPreference = 'Stop'

# Microsoft Graph's well-known application ID.
$graphAppId = '00000003-0000-0000-c000-000000000000'

$requiredPermissions = @(
    'DeviceManagementManagedDevices.PrivilegedOperations.All' # rebootNow
    'DeviceManagementManagedDevices.Read.All'                 # list managed devices
    'GroupMember.Read.All'                                    # read the target group's members
    'Device.Read.All'                                         # read deviceId on those device members
)

Connect-MgGraph -Scopes 'Application.Read.All', 'AppRoleAssignment.ReadWrite.All' -NoWelcome

$graphSp = Get-MgServicePrincipal -Filter "appId eq '$graphAppId'"
$existing = Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $ManagedIdentityObjectId -All |
    Where-Object ResourceId -eq $graphSp.Id

foreach ($permission in $requiredPermissions) {
    $appRole = $graphSp.AppRoles | Where-Object {
        $_.Value -eq $permission -and $_.AllowedMemberTypes -contains 'Application'
    }
    if (-not $appRole) {
        throw "Graph app role '$permission' was not found."
    }

    if ($existing.AppRoleId -contains $appRole.Id) {
        Write-Output "Already granted: $permission"
        continue
    }

    if ($PSCmdlet.ShouldProcess($ManagedIdentityObjectId, "Grant Graph application permission $permission")) {
        $null = New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $ManagedIdentityObjectId `
            -PrincipalId $ManagedIdentityObjectId -ResourceId $graphSp.Id -AppRoleId $appRole.Id
        Write-Output "Granted: $permission"
    }
}
