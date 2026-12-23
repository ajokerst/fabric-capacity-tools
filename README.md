# Fabric capacity tools

Two PowerShell scripts for Microsoft Fabric F SKU capacities: one pauses and resumes a throttled capacity, the other checks that semantic models on it answer queries again. They are for Fabric and Power BI administrators who need to recover from "capacity limit" errors quickly.

- `Reset-FabricCapacity.ps1` pauses then resumes a capacity.
- `Test-FabricHealth.ps1` is a read-only health check.

## Read before running the reset

Pausing cancels whatever is running on the capacity (refreshes, pipelines, notebooks), makes its reports unavailable for a few minutes, and bills carried-forward overage immediately. Resuming starts billing again. P SKUs cannot be paused.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7.
- The `Az.Accounts` module.

## Permissions

- Reset: Contributor or Owner on the capacity resource in Azure. The Fabric administrator role alone is not enough.
- Health check: membership of the workspaces to be checked, with Build permission on their semantic models. The tenant setting "Semantic model Execute Queries REST API" must be on.

## Install

1. Press the Windows key, type `PowerShell`, press Enter.
2. Run `Install-Module Az.Accounts -Scope CurrentUser`. Answer `Y` if asked.
3. On this repository's page click **Code**, then **Download ZIP**.
4. In File Explorer right-click the ZIP, click **Properties**, tick **Unblock** if shown, click **OK**.
5. Right-click the ZIP, click **Extract All**, click **Extract**.
6. In PowerShell, `cd` to the extracted folder. If scripts are blocked, run `Set-ExecutionPolicy -Scope Process Bypass`.

## Reset a capacity

1. Preview without changing anything: `.\Reset-FabricCapacity.ps1 -WhatIf`
2. Run `.\Reset-FabricCapacity.ps1`.
3. Sign in in the browser window if one opens.
4. At `Enter # (1-N) or capacity name to reset`, type the number or name and press Enter.
5. At the confirmation prompt type `Y` and press Enter. `N` changes nothing.
6. Wait until it prints `Done`. A state line appears every 10 seconds.

Without prompts: `.\Reset-FabricCapacity.ps1 -SubscriptionId 00000000-0000-0000-0000-000000000000 -CapacityName mycapacity -Confirm:$false`

If the capacity is already paused, the script only resumes it (after confirmation).

### If it fails part way

The script prints how to resume and, if the capacity reads as paused and no resume request had succeeded, tries one. Always confirm the state yourself:

1. Run the same command again (on a paused capacity it only resumes), or
2. Open https://portal.azure.com, search `Microsoft Fabric`, click **Microsoft Fabric**, click your capacity, click **Resume**.

If you close the PowerShell window or the computer sleeps during a reset, nothing can resume it for you. Check the portal.

## Check health

1. Run `.\Test-FabricHealth.ps1`.
2. Type the capacity number or name and press Enter.
3. Read the table and the final `PASS` or `NOT HEALTHY` line.

## Parameters

| Script | Parameter | Default | Meaning |
|---|---|---|---|
| Reset | `-SubscriptionId` | all enabled | Search only this subscription |
| Reset | `-CapacityName` | ask | Name or list number |
| Reset | `-TimeoutMinutes` | 15 | Longest wait for each of pause and resume (1-240) |
| Reset | `-WhatIf` | off | Show what would happen; send no pause or resume |
| Reset | `-Confirm:$false` | off | Skip the confirmation |
| Health | `-CapacityName` | ask | Name or list number |
| Health | `-MaxModels` | 25 | Most models to test |

## What it changes and writes

The reset changes only the capacity's running state. The health check runs `EVALUATE ROW("ok", 1)` against each model and reads its latest refresh; it changes nothing, though these queries count as capacity usage. Neither script writes files. The Az module keeps its own sign-in cache in your user profile.

## Known limitations

- Scripts use your current Az sign-in and tenant. To use another tenant run `Connect-AzAccount -TenantId contoso.onmicrosoft.com` first.
- Capacity lists are read from the first page of results only.
- The health check sees only workspaces you belong to. A model can fail for reasons unrelated to capacity (no Build permission, broken data source, the API's per-user request limit). Read the error.
- Tested with stubbed Azure cmdlets only, not against a real capacity.

## Troubleshooting

| Symptom | What to do |
|---|---|
| "Az.Accounts module missing" | Run the install command above. |
| "No enabled Azure subscriptions" | Run `Connect-AzAccount`; activate your role if it is time-limited (PIM). |
| "No Fabric capacities found" | Check your Azure role. P SKUs are not listed. |
| "transitional state" | Wait a minute and run again. |
| 403 on pause or resume | You need Contributor or Owner on the capacity. |

## Tests

`pwsh -NoProfile -File .\tests\Test-Scripts.ps1` (about a minute; one test waits for a real timeout).

## License

MIT. See `LICENSE`.
