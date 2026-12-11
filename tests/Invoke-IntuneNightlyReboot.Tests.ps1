#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }
# Unit tests. Microsoft Graph and the managed identity endpoint are always mocked,
# so these run anywhere (CI included) and never touch a tenant.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' 'runbook' 'Invoke-IntuneNightlyReboot.ps1')

    function New-TestDevice {
        param(
            [string]$Id,
            [string]$Name,
            [string]$Os = 'Windows',
            [string]$AadId,
            [string]$LastSync = '2026-01-10T01:00:00Z',
            [bool]$Supervised = $false
        )
        [pscustomobject]@{
            id               = $Id
            deviceName       = $Name
            operatingSystem  = $Os
            azureADDeviceId  = $AadId
            lastSyncDateTime = $LastSync
            isSupervised     = $Supervised
        }
    }

    $script:Now = [datetime]::new(2026, 1, 10, 12, 0, 0, [System.DateTimeKind]::Utc)
}

Describe 'Select-RebootTarget' {
    It 'drops devices that are not in the target group' {
        $devices = @(
            New-TestDevice -Id 'm1' -Name 'IN-GROUP' -AadId 'aaa'
            New-TestDevice -Id 'm2' -Name 'NOT-IN-GROUP' -AadId 'zzz'
        )
        $result = @(Select-RebootTarget -ManagedDevices $devices -GroupDeviceIds @('aaa') -Now $script:Now)
        $result.Count | Should -Be 1
        $result[0].DeviceName | Should -Be 'IN-GROUP'
    }

    It 'matches group device IDs case-insensitively' {
        $devices = @(New-TestDevice -Id 'm1' -Name 'MIXED-CASE' -AadId 'AbC-123')
        $result = @(Select-RebootTarget -ManagedDevices $devices -GroupDeviceIds @('abc-123') -Now $script:Now)
        $result[0].Decision | Should -Be 'Target'
    }

    It 'skips operating systems that are not allowed' {
        $devices = @(New-TestDevice -Id 'm1' -Name 'MAC' -Os 'macOS' -AadId 'aaa')
        $result = @(Select-RebootTarget -ManagedDevices $devices -GroupDeviceIds @('aaa') -AllowedOperatingSystems @('Windows') -Now $script:Now)
        $result[0].Decision | Should -Be 'Skip'
        $result[0].Reason | Should -Be 'OsNotAllowed'
    }

    It 'skips unsupervised iOS and iPadOS devices' -TestCases @(
        @{ Os = 'iOS' }
        @{ Os = 'iPadOS' }
    ) {
        param($Os)
        $devices = @(New-TestDevice -Id 'm1' -Name 'APPLE' -Os $Os -AadId 'aaa' -Supervised $false)
        $result = @(Select-RebootTarget -ManagedDevices $devices -GroupDeviceIds @('aaa') -Now $script:Now)
        $result[0].Reason | Should -Be 'NotSupervised'
    }

    It 'targets supervised iPadOS devices' {
        $devices = @(New-TestDevice -Id 'm1' -Name 'IPAD' -Os 'iPadOS' -AadId 'aaa' -Supervised $true)
        $result = @(Select-RebootTarget -ManagedDevices $devices -GroupDeviceIds @('aaa') -Now $script:Now)
        $result[0].Decision | Should -Be 'Target'
    }

    It 'skips devices that have not synced within StaleSyncDays' {
        $devices = @(New-TestDevice -Id 'm1' -Name 'OLD' -AadId 'aaa' -LastSync '2025-12-01T00:00:00Z')
        $result = @(Select-RebootTarget -ManagedDevices $devices -GroupDeviceIds @('aaa') -StaleSyncDays 7 -Now $script:Now)
        $result[0].Reason | Should -Be 'StaleSync'
    }

    It 'ignores sync age when StaleSyncDays is 0' {
        $devices = @(New-TestDevice -Id 'm1' -Name 'OLD' -AadId 'aaa' -LastSync '2025-12-01T00:00:00Z')
        $result = @(Select-RebootTarget -ManagedDevices $devices -GroupDeviceIds @('aaa') -StaleSyncDays 0 -Now $script:Now)
        $result[0].Decision | Should -Be 'Target'
    }
}

