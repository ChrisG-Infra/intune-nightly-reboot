# Intune Nightly Reboot

Scheduled, unattended reboots of Intune-managed devices using **Azure Automation**, **Microsoft Graph**, and a **managed identity**, with no stored secrets.

> **Status:** 🚧 In progress. Being rebuilt and tested in a lab tenant.

## Problem

Shared and kiosk-style devices that run for weeks without a restart drift into a bad state: memory pressure, hung apps, and stale policy. That turns into a steady stream of "it's slow / it's frozen" tickets.

## Solution

An Azure Automation runbook runs on a nightly schedule and:

1. Authenticates to Microsoft Graph with the Automation account's **system-assigned managed identity**
2. Resolves the target device set from an **Entra ID group** (only devices in that group are touched)
3. Calls the Intune `rebootNow` action on each device
4. Writes a per-device result to the job output and Log Analytics
5. Raises an **Azure Monitor alert** if the job fails or the reboot failure rate crosses a threshold

## Results

In a production deployment of this pattern across a retail device fleet, device-related tickets dropped by roughly **88%** (from 10–15 a month to 1–2).

## Architecture

_Diagram coming soon: `docs/architecture.png`_

```
Schedule ──▶ Azure Automation runbook (PowerShell 7, managed identity)
                 │
                 ├─▶ Microsoft Graph: list group members → managedDevices
                 ├─▶ Microsoft Graph: POST /managedDevices/{id}/rebootNow
                 └─▶ Log Analytics ──▶ Azure Monitor alert rule
```

## Permissions

These are least privilege. See [`docs/permissions.md`](docs/permissions.md) for the reasoning behind each one.

## Platform support

| Platform | Supported | Notes |
|---|---|---|
| Windows 10/11 | ✅ | Lab-tested target |
| iOS / iPadOS | ✅ | **Supervised devices only** (ADE or Apple Configurator) |
| macOS | ✅ | Not lab-tested |
| Android Enterprise (dedicated / fully managed) | ✅ | Not lab-tested |

## Repository layout

```
runbook/   Azure Automation PowerShell runbook
infra/     Deployment (Automation account, managed identity, schedule, alert rule)
docs/      Permissions, architecture, operational notes
```

## Deploy

_Coming soon._

## License

MIT
