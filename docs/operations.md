# Operations

## Runbook parameters

| Parameter | Default | Notes |
|---|---|---|
| `TargetGroupId` | none | Object ID of the Entra ID group. Required. |
| `Mode` | `Report` | `Report` changes nothing. `Reboot` sends `rebootNow`. |
| `MaxDevices` | `200` | Hard cap. Over it, the job fails before any reboot. |
| `StaleSyncDays` | `7` | Skip devices not seen by Intune in this many days. `0` turns it off. |
| `AllowedOperatingSystems` | `Windows,iOS,iPadOS,Android` | Matched against `managedDevice.operatingSystem`. |
| `FailureThreshold` | `0.2` | Fraction of failed reboot calls that marks the job Failed. |

## Rollout

1. Deploy with `mode = 'Report'` and a small pilot group.
2. Run the runbook once from the portal and read the output. Check that every `WouldReboot` device is one you expect, and that skips have sensible reasons.
3. Switch the schedule to `Reboot` by redeploying with `mode = 'Reboot'`.
4. Grow the group in steps. Raise `MaxDevices` on purpose, never as a quick fix for a failed run.

## Reading results in Log Analytics

```kusto
AzureDiagnostics
| where ResourceProvider == "MICROSOFT.AUTOMATION"
| where Category == "JobStreams" and StreamType_s == "Output"
| where RunbookName_s == "Invoke-IntuneNightlyReboot"
| extend r = parse_json(ResultDescription)
| where r.type == "summary"
| project TimeGenerated, mode = tostring(r.mode), outcome = tostring(r.outcome),
          targets = toint(r.targets), sent = toint(r.sent), failed = toint(r.failed), skipped = toint(r.skipped)
| order by TimeGenerated desc
```

Swap `r.type == "summary"` for `r.type == "device"` to see per-device lines.

## When the alert fires

| Summary `outcome` | Meaning | What to do |
|---|---|---|
| `OverLimit` | More devices qualified than `MaxDevices`. Nothing was rebooted. | Check recent changes to the target group's membership first. |
| `FailureThresholdExceeded` | Too many `rebootNow` calls failed. | Read the per-device `error` fields. A 403 usually means a missing Graph permission. |
| (no summary line) | The job failed before the run started. | Usually a token or permission problem. Check the job's exception stream. |

## Stopping it

- **Pause:** disable the `nightly` schedule on the Automation account.
- **Make it harmless:** redeploy with `mode = 'Report'`.
- **Remove:** delete the resource group, then remove the Graph app role assignments from the managed identity's enterprise app.