Describe 'Test-BlastRadius' {
    It 'returns <Expected> for <Count> targets with a limit of 5' -TestCases @(
        @{ Count = 0; Expected = 'NoTargets' }
        @{ Count = 5; Expected = 'Ok' }
        @{ Count = 6; Expected = 'OverLimit' }
    ) {
        param($Count, $Expected)
        Test-BlastRadius -TargetCount $Count -MaxDevices 5 | Should -Be $Expected
    }
}

Describe 'Get-RunOutcome' {
    It 'returns <Expected> when <Failed> of <Attempted> fail' -TestCases @(
        @{ Attempted = 0; Failed = 0; Expected = 'Succeeded' }
        @{ Attempted = 10; Failed = 2; Expected = 'Succeeded' }
        @{ Attempted = 10; Failed = 3; Expected = 'FailureThresholdExceeded' }
    ) {
        param($Attempted, $Failed, $Expected)
        Get-RunOutcome -Attempted $Attempted -Failed $Failed -FailureThreshold 0.2 | Should -Be $Expected
    }
}

Describe 'Get-ManagedIdentityToken' {
    BeforeEach {
        $script:savedEndpoint = $env:IDENTITY_ENDPOINT
        $script:savedHeader = $env:IDENTITY_HEADER
    }
    AfterEach {
        $env:IDENTITY_ENDPOINT = $script:savedEndpoint
        $env:IDENTITY_HEADER = $script:savedHeader
    }

    It 'throws a clear error outside Azure Automation' {
        $env:IDENTITY_ENDPOINT = $null
        $env:IDENTITY_HEADER = $null
        { Get-ManagedIdentityToken } | Should -Throw '*Managed identity endpoint not found*'
    }

    It 'sends the identity header and returns the access token' {
        $env:IDENTITY_ENDPOINT = 'http://localhost:9999/msi/token'
        $env:IDENTITY_HEADER = 'test-header'
        Mock Invoke-RestMethod { [pscustomobject]@{ access_token = 'fake-token' } } -ParameterFilter {
            $Headers['X-IDENTITY-HEADER'] -eq 'test-header' -and $Uri -like '*api-version=2019-08-01*'
        }
        Get-ManagedIdentityToken | Should -Be 'fake-token'
    }
}

Describe 'Invoke-GraphRequest' {
    BeforeEach {
        Mock Start-Sleep {}
    }

    It 'retries a throttled call and then returns the response' {
        $script:calls = 0
        Mock Get-HttpStatusCode { 429 }
        Mock Invoke-RestMethod {
            $script:calls++
            if ($script:calls -lt 3) { throw 'throttled' }
            [pscustomobject]@{ ok = $true }
        }
        $response = Invoke-GraphRequest -Method Get -Uri 'https://graph.microsoft.com/v1.0/test' -Token 't'
        $response.ok | Should -BeTrue
        Should -Invoke Invoke-RestMethod -Times 3 -Exactly
        Should -Invoke Start-Sleep -Times 2 -Exactly
    }

    It 'does not retry a non-retryable error' {
        Mock Get-HttpStatusCode { 403 }
        Mock Invoke-RestMethod { throw 'forbidden' }
        { Invoke-GraphRequest -Method Get -Uri 'https://graph.microsoft.com/v1.0/test' -Token 't' } | Should -Throw
        Should -Invoke Invoke-RestMethod -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }
}

