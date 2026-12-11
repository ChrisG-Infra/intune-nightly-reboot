// Intune Nightly Reboot: Azure Automation account, runbook, schedule, logging and alert.
// Deploy to a resource group. Graph permissions for the managed identity are granted
// separately with Grant-GraphPermissions.ps1, because ARM cannot assign Entra app roles.

targetScope = 'resourceGroup'

@description('Azure region for the Automation account and Log Analytics workspace.')
param location string = resourceGroup().location

@description('Short prefix used in resource names.')
@maxLength(10)
param namePrefix string = 'inr'

@description('Object ID of the Entra ID group whose device members may be rebooted.')
param targetGroupId string

@description('Report lists what would happen and changes nothing. Switch to Reboot after a clean Report run.')
@allowed([
  'Report'
  'Reboot'
])
param mode string = 'Report'

@description('The job stops before any reboot if more devices than this qualify.')
@minValue(1)
@maxValue(5000)
param maxDevices int = 200

@description('Skip devices that have not synced with Intune for this many days. 0 turns the check off.')
@minValue(0)
param staleSyncDays int = 7

@description('Comma-separated operating systems to include, matched against managedDevice.operatingSystem.')
param allowedOperatingSystems string = 'Windows,iOS,iPadOS,Android'

@description('Fraction of reboot calls (0 to 1) allowed to fail before the job is marked Failed.')
param failureThreshold string = '0.2'

@description('Raw URL of the runbook file. Pin it to a release tag or commit SHA, not a branch.')
param runbookContentUri string

@description('Email address that receives the failed-job alert.')
param alertEmail string

@description('Time zone for the nightly schedule (IANA name).')
param scheduleTimeZone string = 'America/New_York'

@description('Local time of day for the nightly run, HH:mm.')
param scheduleTime string = '02:00'

@description('Used only to compute the first run date. Leave the default.')
param baseTime string = utcNow('yyyy-MM-dd')

@description('Log Analytics retention in days.')
@minValue(30)
@maxValue(730)
param logRetentionDays int = 30

param tags object = {
  project: 'intune-nightly-reboot'
}

var runbookName = 'Invoke-IntuneNightlyReboot'
var firstRunDate = dateTimeAdd(baseTime, 'P1D', 'yyyy-MM-dd')

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: '${namePrefix}-law'
  location: location
  tags: tags
  properties: {
    sku: {
      name: 'PerGB2018'
    }
    retentionInDays: logRetentionDays
  }
}

resource automation 'Microsoft.Automation/automationAccounts@2024-10-23' = {
  name: '${namePrefix}-aa'
  location: location
  tags: tags
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    sku: {
      name: 'Basic'
    }
    // No webhooks or Run As style keys: the runbook only uses its managed identity.
    disableLocalAuth: true
    publicNetworkAccess: true
  }
}

// PowerShell 7.4 is only offered through Runtime environments.
resource runtime 'Microsoft.Automation/automationAccounts/runtimeEnvironments@2024-10-23' = {
  parent: automation
  name: 'PowerShell-7-4'
  location: location
  tags: tags
  properties: {
    description: 'PowerShell 7.4, no extra modules. The runbook calls Graph over REST.'
    runtime: {
      language: 'PowerShell'
      version: '7.4'
    }
  }
}

resource runbook 'Microsoft.Automation/automationAccounts/runbooks@2024-10-23' = {
  parent: automation
  name: runbookName
  location: location
  tags: tags
  properties: {
    description: 'Reboots Intune-managed devices in one Entra ID group.'
    runbookType: 'PowerShell'
    runtimeEnvironment: runtime.name
    logProgress: false
    logVerbose: false
    publishContentLink: {
      uri: runbookContentUri
    }
  }
}

resource schedule 'Microsoft.Automation/automationAccounts/schedules@2024-10-23' = {
  parent: automation
  name: 'nightly'
  properties: {
    description: 'Nightly reboot window'
    frequency: 'Day'
    interval: 1
    startTime: '${firstRunDate}T${scheduleTime}:00'
    timeZone: scheduleTimeZone
  }
}

resource jobSchedule 'Microsoft.Automation/automationAccounts/jobSchedules@2024-10-23' = {
  parent: automation
  // Job schedule names must be GUIDs; derive one so redeploys stay idempotent.
  name: guid(automation.id, runbook.name, schedule.name)
  properties: {
    runbook: {
      name: runbook.name
    }
    schedule: {
      name: schedule.name
    }
    parameters: {
      TargetGroupId: targetGroupId
      Mode: mode
      MaxDevices: string(maxDevices)
      StaleSyncDays: string(staleSyncDays)
      AllowedOperatingSystems: allowedOperatingSystems
      FailureThreshold: failureThreshold
    }
  }
}

resource diagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  name: 'to-log-analytics'
  scope: automation
  properties: {
    workspaceId: workspace.id
    logs: [
      {
        categoryGroup: 'allLogs'
        enabled: true
      }
    ]
  }
}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: '${namePrefix}-ag'
  location: 'global'
  tags: tags
  properties: {
    groupShortName: 'nightlyrbt'
    enabled: true
    emailReceivers: [
      {
        name: 'owner'
        emailAddress: alertEmail
        useCommonAlertSchema: true
      }
    ]
  }
}

// Fires when the runbook job ends Failed, Suspended or Stopped.
// The runbook throws on OverLimit and on too many failed reboots, so both land here.
resource failedJobAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: '${namePrefix}-runbook-failed'
  location: 'global'
  tags: tags
  properties: {
    description: 'Nightly reboot runbook did not complete.'
    severity: 2
    enabled: true
    scopes: [
      automation.id
    ]
    evaluationFrequency: 'PT15M'
    windowSize: 'PT1H'
    autoMitigate: false
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          criterionType: 'StaticThresholdCriterion'
          name: 'FailedJobs'
          metricNamespace: 'Microsoft.Automation/automationAccounts'
          metricName: 'TotalJob'
          dimensions: [
            {
              name: 'Runbook'
              operator: 'Include'
              values: [
                runbook.name
              ]
            }
            {
              name: 'Status'
              operator: 'Include'
              values: [
                'Failed'
                'Suspended'
                'Stopped'
              ]
            }
          ]
          operator: 'GreaterThan'
          threshold: 0
          timeAggregation: 'Total'
        }
      ]
    }
    actions: [
      {
        actionGroupId: actionGroup.id
      }
    ]
  }
}

output automationAccountName string = automation.name
output managedIdentityPrincipalId string = automation.identity.principalId
output runbookName string = runbook.name
output workspaceName string = workspace.name
