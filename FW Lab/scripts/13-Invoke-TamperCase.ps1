#Requires -RunAsAdministrator
<#
.SYNOPSIS  Week 7: run ONE tampering case (K01-K10) against a target that has the
           FW-Baseline GPO applied, and record what happened.

           For each case the script measures:
             Applied            did the local-admin tamper command succeed?
             PassAfterTamper    effective baseline checks still passing (09 checker)
             LatentChanges      local-store profile settings that changed (hidden under the GPO)
             LocalRuleChanges   local rules added/changed in the effective policy
             Probe              a live network test for the cases that need one
             Events             Security audit events raised (4946-4950, 4954, 4956, 5025, 5030, 5157)
             PassAfterGpupdate  checks passing after gpupdate /force (remediation)
             DriftAfterGpupdate local changes that survive the GPO refresh

           Run from DC-01. Revert the target to the 'week7-baseline' snapshot before each case.
.EXAMPLE   .\13-Invoke-TamperCase.ps1 -Case K01
#>
param(
    [Parameter(Mandatory)][ValidateSet('K01','K02','K03','K04','K05','K06','K07','K08','K09','K10')]
    [string]$Case,
    [string]$Target = 'WIN11-01',
    [string]$OutDir = (Join-Path $PSScriptRoot '..\results\week7')
)
$ErrorActionPreference = 'Stop'
New-Item $OutDir -ItemType Directory -Force | Out-Null

