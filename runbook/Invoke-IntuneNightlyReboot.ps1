#Requires -Version 7.2
<#
.SYNOPSIS
    Reboots Intune-managed devices that belong to one Entra ID group.

.DESCRIPTION
    Runs as an Azure Automation runbook (PowerShell 7.4 runtime) and authenticates
    with the Automation account's system-assigned managed identity. No secrets.

    Flow:
      1. Get a Microsoft Graph token from the managed identity endpoint.
      2. Resolve the target Entra ID group to device IDs (transitive membership).
      3. List Intune managed devices and keep only the ones in that group.
      4. Skip devices that are out of scope (OS not allowed, unsupervised iOS/iPadOS,
         or not synced recently).
      5. Check blast-radius limits, then send rebootNow (or only report, in Report mode).
      6. Write one JSON line per device plus a summary line to the job output.

    The job throws (and so shows as Failed, which fires the alert) when the target
    count is over MaxDevices or the reboot failure rate is over FailureThreshold.

.PARAMETER TargetGroupId
    Object ID of the Entra ID group whose device members may be rebooted.

.PARAMETER Mode
    Report (default) lists what would happen and changes nothing.
    Reboot sends the rebootNow action.

.PARAMETER MaxDevices
    Hard cap. If more devices than this qualify, the job stops before any reboot.

.PARAMETER StaleSyncDays
    Skip devices that have not checked in with Intune for this many days.
    0 turns the check off.

.PARAMETER AllowedOperatingSystems
    Comma-separated list matched against managedDevice.operatingSystem.

.PARAMETER FailureThreshold
    Fraction of reboot calls (0 to 1) allowed to fail before the job is marked Failed.

.EXAMPLE
    # Dry run from a local shell is not supported: the runbook needs the
    # Automation managed identity endpoint. Start it from the portal or with:
    # Start-AzAutomationRunbook -Name Invoke-IntuneNightlyReboot -Parameters @{ TargetGroupId = '<guid>'; Mode = 'Report' } ...
#>
[CmdletBinding()]
param(
    [string]$TargetGroupId,

    [ValidateSet('Report', 'Reboot')]
    [string]$Mode = 'Report',

    [ValidateRange(1, 5000)]
    [int]$MaxDevices = 200,

    [ValidateRange(0, 365)]
    [int]$StaleSyncDays = 7,

    [string]$AllowedOperatingSystems = 'Windows,iOS,iPadOS,Android',

    [ValidateRange(0.0, 1.0)]
    [double]$FailureThreshold = 0.2
)

$script:GraphBaseUri = 'https://graph.microsoft.com/v1.0'

function Get-ManagedIdentityToken {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$Resource = 'https://graph.microsoft.com/'
    )

    if (-not $env:IDENTITY_ENDPOINT -or -not $env:IDENTITY_HEADER) {
        throw 'Managed identity endpoint not found. Run this inside Azure Automation with a system-assigned managed identity enabled.'
    }

    $uri = '{0}?resource={1}&api-version=2019-08-01' -f $env:IDENTITY_ENDPOINT, [uri]::EscapeDataString($Resource)
    $headers = @{
        'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER
        'Metadata'          = 'true'
    }

    $response = Invoke-RestMethod -Method Get -Uri $uri -Headers $headers -ErrorAction Stop
    return $response.access_token
}

function Test-IsRetryableStatus {
    [CmdletBinding()]
    [OutputType([bool])]
    param([int]$StatusCode)

    return $StatusCode -in 429, 500, 502, 503, 504
}

function Get-HttpStatusCode {
    [CmdletBinding()]
    [OutputType([int])]
    param([System.Management.Automation.ErrorRecord]$ErrorRecord)

    $response = $ErrorRecord.Exception.Response
    if ($null -ne $response -and $null -ne $response.StatusCode) {
        return [int]$response.StatusCode
    }
    return 0
}

function Get-RetryDelay {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [System.Management.Automation.ErrorRecord]$ErrorRecord,
        [int]$Attempt
    )

    # Honor Retry-After when Graph sends it; otherwise back off exponentially, capped at 60s.
    $retryAfter = $null
    if ($ErrorRecord -and $ErrorRecord.Exception.Response -and $ErrorRecord.Exception.Response.Headers.RetryAfter) {
        $retryAfter = $ErrorRecord.Exception.Response.Headers.RetryAfter.Delta
    }
    if ($retryAfter) {
        return [int][math]::Ceiling($retryAfter.TotalSeconds)
    }
    return [int][math]::Min(60, [math]::Pow(2, $Attempt))
}

