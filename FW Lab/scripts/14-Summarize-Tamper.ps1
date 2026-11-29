<#
.SYNOPSIS  Week 7: summarise tamper-results.csv - detection rates and compliance.
           Compliance = effective baseline checks passing / total checks.
           Target from the proposal: >= 95% compliance after remediation.
.EXAMPLE   .\14-Summarize-Tamper.ps1
#>
param([string]$Csv = (Join-Path $PSScriptRoot '..\results\week7\tamper-results.csv'))
$r = Import-Csv $Csv | Group-Object Case | ForEach-Object { $_.Group[-1] }   # latest run of each case
# Audit detection counts only firewall-POLICY events (4946-4950, 4954, 4956, 5025, 5030).
# 5157 (WFP blocked a connection) is background traffic and is not evidence of tampering.
foreach ($x in $r) {
    $policy = @(($x.Events -split ' ') | Where-Object { $_ -and $_ -notlike '5157x*' })
    $x | Add-Member NoteProperty PolicyEvents ($policy -join ' ') -Force
    $x.DetectedByAudit = [string][bool]$policy.Count
}

$r | Select-Object Case, Applied,
    @{n='AfterTamper';e={ '{0}/{1}' -f $_.PassAfterTamper, $_.Total }},
    @{n='Latent';e={ [bool]$_.LatentChanges }},
    @{n='NewRules';e={ [bool]$_.LocalRuleChanges }},
    AdminRdpFromDC, PolicyEvents, DetectedByChecker, DetectedByAudit,
    @{n='AfterGpupdate';e={ '{0}/{1}' -f $_.PassAfterGpupdate, $_.Total }},
    @{n='Drift';e={ [bool]$_.DriftAfterGpupdate }} |
    Format-Table -AutoSize | Out-Host

$n      = $r.Count
$tot    = ($r | Measure-Object Total -Sum).Sum
$tamper = ($r | Measure-Object PassAfterTamper -Sum).Sum
$fixed  = ($r | Measure-Object PassAfterGpupdate -Sum).Sum
$clean  = @($r | Where-Object { [int]$_.PassAfterGpupdate -eq [int]$_.Total -and -not $_.DriftAfterGpupdate }).Count
Write-Host ("Cases run:                          {0}" -f $n)
Write-Host ("Tamper commands that succeeded:     {0}/{1}" -f @($r | Where-Object Applied -eq 'True').Count, $n)
Write-Host ("Detected by checker (09):           {0}/{1}" -f @($r | Where-Object DetectedByChecker -eq 'True').Count, $n)
Write-Host ("Detected by audit (policy events):  {0}/{1}" -f @($r | Where-Object DetectedByAudit -eq 'True').Count, $n)
Write-Host ("Compliance during tampering:        {0:P1}" -f ($tamper / $tot))
Write-Host ("Compliance after gpupdate:          {0:P1}  (target >= 95%)" -f ($fixed / $tot))
Write-Host ("Fully restored (no drift left):     {0}/{1}" -f $clean, $n)
