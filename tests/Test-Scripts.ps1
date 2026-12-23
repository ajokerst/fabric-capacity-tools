# Offline tests: the Az cmdlets and REST calls are replaced by stubs; nothing reaches Azure.
# Run:  pwsh -NoProfile -File .\tests\Test-Scripts.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$script:fail = 0; $script:count = 0
function Assert($cond, $what) { $script:count++; if (-not $cond) { $script:fail++; Write-Host "FAIL: $what" -ForegroundColor Red } }

# ---- stubs (functions take priority over cmdlets) -------------------------
function global:Get-Module { param([switch]$ListAvailable, $Name) 'stub' }
function global:Import-Module { param($Name) }
function global:Get-AzContext { [pscustomobject]@{ Account = @{ Id = 'user@contoso.com' }; Tenant = @{ Id = 'contoso' } } }
function global:Connect-AzAccount { }
function global:Get-AzSubscription { param($SubscriptionId, $WarningAction, $WarningVariable)
    [pscustomobject]@{ Id = 'sub1'; Name = 'Sub One'; State = 'Enabled' } }
function global:Start-Sleep { param($Seconds) if ($global:sim.SlowClock) { [System.Threading.Thread]::Sleep(200) } }
function global:Read-Host { param($Prompt) $global:sim.Answer }
function global:Invoke-AzRestMethod {
    param($Method, $Path)
    $s = $global:sim
    $id = '/subscriptions/sub1/resourceGroups/rg/providers/Microsoft.Fabric/capacities/'
    $body = $null
    if ($Method -eq 'POST') {
        $verb = if ($Path -match '/suspend') { 'suspend' } else { 'resume' }
        $s.Posts += $verb
        if ($s.FailPost -eq $verb) { return [pscustomobject]@{ StatusCode = 500; Content = 'server error' } }
        if (-not ($s.Stuck -eq $verb)) { $s.State = if ($verb -eq 'suspend') { 'Paused' } else { 'Active' } }
    }
    elseif ($Path -match 'providers/Microsoft\.Fabric/capacities\?') {
        $body = @{ value = @('alpha', 'mycapacity' | ForEach-Object { @{ name = $_; id = "$id$_"; sku = @{ name = 'F2' }; properties = @{ state = $s.State } } }) }
    }
    else {
        $s.Gets++
        if ($s.FailGetAt -eq $s.Gets) { throw 'network blip' }
        $body = @{ properties = @{ state = $s.State } }
    }
    [pscustomobject]@{ StatusCode = 200; Content = ($body | ConvertTo-Json -Depth 6) }
}

function Invoke-Reset {
    param([hashtable]$Sim = @{}, [hashtable]$Params = @{ CapacityName = 'mycapacity'; Confirm = $false })
    $global:sim = @{ State = 'Active'; Posts = @(); Gets = 0; Answer = ''; FailPost = ''; Stuck = ''; FailGetAt = 0; SlowClock = $false }
    foreach ($k in $Sim.Keys) { $global:sim[$k] = $Sim[$k] }
    $err = ''
    $out = try { & (Join-Path $root 'Reset-FabricCapacity.ps1') @Params *>&1 | Out-String } catch { $err = $_.Exception.Message }
    # output produced before a terminating error is lost with Out-String, so capture warnings separately
    [pscustomobject]@{ Out = [string]$out; Err = $err; Posts = $global:sim.Posts -join ','; State = $global:sim.State }
}

$r = Invoke-Reset
Assert ($r.Posts -eq 'suspend,resume' -and $r.State -eq 'Active' -and -not $r.Err) "normal reset: $($r.Posts) $($r.Err)"
$r = Invoke-Reset -Sim @{ State = 'Paused' }
Assert ($r.Posts -eq 'resume' -and $r.State -eq 'Active') 'already paused only resumes'
$r = Invoke-Reset -Sim @{ State = 'Resuming' }
Assert ($r.Posts -eq '' -and $r.Err -match 'transitional') 'transitional state refused'
$r = Invoke-Reset -Params @{ CapacityName = '2'; Confirm = $false }
Assert ($r.Out -match "Capacity 'mycapacity'") 'select by number'
$r = Invoke-Reset -Sim @{ Answer = 'alpha' } -Params @{ Confirm = $false }
Assert ($r.Out -match "Capacity 'alpha'") 'select by typed name'
$r = Invoke-Reset -Params @{ CapacityName = '9'; Confirm = $false }
Assert ($r.Err -match 'Invalid selection') 'bad number'
$r = Invoke-Reset -Params @{ CapacityName = 'nope'; Confirm = $false }
Assert ($r.Err -match 'not found') 'bad name'
$r = Invoke-Reset -Params @{ CapacityName = 'mycapacity'; WhatIf = $true }
Assert ($r.Posts -eq '' -and -not $r.Err) "WhatIf on Active sends nothing: $($r.Err)"
$r = Invoke-Reset -Sim @{ State = 'Paused' } -Params @{ CapacityName = 'mycapacity'; WhatIf = $true }
Assert ($r.Posts -eq '') 'WhatIf on Paused sends nothing'
Assert ($r.Out -match 'still PAUSED') 'WhatIf on Paused says it is still paused'
$r = Invoke-Reset -Sim @{ FailGetAt = 2 }
Assert ($r.Posts -eq 'suspend,resume' -and -not $r.Err) "one failed status read is retried: $($r.Err)"
$r = Invoke-Reset -Sim @{ FailPost = 'suspend' }
Assert ($r.Posts -eq 'suspend' -and $r.Err -match 'suspend') 'failed pause does not resume an Active capacity'
$r = Invoke-Reset -Sim @{ FailPost = 'resume' }
Assert ($r.Posts -eq 'suspend,resume,resume' -and $r.Err -match 'resume') "failed resume is retried once: $($r.Posts)"

