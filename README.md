# Intune Nightly Reboot

Scheduled, unattended reboots of Intune-managed devices using **Azure Automation**, **Microsoft Graph**, and a **managed identity**, with no stored secrets.

[![ci](https://github.com/ChrisG-Infra/intune-nightly-reboot/actions/workflows/ci.yml/badge.svg)](https://github.com/ChrisG-Infra/intune-nightly-reboot/actions/workflows/ci.yml)

> **Status:** Runbook, infrastructure as code, and unit tests are complete. Live validation in a lab tenant is next.

## Problem

Shared and kiosk-style devices that run for weeks without a restart drift into a bad state: memory pressure, hung apps, and stale policy. That turns into a steady stream of "it's slow / it's frozen" tickets.

## Solution

An Azure Automation runbook runs on a nightly schedule and:

1. Authenticates to Microsoft Graph with the Automation account's **system-assigned managed identity**
2. Resolves the target device set from an **Entra ID group** (only devices in that group are touched)
3. Skips devices it shouldn't touch: disallowed OS, unsupervised iOS/iPadOS, or not seen by Intune recently
4. Refuses to run if more devices qualify than a configured maximum
5. Calls the Intune `rebootNow` action on each device, or only reports what it would do in **Report** mode
6. Writes a per-device result to the job output and Log Analytics
7. Raises an **Azure Monitor alert** if the job fails or the reboot failure rate crosses a threshold

## Results

In a production deployment of this pattern on a retail device fleet, the nightly reboot shipped together with a separate scheduled storage-cleanup job. Together, the two jobs cut device-related tickets by roughly **88%** (from 10–15 a month to 1–2). The drop reflects both jobs, not the reboot alone.

This repository is a clean rebuild of the reboot pattern for a lab tenant. It contains no code or data from that deployment.

## Architecture

```mermaid
flowchart LR
    S[Nightly schedule] --> R[Automation runbook<br/>PowerShell 7.4]
    R -- managed identity token --> G[(Microsoft Graph)]
    R -- Report or Reboot --> RN[rebootNow per device]
    R -- job streams --> L[Log Analytics]
    R -- job status --> A[Metric alert] --> E[Email]
```

Step-by-step flow: [`docs/architecture.md`](docs/architecture.md)

## Safety controls

| Control | How |
|---|---|
| Scope | Only devices in one Entra ID group, including nested groups |
| Dry run | `Mode = Report` is the default and changes nothing |
| Blast radius | Over `MaxDevices`, the job fails before any reboot |
| Failure rate | Over `FailureThreshold`, the job is marked Failed and alerts |
| Offline devices | Skipped after `StaleSyncDays` without an Intune check-in |
| Secrets | None. Managed identity only, local auth disabled on the Automation account |

## Permissions

Four Microsoft Graph application permissions, no Azure RBAC role. See [`docs/permissions.md`](docs/permissions.md) for the reasoning behind each one and the known tenant-wide limitation.

## Platform support

| Platform | Supported | Notes |
|---|---|---|
| Windows 10/11 | ✅ | Lab-tested target |
| iOS / iPadOS | ✅ | **Supervised devices only** (ADE or Apple Configurator). Unsupervised devices are skipped. |
| macOS | ✅ | Not lab-tested. Not in the default `AllowedOperatingSystems`. |
| Android Enterprise (dedicated / fully managed) | ✅ | Not lab-tested |

## Repository layout

```
runbook/   Azure Automation PowerShell runbook
infra/     Bicep template, example parameters, Graph permission grant script
tests/     Pester unit tests (Graph is mocked)
docs/      Architecture, permissions, operations, sample output
.github/   CI: PSScriptAnalyzer, Pester, Bicep build, gitleaks
```

## Deploy

Prerequisites: Azure CLI with Bicep, PowerShell 7, the `Microsoft.Graph.Authentication` and `Microsoft.Graph.Applications` modules, an Intune-licensed tenant, and an Entra ID group of pilot devices.

```bash
# 1. Resource group and infrastructure (starts in Report mode)
az group create --name rg-intune-nightly-reboot --location eastus
cp infra/main.example.bicepparam infra/main.local.bicepparam   # fill in your values; pin runbookContentUri to a release tag
az deployment group create \
  --resource-group rg-intune-nightly-reboot \
  --parameters infra/main.local.bicepparam \
  --query properties.outputs
```

```powershell
# 2. Grant Graph permissions to the managed identity (preview first with -WhatIf)
./infra/Grant-GraphPermissions.ps1 -ManagedIdentityObjectId <managedIdentityPrincipalId> -WhatIf
./infra/Grant-GraphPermissions.ps1 -ManagedIdentityObjectId <managedIdentityPrincipalId>
```

3. Start the runbook once from the portal in `Report` mode and read the output.
4. When the output looks right, redeploy with `mode = 'Reboot'`.

Rollout, log queries and what to do when the alert fires: [`docs/operations.md`](docs/operations.md)

## Testing

```powershell
Invoke-Pester ./tests -Output Detailed
Invoke-ScriptAnalyzer -Path ./runbook -Recurse -Severity Warning, Error
```

The unit tests mock Microsoft Graph and the managed identity endpoint, so they run anywhere. CI runs them on every pull request.

## Cost

Small. The Automation account runs one short job a night, and Log Analytics ingests a few lines per device. Check current Azure Automation and Log Analytics pricing for your region.

## Limitations

- `PrivilegedOperations.All` can't be scoped to a subset of devices, so the group and `MaxDevices` are the guardrails.
- `rebootNow` is queued by Intune. A device that is offline gets the restart when it next checks in.
- The schedule follows the time zone you set. Devices in other time zones restart at the same instant, not the same local time.

## License

MIT
