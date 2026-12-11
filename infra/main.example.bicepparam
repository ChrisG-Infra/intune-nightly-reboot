// Copy to main.local.bicepparam (git-ignored) and fill in your own values.
using 'main.bicep'

param targetGroupId = '00000000-0000-0000-0000-000000000000'
param alertEmail = 'you@example.com'
param runbookContentUri = 'https://raw.githubusercontent.com/ChrisG-Infra/intune-nightly-reboot/v0.1.0/runbook/Invoke-IntuneNightlyReboot.ps1'
param mode = 'Report'
param maxDevices = 200