# Failure text, read from the warning stream.
$global:sim = @{ State = 'Active'; Posts = @(); Gets = 0; Answer = ''; FailPost = 'resume'; Stuck = ''; FailGetAt = 0; SlowClock = $false }
$lines = New-Object System.Collections.Generic.List[string]
try { & (Join-Path $root 'Reset-FabricCapacity.ps1') -CapacityName mycapacity -Confirm:$false 6>&1 | ForEach-Object { $lines.Add("$_") } } catch { $null = $_ }
$w = $lines -join ' '
Assert ($w -match 'MAY BE OR BECOME PAUSED' -and $w -match 'Azure portal') 'failure prints how to resume'

# Timeout while pausing (takes about a minute: -TimeoutMinutes is at least 1).
$r = Invoke-Reset -Sim @{ Stuck = 'suspend'; SlowClock = $true } -Params @{ CapacityName = 'mycapacity'; Confirm = $false; TimeoutMinutes = 1 }
Assert ($r.Err -match 'Timed out' -and $r.Posts -eq 'suspend') "pause timeout: $($r.Err)"

# ---- health check ---------------------------------------------------------
function global:Get-AzAccessToken { param($ResourceUrl, $WarningAction)
    $t = if ($global:sim.Secure) { ConvertTo-SecureString 'tok123' -AsPlainText -Force } else { 'tok123' }
    [pscustomobject]@{ Token = $t } }
function global:Invoke-RestMethod {
    param($Method, $Uri, $Headers, $ContentType, $Body)
    $global:sim.Auth = $Headers.Authorization
    if ($Uri -match '/capacities$') { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'C1'; displayName = 'mycapacity'; sku = 'F2'; state = 'Active'; region = 'x' }) } }
    if ($Uri -match '/groups\?') { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'w1'; name = 'WS'; capacityId = 'c1' }) } }
    if ($Uri -match '/datasets$') { return [pscustomobject]@{ value = @('m1', 'm2', 'm3' | ForEach-Object { [pscustomobject]@{ id = $_; name = $_ } }) } }
    if ($Uri -match 'executeQueries') { if ($global:sim.FailQuery -and $Uri -match '/m2/') { throw 'capacity limit' }; return }
    [pscustomobject]@{ value = @() }
}
function Invoke-Health {
    param([bool]$Secure, [bool]$FailQuery = $false, [int]$Max = 25)
    $global:sim = @{ Secure = $Secure; FailQuery = $FailQuery; Auth = ''; Answer = '1' }
    & (Join-Path $root 'Test-FabricHealth.ps1') -MaxModels $Max *>&1 | Out-String
}
$o = Invoke-Health -Secure $true
Assert ($global:sim.Auth -eq 'Bearer tok123') 'SecureString token'
Assert ($o -match 'PASS: capacity Active, 3 of 3') 'pass summary'
Assert ($o -notmatch 'tok123') 'token not printed'
$o = Invoke-Health -Secure $false
Assert ($global:sim.Auth -eq 'Bearer tok123') 'plain string token'
$o = Invoke-Health -Secure $false -FailQuery $true
Assert ($o -match 'NOT HEALTHY' -and $o -match '1 of 3') 'fail summary'
$o = Invoke-Health -Secure $false -Max 1
Assert ($o -match '2 model\(s\) not tested') 'skipped models reported'

Write-Host "$($script:count - $script:fail)/$($script:count) passed"
exit [int]($script:fail -gt 0)
