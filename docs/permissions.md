# Permissions

The runbook authenticates as the Automation account's **system-assigned managed identity**. There are no client secrets, certificates, or stored credentials.

## Microsoft Graph application permissions

Granted once with [`infra/Grant-GraphPermissions.ps1`](../infra/Grant-GraphPermissions.ps1), because Bicep can't assign Entra ID app roles.

| Permission | Why it's needed | Source |
|---|---|---|
| `DeviceManagementManagedDevices.PrivilegedOperations.All` | Required by `rebootNow`. It's the only permission that API accepts. | [rebootNow](https://learn.microsoft.com/graph/api/intune-devices-manageddevice-rebootnow) |
| `DeviceManagementManagedDevices.Read.All` | Lists Intune managed devices so the runbook can match them to the group. Least privileged option for this API. | [List managedDevices](https://learn.microsoft.com/graph/api/intune-devices-manageddevice-list) |
| `GroupMember.Read.All` | Reads the target group's transitive members. | [List group transitive members](https://learn.microsoft.com/graph/api/group-list-transitivemembers) |
| `Device.Read.All` | Without it, device members come back with only `id` and `@odata.type`, and the runbook needs `deviceId` to match Intune's `azureADDeviceId`. | [Limited information for inaccessible member objects](https://learn.microsoft.com/graph/permissions-overview#limited-information-returned-for-inaccessible-member-objects) |

`GroupMember.ReadBasic.All` is listed as the least privileged permission for the transitive members call. The repo uses `GroupMember.Read.All` until a lab run confirms that `ReadBasic` works with the device cast and `$select` query the runbook sends.

## Known limitation: tenant-wide scope

`PrivilegedOperations.All` is a tenant-wide application permission. Intune RBAC roles and scope tags are expected **not** to constrain app-only access _(to be verified in the lab)_. So the blast-radius controls live in the runbook:

- It acts **only** on devices that are members of one Entra ID group (`TargetGroupId`).
- It stops before any reboot if more devices qualify than `MaxDevices`, and that run is marked Failed so the alert fires.
- It does nothing if the group has no device members.
- It defaults to `Report` mode, which changes nothing.
- Membership of the target group should be restricted and audited, because adding a device to it is what puts the device in scope.

## Azure side

- The Automation account has `disableLocalAuth` set, so there are no webhooks or account keys to leak.
- The managed identity gets **no** Azure RBAC role. Job logs reach Log Analytics through a diagnostic setting, which doesn't need one.

## Not granted

- No `DeviceManagementManagedDevices.ReadWrite.All`
- No directory write permissions
- No Azure RBAC role assignments
