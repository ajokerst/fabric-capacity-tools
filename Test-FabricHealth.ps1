<#
.SYNOPSIS
    Health check for a Fabric / Power BI capacity. Run after Reset-FabricCapacity.ps1.

.DESCRIPTION
    1. Lists the capacities you can see (numbered) and their state.
    2. For the capacity you pick, finds every workspace on it that you are a member of.
    3. For each semantic model in those workspaces:
         - runs a tiny DAX query (EVALUATE ROW("ok", 1)) through the executeQueries API.
           This is an interactive request, the same kind a report makes, so if the
           capacity is still throttled it fails with the capacity error.
         - shows the status and end time of the latest refresh.
    4. Prints a PASS / FAIL summary.

    Only sees workspaces you are a member of. Read-only: changes nothing.

    Needs: Az.Accounts module. The tenant setting "Semantic model Execute Queries REST API"
    must be on (it is on by default).

.EXAMPLE
    .\Test-FabricHealth.ps1
.EXAMPLE
    .\Test-FabricHealth.ps1 -CapacityName mycapacity -MaxModels 50
#>
[CmdletBinding()]
param(
    [string] $CapacityName,
    [ValidateRange(1, 10000)]
    [int]    $MaxModels = 25
)

$ErrorActionPreference = 'Stop'

# ---- Login ---------------------------------------------------------------
if (-not (Get-Module -ListAvailable -Name Az.Accounts)) {
    throw "Az.Accounts module missing. Run: Install-Module Az.Accounts -Scope CurrentUser"
}
Import-Module Az.Accounts
if (-not (Get-AzContext)) { Connect-AzAccount | Out-Null }

# Newer Az.Accounts returns the token as a SecureString, older as plain text. Handle both.
$t   = Get-AzAccessToken -ResourceUrl 'https://analysis.windows.net/powerbi/api' -WarningAction SilentlyContinue
$tok = if ($t.Token -is [System.Security.SecureString]) {
           [System.Net.NetworkCredential]::new('', $t.Token).Password
       } else { $t.Token }
$headers = @{ Authorization = "Bearer $tok" }
$base    = 'https://api.powerbi.com/v1.0/myorg'

# ---- Helpers -------------------------------------------------------------
function Invoke-Pbi {
    param([string] $Method = 'GET', [string] $Uri, [string] $Body)
    $p = @{ Method = $Method; Uri = "$base/$Uri"; Headers = $headers; ContentType = 'application/json' }
    if ($Body) { $p.Body = $Body }
    return Invoke-RestMethod @p
}

function Get-ErrorText {
    param($Err)
    $msg = if ($Err.ErrorDetails -and $Err.ErrorDetails.Message) { $Err.ErrorDetails.Message } else { $Err.Exception.Message }
    $msg = ($msg -replace '\s+', ' ').Trim()
    if ($msg.Length -gt 300) { $msg = $msg.Substring(0, 300) + '...' }
    return $msg
}

# ---- Pick capacity -------------------------------------------------------
$caps = @((Invoke-Pbi -Uri 'capacities').value)
if ($caps.Count -eq 0) { throw 'No capacities visible to your account.' }

$i = 0
$caps | ForEach-Object {
    $i++
    [pscustomobject]@{ '#' = $i; Name = $_.displayName; Sku = $_.sku; State = $_.state; Region = $_.region }
} | Format-Table -AutoSize | Out-Host

if (-not $CapacityName) {
    $CapacityName = Read-Host "Enter # (1-$($caps.Count)) or capacity name to check"
}
$n = 0
if ([int]::TryParse($CapacityName, [ref]$n)) {
    if ($n -lt 1 -or $n -gt $caps.Count) { throw "Invalid selection '$CapacityName'." }
    $cap = $caps[$n - 1]
}
else {
    $match = @($caps | Where-Object { $_.displayName -eq $CapacityName })
    if ($match.Count -ne 1) { throw "Capacity '$CapacityName' not found (or not unique). Rerun and pick by #." }
    $cap = $match[0]
}

$capColor = if ($cap.state -eq 'Active') { 'Green' } else { 'Red' }
Write-Host "Capacity '$($cap.displayName)' state: $($cap.state)" -ForegroundColor $capColor

# ---- Find semantic models on that capacity -------------------------------
$ws = @((Invoke-Pbi -Uri 'groups?$top=5000').value | Where-Object { $_.capacityId -eq $cap.id })
Write-Host "Workspaces on this capacity that you are a member of: $($ws.Count)"

$models = @()
foreach ($w in $ws) {
    try {
        foreach ($d in @((Invoke-Pbi -Uri "groups/$($w.id)/datasets").value)) {
            $models += [pscustomobject]@{ WsId = $w.id; Workspace = $w.name; Id = $d.id; Model = $d.name }
        }
    }
    catch { Write-Host "  skipped workspace '$($w.name)': $(Get-ErrorText $_)" -ForegroundColor DarkGray }
}
if ($models.Count -eq 0) { throw 'No semantic models found in your workspaces on this capacity.' }
$total = $models.Count
if ($models.Count -gt $MaxModels) {
    Write-Host "Found $($models.Count) models. Testing the first $MaxModels (use -MaxModels to change)." -ForegroundColor Yellow
    $models = $models | Select-Object -First $MaxModels
}

# ---- Test each model -----------------------------------------------------
$query   = '{"queries":[{"query":"EVALUATE ROW(\"ok\", 1)"}],"serializerSettings":{"includeNulls":true}}'
$results = @()
foreach ($m in $models) {
    Write-Host "  testing $($m.Workspace) / $($m.Model)..."
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        Invoke-Pbi -Method POST -Uri "groups/$($m.WsId)/datasets/$($m.Id)/executeQueries" -Body $query | Out-Null
        $status = 'OK'; $err = ''
    }
    catch { $status = 'FAIL'; $err = Get-ErrorText $_ }
    $sw.Stop()

    try {
        $r  = @((Invoke-Pbi -Uri "groups/$($m.WsId)/datasets/$($m.Id)/refreshes?`$top=1").value) | Select-Object -First 1
        $lr = if ($r) { "$($r.status) $($r.endTime)" } else { 'none' }
    }
    catch { $lr = 'n/a' }

    $results += [pscustomobject]@{
        Workspace   = $m.Workspace
        Model       = $m.Model
        Query       = $status
        Ms          = $sw.ElapsedMilliseconds
        LastRefresh = $lr
        Error       = $err
    }
}

# ---- Report --------------------------------------------------------------
$results | Select-Object Workspace, Model, Query, Ms, LastRefresh | Format-Table -AutoSize | Out-Host

$fails = @($results | Where-Object { $_.Query -eq 'FAIL' })
foreach ($f in $fails) { Write-Host "FAIL  $($f.Workspace) / $($f.Model): $($f.Error)" -ForegroundColor Red }

$skipNote = if ($total -gt $results.Count) { " ($($total - $results.Count) model(s) not tested.)" } else { '' }
if ($cap.state -eq 'Active' -and $fails.Count -eq 0) {
    Write-Host "PASS: capacity Active, $($results.Count) of $($results.Count) models answered a query.$skipNote" -ForegroundColor Green
}
else {
    Write-Host "NOT HEALTHY: capacity $($cap.state), $($fails.Count) of $($results.Count) models failed." -ForegroundColor Red
}