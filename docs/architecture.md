# Architecture

```mermaid
flowchart LR
    S[Nightly schedule] --> R[Automation runbook<br/>PowerShell 7.4]
    R -- managed identity token --> G[(Microsoft Graph)]
    G -- group device members --> R
    G -- Intune managed devices --> R
    R -- filter + blast-radius check --> D{Mode}
    D -- Report --> O[Job output only]
    D -- Reboot --> RN[POST rebootNow per device]
    R -- job streams --> L[Log Analytics]
    R -- job status metric --> A[Metric alert<br/>Failed / Suspended / Stopped]
    A --> E[Email action group]
```

## Run order

1. **Token.** The runbook asks the Automation managed identity endpoint (`IDENTITY_ENDPOINT`, `IDENTITY_HEADER`) for a Microsoft Graph token. No modules, no secrets.
2. **Scope.** `GET /groups/{id}/transitiveMembers/microsoft.graph.device` returns the device members of the target group, including nested groups.
3. **Inventory.** `GET /deviceManagement/managedDevices` lists Intune devices, joined to the group on `azureADDeviceId`.
4. **Filter.** Each device in the group is a target or a skip, with a reason:
   - `OsNotAllowed`: operating system not in `AllowedOperatingSystems`
   - `NotSupervised`: iOS or iPadOS device that isn't supervised (Intune can't remotely restart those)
   - `StaleSync`: no Intune check-in for `StaleSyncDays`, so it is probably offline
5. **Blast radius.** Zero targets ends the run quietly. More than `MaxDevices` throws before any reboot.
6. **Act.** In `Reboot` mode, `POST /deviceManagement/managedDevices/{id}/rebootNow` for each target. In `Report` mode, nothing is sent.
7. **Record.** One JSON line per device and a summary line go to the job output, which the diagnostic setting forwards to Log Analytics.
8. **Alert.** If the failure rate is over `FailureThreshold`, the runbook throws. Any Failed, Suspended or Stopped job trips the `TotalJob` metric alert.

All Graph calls page through `@odata.nextLink` and retry on 429 and 5xx, honoring `Retry-After`.
