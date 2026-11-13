# Permissions

The runbook authenticates as the Automation account's **system-assigned managed identity**. There are no client secrets, certificates, or stored credentials.

## Microsoft Graph application permissions

| Permission | Why it's needed | Source |
|---|---|---|
| `DeviceManagementManagedDevices.PrivilegedOperations.All` | Required by `rebootNow`. It's the only permission that API accepts. | [rebootNow action](https://learn.microsoft.com/graph/api/intune-devices-manageddevice-rebootnow) |
| `DeviceManagementManagedDevices.Read.All` | Lists managed devices so the runbook can resolve which ones to reboot | _TBD: confirm during planning_ |
| `GroupMember.Read.All` | Reads the membership of the target Entra ID group | _TBD: confirm during planning_ |

## Known limitation: tenant-wide scope

`PrivilegedOperations.All` is a tenant-wide application permission. Intune RBAC scope tags are expected **not** to constrain app-only access _(to be verified during planning)_. So the blast-radius control lives in the runbook:

- The runbook acts **only** on devices that are members of a single, named Entra ID group
- The runbook exits without action if the group resolves to zero devices or more than a configured maximum
- Membership changes to that group should be restricted and audited

## Not granted

- No `DeviceManagementManagedDevices.ReadWrite.All`
- No directory write permissions
- No Azure RBAC beyond what the Automation account needs to write job logs