Describe 'Get-GraphCollection' {
    It 'follows @odata.nextLink across pages' {
        Mock Invoke-GraphRequest {
            [pscustomobject]@{ value = @(1, 2); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/page2' }
        } -ParameterFilter { $Uri -eq 'https://graph.microsoft.com/v1.0/page1' }
        Mock Invoke-GraphRequest {
            [pscustomobject]@{ value = @(3) }
        } -ParameterFilter { $Uri -eq 'https://graph.microsoft.com/v1.0/page2' }

        $items = @(Get-GraphCollection -Uri 'https://graph.microsoft.com/v1.0/page1' -Token 't')
        $items.Count | Should -Be 3
        ($items -join ',') | Should -Be '1,2,3'
    }
}

Describe 'Get-TargetGroupDeviceId' {
    It 'asks for device members with eventual consistency and drops empty IDs' {
        Mock Get-GraphCollection {
            , @(
                [pscustomobject]@{ id = 'o1'; deviceId = 'aaa' }
                [pscustomobject]@{ id = 'o2'; deviceId = $null }
            )
        } -ParameterFilter { $ExtraHeaders['ConsistencyLevel'] -eq 'eventual' -and $Uri -like '*/transitiveMembers/microsoft.graph.device*' }

        $ids = @(Get-TargetGroupDeviceId -GroupId '11111111-1111-1111-1111-111111111111' -Token 't')
        $ids.Count | Should -Be 1
        $ids[0] | Should -Be 'aaa'
    }
}

Describe 'Invoke-Main' {
    BeforeEach {
        Mock Get-ManagedIdentityToken { 'fake-token' }
        Mock Get-TargetGroupDeviceId { , @('aaa', 'bbb') }
        Mock Get-IntuneManagedDevice {
            , @(
                New-TestDevice -Id 'm1' -Name 'LAB-WIN-01' -AadId 'aaa' -LastSync ([datetime]::UtcNow.ToString('o'))
                New-TestDevice -Id 'm2' -Name 'LAB-WIN-02' -AadId 'bbb' -LastSync ([datetime]::UtcNow.ToString('o'))
            )
        }
        Mock Invoke-DeviceReboot { [pscustomobject]@{ Status = 'Sent'; Error = $null } }

        $script:baseArgs = @{
            TargetGroupId           = '11111111-1111-1111-1111-111111111111'
            MaxDevices              = 10
            StaleSyncDays           = 7
            AllowedOperatingSystems = 'Windows'
            FailureThreshold        = 0.2
        }
    }

    It 'rejects a TargetGroupId that is not a GUID' {
        $badArgs = $script:baseArgs.Clone()
        $badArgs.TargetGroupId = 'not-a-guid'
        { Invoke-Main @badArgs -Mode Report } | Should -Throw '*GUID*'
    }

    It 'sends no reboots in Report mode' {
        $output = Invoke-Main @script:baseArgs -Mode Report
        Should -Invoke Invoke-DeviceReboot -Times 0 -Exactly
        ($output | Select-Object -Last 1 | ConvertFrom-Json).outcome | Should -Be 'Succeeded'
        @($output | ConvertFrom-Json | Where-Object status -eq 'WouldReboot').Count | Should -Be 2
    }

    It 'reboots every target in Reboot mode' {
        $null = Invoke-Main @script:baseArgs -Mode Reboot
        Should -Invoke Invoke-DeviceReboot -Times 2 -Exactly
    }

    It 'stops before any reboot when targets exceed MaxDevices' {
        $tightArgs = $script:baseArgs.Clone()
        $tightArgs.MaxDevices = 1
        { Invoke-Main @tightArgs -Mode Reboot } | Should -Throw '*over MaxDevices*'
        Should -Invoke Invoke-DeviceReboot -Times 0 -Exactly
    }

    It 'does nothing when the group has no devices' {
        Mock Get-TargetGroupDeviceId { , @() }
        $output = Invoke-Main @script:baseArgs -Mode Reboot -WarningAction SilentlyContinue
        Should -Invoke Get-IntuneManagedDevice -Times 0 -Exactly
        Should -Invoke Invoke-DeviceReboot -Times 0 -Exactly
        ($output | ConvertFrom-Json).outcome | Should -Be 'NoTargets'
    }

    It 'fails the job when too many reboot calls fail' {
        Mock Invoke-DeviceReboot { [pscustomobject]@{ Status = 'Failed'; Error = 'simulated' } }
        { Invoke-Main @script:baseArgs -Mode Reboot } | Should -Throw '*reboot calls failed*'
    }
}
