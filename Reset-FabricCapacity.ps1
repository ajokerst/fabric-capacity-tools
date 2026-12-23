<#
.SYNOPSIS
    Big Red Button: force-reset a Microsoft Fabric capacity (F SKU) by pausing and resuming it.

.DESCRIPTION
    Pausing a Fabric capacity bills any carried-forward overage immediately and clears it,
    which ends throttling ("Unable to load model due to reaching capacity limits").
    Resuming brings the capacity back with a clean slate.

    WARNING: anything running on the capacity (refreshes, pipelines, notebooks) is cancelled
    while it is paused. Reports on it are unavailable for the few minutes it takes.

    Only works for Fabric F SKUs (Microsoft.Fabric/capacities). P SKUs cannot be paused.

    Needs: Az.Accounts module, and Contributor (or Owner) on the capacity resource in Azure.
    Fabric admin role alone is not enough.

.EXAMPLE
    .\Reset-FabricCapacity.ps1
    Searches every subscription you can see, lists the Fabric capacities as a numbered table,
    and asks which one to reset.

.EXAMPLE
    .\Reset-FabricCapacity.ps1 -SubscriptionId <sub-id> -CapacityName mycapacity -Confirm:$false
    Resets without the pick list or the confirmation prompt.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [string] $SubscriptionId,
    [string] $CapacityName,
    [ValidateRange(1, 240)]
    [int]    $TimeoutMinutes = 15
)

$ErrorActionPreference = 'Stop'
$api = '2023-11-01'

# ---- Login ---------------------------------------------------------------
if (-not (Get-Module -ListAvailable -Name Az.Accounts)) {
    throw "Az.Accounts module missing. Run: Install-Module Az.Accounts -Scope CurrentUser"
}
Import-Module Az.Accounts
# -WhatIf is for the pause/resume only; signing in and reading must still happen.
function Connect-ForReset {
    $WhatIfPreference = $false
    Connect-AzAccount | Out-Null
}
if (-not (Get-AzContext)) { Connect-ForReset }

# ---- Helpers -------------------------------------------------------------
function Invoke-Arm {
    param([string] $Method, [string] $Path)
    $WhatIfPreference  = $false   # the script's own ShouldProcess decides what runs
    $ConfirmPreference = 'None'
    $r = Invoke-AzRestMethod -Method $Method -Path $Path
    if ($r.StatusCode -ge 400) { throw "$Method $Path failed ($($r.StatusCode)): $($r.Content)" }
    return $r
}

function Get-CapacityState {
    param([string] $Id)
    return ((Invoke-Arm -Method GET -Path "$($Id)?api-version=$api").Content | ConvertFrom-Json).properties.state
}

function Wait-CapacityState {
    param([string] $Id, [string[]] $Target)
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    do {
        Start-Sleep -Seconds 10
        # A single failed status read must not abandon a half-finished reset.
        try { $s = Get-CapacityState -Id $Id }
        catch { Write-Host "  status check failed, retrying: $($_.Exception.Message)" -ForegroundColor DarkGray; continue }
        Write-Host ("  {0:HH:mm:ss}  state = {1}" -f (Get-Date), $s)
        if ($s -in $Target) { return $s }
    } while ((Get-Date) -lt $deadline)
    throw "Timed out after $TimeoutMinutes min waiting for state: $($Target -join ' / ')"
}

# ---- Find subscriptions --------------------------------------------------
if ($SubscriptionId) {
    $subs = @(Get-AzSubscription -SubscriptionId $SubscriptionId)
}
else {
    # Warnings are captured (not thrown away): when the cached login is stale, the
    # real reason (expired token, MFA needed) only shows up as a warning here.
    $subWarn = @()
    $subs = @(Get-AzSubscription -WarningAction SilentlyContinue -WarningVariable subWarn |
              Where-Object { $_.State -eq 'Enabled' } |
              Sort-Object Id -Unique)
    if ($subs.Count -eq 0) {
        Write-Host "No enabled subscriptions from the cached login. Signing in again..." -ForegroundColor Yellow
        foreach ($w in $subWarn) { Write-Host "  $w" -ForegroundColor DarkGray }
        Connect-ForReset
        $subWarn = @()
        $subs = @(Get-AzSubscription -WarningAction SilentlyContinue -WarningVariable subWarn |
                  Where-Object { $_.State -eq 'Enabled' } |
                  Sort-Object Id -Unique)
        if ($subs.Count -eq 0) {
            foreach ($w in $subWarn) { Write-Host "  $w" -ForegroundColor DarkGray }
        }
    }
}
if ($subs.Count -eq 0) {
    $ctx = Get-AzContext
    throw "No enabled Azure subscriptions visible to $($ctx.Account.Id) in tenant $($ctx.Tenant.Id), even after a fresh sign-in. Check that your Contributor role on the capacity is still assigned (and activated, if it is a PIM role)."
}
Write-Host "Searching $($subs.Count) subscription(s) for Fabric capacities..."