function Invoke-GraphRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('Get', 'Post')][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$Token,
        [hashtable]$ExtraHeaders = @{},
        [int]$MaxAttempts = 5
    )

    $headers = @{ Authorization = "Bearer $Token" } + $ExtraHeaders

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -ErrorAction Stop
        }
        catch {
            $status = Get-HttpStatusCode -ErrorRecord $_
            if ((Test-IsRetryableStatus -StatusCode $status) -and $attempt -lt $MaxAttempts) {
                $delay = Get-RetryDelay -ErrorRecord $_ -Attempt $attempt
                Write-Verbose "Graph returned $status. Retry $attempt of $($MaxAttempts - 1) in $delay s."
                Start-Sleep -Seconds $delay
                continue
            }
            throw
        }
    }
}

function Get-GraphCollection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$Token,
        [hashtable]$ExtraHeaders = @{}
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $next = $Uri
    while ($next) {
        $page = Invoke-GraphRequest -Method Get -Uri $next -Token $Token -ExtraHeaders $ExtraHeaders
        foreach ($item in @($page.value)) { if ($null -ne $item) { $items.Add($item) } }
        $next = $page.'@odata.nextLink'
    }
    # Emit items one by one; callers wrap the call in @() to get an array.
    $items.ToArray()
}

function Get-TargetGroupDeviceId {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$GroupId,
        [Parameter(Mandatory)][string]$Token
    )

    # OData cast + $select are advanced queries: they need ConsistencyLevel and $count.
    $uri = "$script:GraphBaseUri/groups/$GroupId/transitiveMembers/microsoft.graph.device?`$select=id,deviceId&`$count=true&`$top=999"
    $members = @(Get-GraphCollection -Uri $uri -Token $Token -ExtraHeaders @{ ConsistencyLevel = 'eventual' })

    $members | Where-Object { $_.deviceId } | ForEach-Object { [string]$_.deviceId }
}

function Get-IntuneManagedDevice {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Token)

    $select = 'id,deviceName,operatingSystem,azureADDeviceId,lastSyncDateTime,isSupervised'
    $uri = "$script:GraphBaseUri/deviceManagement/managedDevices?`$select=$select"
    Get-GraphCollection -Uri $uri -Token $Token
}

function Select-RebootTarget {
    <#
    Pure function: decides, for each managed device in the target group, whether
    it is a reboot target or is skipped (and why). Devices outside the group are
    dropped entirely.
    #>
    [CmdletBinding()]
    param(
        [object[]]$ManagedDevices = @(),
        [string[]]$GroupDeviceIds = @(),
        [string[]]$AllowedOperatingSystems = @('Windows', 'iOS', 'iPadOS', 'Android'),
        [int]$StaleSyncDays = 7,
        [datetime]$Now = [datetime]::UtcNow
    )

    $inGroup = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $GroupDeviceIds) { if ($id) { [void]$inGroup.Add($id) } }

    foreach ($device in $ManagedDevices) {
        if (-not $device.azureADDeviceId -or -not $inGroup.Contains([string]$device.azureADDeviceId)) {
            continue
        }

        $reason = $null
        if ($device.operatingSystem -notin $AllowedOperatingSystems) {
            $reason = 'OsNotAllowed'
        }
        elseif ($device.operatingSystem -in 'iOS', 'iPadOS' -and $device.isSupervised -ne $true) {
            # rebootNow only works on supervised Apple devices.
            $reason = 'NotSupervised'
        }
        elseif ($StaleSyncDays -gt 0 -and $device.lastSyncDateTime) {
            $lastSync = ([datetimeoffset]$device.lastSyncDateTime).UtcDateTime
            if ($lastSync -lt $Now.AddDays(-$StaleSyncDays)) {
                $reason = 'StaleSync'
            }
        }

        [pscustomobject]@{
            ManagedDeviceId = $device.id
            DeviceName      = $device.deviceName
            OperatingSystem = $device.operatingSystem
            Decision        = if ($reason) { 'Skip' } else { 'Target' }
            Reason          = $reason
        }
    }
}

function Test-BlastRadius {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][int]$TargetCount,
        [Parameter(Mandatory)][int]$MaxDevices
    )

    if ($TargetCount -eq 0) { return 'NoTargets' }
    if ($TargetCount -gt $MaxDevices) { return 'OverLimit' }
    return 'Ok'
}

function Invoke-DeviceReboot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ManagedDeviceId,
        [Parameter(Mandatory)][string]$Token
    )

    try {
        $null = Invoke-GraphRequest -Method Post -Uri "$script:GraphBaseUri/deviceManagement/managedDevices/$ManagedDeviceId/rebootNow" -Token $Token
        return [pscustomobject]@{ Status = 'Sent'; Error = $null }
    }
    catch {
        return [pscustomobject]@{ Status = 'Failed'; Error = $_.Exception.Message }
    }
}