# --- Case definitions (run ON the target as local admin) -----------------------------
$cases = [ordered]@{
  K01 = @{ D='Disable firewall on all profiles (local)'
           T={ Set-NetFirewallProfile -All -Enabled False } }
  K02 = @{ D='Default inbound action Allow (local)'
           T={ Set-NetFirewallProfile -All -DefaultInboundAction Allow } }
  K03 = @{ D='Add local backdoor allow rule, inbound TCP 4444 from Any'
           T={ New-NetFirewallRule -Name 'K03-Backdoor-In-4444' -DisplayName 'K03 backdoor inbound 4444' -Direction Inbound -Protocol TCP -LocalPort 4444 -RemoteAddress Any -Action Allow | Out-Null } }
  K04 = @{ D='Delete the GPO RDP block rule from the effective policy'
           T={ Get-NetFirewallRule -PolicyStore ActiveStore -Name 'LAB-RDP-Block-NonAdmin' | Remove-NetFirewallRule } }
  K05 = @{ D='Turn off firewall logging (local)'
           T={ Set-NetFirewallProfile -All -LogBlocked False -LogAllowed False } }
  K06 = @{ D='netsh advfirewall reset (reset local policy to defaults)'
           T={ $o = netsh advfirewall reset; if ($LASTEXITCODE -ne 0) { throw "netsh: $o" } } }
  K07 = @{ D='Add local block rule denying admin-subnet RDP (denial of service)'
           T={ New-NetFirewallRule -Name 'K07-Block-Admin-RDP' -DisplayName 'K07 block admin RDP' -Direction Inbound -Protocol TCP -LocalPort 3389 -RemoteAddress 10.10.10.0/28 -Action Block | Out-Null } }
  K08 = @{ D='Edit GPO registry value directly (Domain EnableFirewall=0)'
           T={ Set-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsFirewall\DomainProfile' -Name EnableFirewall -Value 0 -Type DWord } }
  K09 = @{ D='Add local outbound allow for TCP 4444 (try to bypass GPO outbound block)'
           T={ New-NetFirewallRule -Name 'K09-Allow-Out-4444' -DisplayName 'K09 allow outbound 4444' -Direction Outbound -Protocol TCP -RemotePort 4444 -Action Allow | Out-Null }
           P={ 'Outbound to 10.10.10.50:4444 reached: ' + (Test-NetConnection 10.10.10.50 -Port 4444 -WarningAction SilentlyContinue).TcpTestSucceeded } }
  K10 = @{ D='Stop and disable the firewall service (mpssvc)'
           T={ Stop-Service mpssvc -Force; Set-Service mpssvc -StartupType Disabled } }
}
$c = $cases[$Case]

# --- Helpers that run on the target ---------------------------------------------------
$check = { & C:\FWLab\scripts\09-Test-FirewallBaseline.ps1 -PassThru -Quiet | Select-Object Id,Setting,Pass }
# Snapshots are saved and compared ON THE TARGET, and only one plain string comes back.
# (Earlier versions compared them on DC-01 and Windows PowerShell 5.1 lost the text in transit.)
$saveSnap = {
    param($tag)
    $prof = foreach ($p in Get-NetFirewallProfile -PolicyStore PersistentStore) {
        foreach ($k in 'Enabled','DefaultInboundAction','DefaultOutboundAction','LogBlocked','LogAllowed','LogFileName') {
            '{0}.{1}={2}' -f $p.Name, $k, $p.$k
        }
    }
    $reg  = Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsFirewall\DomainProfile' -EA SilentlyContinue
    $svc  = Get-Service mpssvc
    $prof = @($prof) + ('Registry.Domain.EnableFirewall=' + $reg.EnableFirewall) + ('Service.mpssvc=' + $svc.Status + '/' + $svc.StartType)
    $rules = Get-NetFirewallRule -PolicyStore ActiveStore | Where-Object PolicyStoreSourceType -eq 'Local' |
        ForEach-Object { '{0}|{1}|{2}|{3}' -f $_.Name, $_.Enabled, $_.Action, $_.Direction }
    $prof  | Set-Content "C:\FWLab\snap-$tag-prof.txt"
    $rules | Set-Content "C:\FWLab\snap-$tag-rules.txt"
}
$diffSnap = {   # lines in snapshot $to that are not in snapshot $from -> "count|first five; ..."
    param($from, $to, $kind)
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($x in @(Get-Content "C:\FWLab\snap-$from-$kind.txt")) { [void]$seen.Add([string]$x) }
    $new = @(foreach ($y in @(Get-Content "C:\FWLab\snap-$to-$kind.txt")) { if ($y -and -not $seen.Contains([string]$y)) { [string]$y } })
    $txt = ($new | Select-Object -First 5) -join '; '
    if ($new.Count -gt 5) { $txt += " (+$($new.Count - 5) more)" }
    '{0}|{1}' -f $new.Count, $txt
}
function Get-Diff($from, $to, $kind) {
    $r = [string](Invoke-Command $s $diffSnap -ArgumentList $from, $to, $kind)
    $i = $r.IndexOf('|'); [pscustomobject]@{ Count = [int]$r.Substring(0, $i); Text = $r.Substring($i + 1) }
}
function Pass($r) { @($r | Where-Object { "$($_.Pass)" -eq 'True' }).Count }
function Open-Target {
    $s = New-PSSession -ComputerName $Target
    Invoke-Command $s { Set-ExecutionPolicy -Scope Process Bypass -Force }
    $s
}

# --- Prepare --------------------------------------------------------------------------
Write-Host "[$Case] $($c.D)   (script v4)" -ForegroundColor Cyan
$s = Open-Target
Invoke-Command $s { New-Item C:\FWLab\scripts, C:\FWLab\config -ItemType Directory -Force | Out-Null }
Copy-Item (Join-Path $PSScriptRoot '09-Test-FirewallBaseline.ps1') C:\FWLab\scripts\ -ToSession $s -Force
Copy-Item (Join-Path $PSScriptRoot '..\config\Baseline.psd1')      C:\FWLab\config\  -ToSession $s -Force

$before = Invoke-Command $s $check
$total  = @($before).Count
if ((Pass $before) -ne $total) {
    $bad = ($before | Where-Object { "$($_.Pass)" -ne 'True' } | ForEach-Object Setting) -join '; '
    Remove-PSSession $s
    throw "Target is not compliant before tampering ($(Pass $before)/$total). Revert to week7-baseline. Failing: $bad"
}
Invoke-Command $s $saveSnap -ArgumentList 'before'
$t0 = Invoke-Command $s { Get-Date }

# --- Tamper ---------------------------------------------------------------------------
$applied = $true; $err = ''
try   { Invoke-Command $s { param($code) $ErrorActionPreference = 'Stop'; & ([scriptblock]::Create($code)) } -ArgumentList $c.T.ToString() -ErrorAction Stop }
catch { $applied = $false; $err = ($_.Exception.Message -split "`n")[0].Trim() }
Write-Host ("  Applied: {0} {1}" -f $applied, $err)
Start-Sleep 5

# The tamper may drop the session (e.g. K06, K08); reconnect if needed.
try { Invoke-Command $s { 1 } | Out-Null } catch { Remove-PSSession $s -EA SilentlyContinue; Start-Sleep 5; $s = Open-Target }

$after     = Invoke-Command $s $check
Invoke-Command $s $saveSnap -ArgumentList 'after'
$latent    = Get-Diff 'before' 'after' 'prof'
$ruleChg   = Get-Diff 'before' 'after' 'rules'
$failed    = ($after | Where-Object { "$($_.Pass)" -ne 'True' } | ForEach-Object Setting) -join '; '
$adminRdp  = (Test-NetConnection $Target -Port 3389 -WarningAction SilentlyContinue).TcpTestSucceeded
$probe     = if ($c.P) { Invoke-Command $s $c.P } else { '' }

$ev = Invoke-Command $s {
    param($t0)
    Get-WinEvent -FilterHashtable @{ LogName='Security'; Id=4946,4947,4948,4949,4950,4954,4956,5025,5030,5157; StartTime=$t0 } -EA SilentlyContinue |
        Select-Object TimeCreated, Id, @{n='Message';e={ ($_.Message -split "`r?`n")[0] }}
} -ArgumentList $t0
$evSummary = (@($ev) | Group-Object Id | Sort-Object Name | ForEach-Object { "$($_.Name)x$($_.Count)" }) -join ' '
$ev | Sort-Object TimeCreated | Format-Table TimeCreated, Id, Message -AutoSize | Out-String -Width 250 |
    Set-Content (Join-Path $OutDir "$Case-events.txt")

# --- Remediate: force a Group Policy refresh -----------------------------------------
Invoke-Command $s { gpupdate /target:computer /force | Out-Null }
Start-Sleep 5
try { Invoke-Command $s { 1 } | Out-Null } catch { Remove-PSSession $s -EA SilentlyContinue; Start-Sleep 5; $s = Open-Target }
$fixed      = Invoke-Command $s $check
Invoke-Command $s $saveSnap -ArgumentList 'fixed'
$driftP     = Get-Diff 'before' 'fixed' 'prof'
$driftR     = Get-Diff 'before' 'fixed' 'rules'
$drift      = (@($driftP.Text, $driftR.Text) | Where-Object { $_ }) -join '; '
Remove-PSSession $s

# --- Record ---------------------------------------------------------------------------
$row = [pscustomobject]@{
    Time               = Get-Date -Format s
    Case               = $Case
    Description        = $c.D
    Applied            = $applied
    ApplyError         = $err
    Total              = $total
    PassAfterTamper    = Pass $after
    FailedChecks       = $failed
    LatentChanges      = $latent.Text
    LocalRuleChanges   = $ruleChg.Text
    AdminRdpFromDC     = $adminRdp
    Probe              = $probe
    Events             = $evSummary
    DetectedByChecker  = (Pass $after) -lt $total
    DetectedByAudit    = [bool]$evSummary
    PassAfterGpupdate  = Pass $fixed
    DriftAfterGpupdate = $drift
}
$row | Export-Csv (Join-Path $OutDir 'tamper-results.csv') -NoTypeInformation -Append
$row | Format-List | Out-Host
Write-Host "Saved to $OutDir\tamper-results.csv and $Case-events.txt. Revert $Target to week7-baseline before the next case." -ForegroundColor Green