# ---- Find capacities -----------------------------------------------------
$caps = @()
foreach ($sub in $subs) {
    try {
        $list = (Invoke-Arm -Method GET -Path "/subscriptions/$($sub.Id)/providers/Microsoft.Fabric/capacities?api-version=$api").Content | ConvertFrom-Json
        foreach ($c in @($list.value)) {
            $caps += [pscustomobject]@{
                Name          = $c.name
                Sku           = $c.sku.name
                State         = $c.properties.state
                ResourceGroup = ($c.id -split '/')[4]
                Subscription  = $sub.Name
                Id            = $c.id
            }
        }
    }
    catch {
        Write-Host "  skipped subscription '$($sub.Name)': $($_.Exception.Message)" -ForegroundColor DarkGray
    }
}
if ($caps.Count -eq 0) {
    throw "No Fabric capacities found in: $(($subs | ForEach-Object Name) -join ', '). If yours is a P SKU it cannot be paused."
}

# Out-Host forces the table to print NOW. Without it, PowerShell buffers table
# output and Read-Host shows its prompt before the list appears.
$i = 0
$caps | ForEach-Object {
    $i++
    [pscustomobject]@{
        '#'           = $i
        Name          = $_.Name
        Sku           = $_.Sku
        State         = $_.State
        ResourceGroup = $_.ResourceGroup
        Subscription  = $_.Subscription
    }
} | Format-Table -AutoSize | Out-Host

if (-not $CapacityName) {
    $CapacityName = Read-Host "Enter # (1-$($caps.Count)) or capacity name to reset"
}

$n = 0
if ([int]::TryParse($CapacityName, [ref]$n)) {
    if ($n -lt 1 -or $n -gt $caps.Count) { throw "Invalid selection '$CapacityName'." }
    $cap = $caps[$n - 1]
}
else {
    $match = @($caps | Where-Object { $_.Name -eq $CapacityName })
    if ($match.Count -eq 0) { throw "Capacity '$CapacityName' not found." }
    if ($match.Count -gt 1) { throw "More than one capacity is named '$CapacityName'. Rerun and pick by #." }
    $cap = $match[0]
}

$id    = $cap.Id
$state = Get-CapacityState -Id $id
Write-Host "Capacity '$($cap.Name)' ($($cap.Sku), $($cap.Subscription)) is currently: $state"

# ---- How to resume by hand -----------------------------------------------
$subId      = ($id -split '/')[2]
$resumeHelp = @"
To resume '$($cap.Name)', either:
  - run:  .\Reset-FabricCapacity.ps1 -SubscriptionId $subId -CapacityName $($cap.Name)
    (on a paused capacity this only resumes it), or
  - Azure portal > the Fabric capacity '$($cap.Name)' (resource group $($cap.ResourceGroup)) > Resume.
"@

if ($state -eq 'Active') {
    $action = 'PAUSE then RESUME capacity (cancels running jobs)'
}
elseif ($state -in 'Paused', 'Suspended') {
    $action = 'RESUME capacity (starts billing)'
}
else {
    throw "Capacity is in transitional state '$state'. Wait a minute and rerun."
}
if (-not $PSCmdlet.ShouldProcess($cap.Name, $action)) {
    if ($state -ne 'Active') {
        Write-Host "Nothing was changed: '$($cap.Name)' is still PAUSED.`n$resumeHelp" -ForegroundColor Yellow
    }
    return
}

$resumeSent = $false
$done       = $false
try {
    # ---- Pause -----------------------------------------------------------
    if ($state -eq 'Active') {
        Write-Host 'Pausing...' -ForegroundColor Yellow
        Invoke-Arm -Method POST -Path "$id/suspend?api-version=$api" | Out-Null
        Wait-CapacityState -Id $id -Target 'Paused', 'Suspended' | Out-Null
    }

    # ---- Resume ----------------------------------------------------------
    Write-Host 'Resuming...' -ForegroundColor Yellow
    Invoke-Arm -Method POST -Path "$id/resume?api-version=$api" | Out-Null
    $resumeSent = $true
    Wait-CapacityState -Id $id -Target 'Active' | Out-Null
    $done = $true
}
finally {
    # Runs on errors, timeouts and Ctrl+C: never leave quietly with a paused capacity.
    if (-not $done) {
        # Write-Host, not Write-Warning: it still prints while Ctrl+C is stopping the script.
        Write-Host "WARNING: the reset did not finish. '$($cap.Name)' MAY BE OR BECOME PAUSED.`n$resumeHelp" -ForegroundColor Yellow
        $now = 'unknown'
        try { $now = Get-CapacityState -Id $id } catch { Write-Host "  could not read state: $($_.Exception.Message)" }
        Write-Host "  last state seen: $now" -ForegroundColor Yellow
        if (-not $resumeSent -and $now -in 'Paused', 'Suspended') {
            try {
                Invoke-Arm -Method POST -Path "$id/resume?api-version=$api" | Out-Null
                Write-Host 'A resume request was sent. Check that the state becomes Active.' -ForegroundColor Yellow
            }
            catch { Write-Host "Automatic resume failed: $($_.Exception.Message)" -ForegroundColor Yellow }
        }
    }
}

Write-Host "Done. '$($cap.Name)' is Active. Reload the report." -ForegroundColor Green