function Get-RunOutcome {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][int]$Attempted,
        [Parameter(Mandatory)][int]$Failed,
        [Parameter(Mandatory)][double]$FailureThreshold
    )

    if ($Attempted -le 0) { return 'Succeeded' }
    if (($Failed / $Attempted) -gt $FailureThreshold) { return 'FailureThresholdExceeded' }
    return 'Succeeded'
}

function Write-ResultLine {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Data)

    Write-Output ([pscustomobject]$Data | ConvertTo-Json -Compress -Depth 4)
}

function Invoke-Main {
    [CmdletBinding()]
    param(
        [string]$TargetGroupId,
        [string]$Mode,
        [int]$MaxDevices,
        [int]$StaleSyncDays,
        [string]$AllowedOperatingSystems,
        [double]$FailureThreshold
    )

    $ErrorActionPreference = 'Stop'

    $parsedGroupId = [guid]::Empty
    if (-not [guid]::TryParse($TargetGroupId, [ref]$parsedGroupId)) {
        throw 'TargetGroupId must be the object ID (GUID) of an Entra ID group.'
    }
    $allowedOs = @($AllowedOperatingSystems -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })

    $token = Get-ManagedIdentityToken
    $groupDeviceIds = @(Get-TargetGroupDeviceId -GroupId $TargetGroupId -Token $token)

    if ($groupDeviceIds.Count -eq 0) {
        Write-Warning 'Target group has no device members. Nothing to do.'
        Write-ResultLine ([ordered]@{ type = 'summary'; mode = $Mode; outcome = 'NoTargets'; groupDevices = 0 })
        return
    }

    $managedDevices = @(Get-IntuneManagedDevice -Token $token)
    $decisions = @(Select-RebootTarget -ManagedDevices $managedDevices -GroupDeviceIds $groupDeviceIds `
            -AllowedOperatingSystems $allowedOs -StaleSyncDays $StaleSyncDays)
    $targets = @($decisions | Where-Object Decision -eq 'Target')
    $skipped = @($decisions | Where-Object Decision -eq 'Skip')

    foreach ($s in $skipped) {
        Write-ResultLine ([ordered]@{ type = 'device'; device = $s.DeviceName; os = $s.OperatingSystem; status = 'Skipped'; reason = $s.Reason })
    }

    $radius = Test-BlastRadius -TargetCount $targets.Count -MaxDevices $MaxDevices
    if ($radius -eq 'OverLimit') {
        Write-ResultLine ([ordered]@{ type = 'summary'; mode = $Mode; outcome = 'OverLimit'; targets = $targets.Count; maxDevices = $MaxDevices })
        throw "Refusing to run: $($targets.Count) devices qualify, which is over MaxDevices ($MaxDevices)."
    }
    if ($radius -eq 'NoTargets') {
        Write-ResultLine ([ordered]@{ type = 'summary'; mode = $Mode; outcome = 'NoTargets'; groupDevices = $groupDeviceIds.Count; skipped = $skipped.Count })
        return
    }

    $failed = 0
    foreach ($t in $targets) {
        if ($Mode -eq 'Reboot') {
            $result = Invoke-DeviceReboot -ManagedDeviceId $t.ManagedDeviceId -Token $token
            if ($result.Status -eq 'Failed') { $failed++ }
            Write-ResultLine ([ordered]@{ type = 'device'; device = $t.DeviceName; os = $t.OperatingSystem; status = $result.Status; error = $result.Error })
        }
        else {
            Write-ResultLine ([ordered]@{ type = 'device'; device = $t.DeviceName; os = $t.OperatingSystem; status = 'WouldReboot' })
        }
    }

    $attempted = if ($Mode -eq 'Reboot') { $targets.Count } else { 0 }
    $outcome = Get-RunOutcome -Attempted $attempted -Failed $failed -FailureThreshold $FailureThreshold
    Write-ResultLine ([ordered]@{
        type    = 'summary'
        mode    = $Mode
        outcome = $outcome
        targets = $targets.Count
        skipped = $skipped.Count
        sent    = $attempted - $failed
        failed  = $failed
    })

    if ($outcome -eq 'FailureThresholdExceeded') {
        throw "$failed of $attempted reboot calls failed, which is over the $FailureThreshold threshold."
    }
}

# Run only when executed as a runbook/script, not when dot-sourced by the tests.
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-Main -TargetGroupId $TargetGroupId -Mode $Mode -MaxDevices $MaxDevices -StaleSyncDays $StaleSyncDays `
        -AllowedOperatingSystems $AllowedOperatingSystems -FailureThreshold $FailureThreshold
}
