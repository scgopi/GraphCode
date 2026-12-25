param([Parameter(Mandatory)] [string] $RepositoryRoot,
  [Parameter(Mandatory)] [string] $ArtifactRoot, [string] $AssemblyPath)
. (Join-Path $PSScriptRoot 'AdapterSupport.ps1')
$gate = Join-Path $RepositoryRoot 'Tools\windows\Assert-CiPartResults.ps1'
$cases = @(
  @{ Id = 'required.success'; Required = 'true'; Changes = 'success'; A = 'success'; B = 'success'; Pass = $true }
  @{ Id = 'required.skipped'; Required = 'true'; Changes = 'success'; A = 'success'; B = 'skipped'; Pass = $false }
  @{ Id = 'required.failure'; Required = 'true'; Changes = 'failure'; A = 'success'; B = 'failure'; Pass = $false }
  @{ Id = 'required.cancelled'; Required = 'true'; Changes = 'success'; A = 'cancelled'; B = 'success'; Pass = $false }
  @{ Id = 'not-required.skipped'; Required = 'false'; Changes = 'success'; A = 'skipped'; B = 'skipped'; Pass = $true }
  @{ Id = 'not-required.failure'; Required = 'false'; Changes = 'success'; A = 'failure'; B = 'skipped'; Pass = $false }
  @{ Id = 'not-required.classifier-failure'; Required = 'false'; Changes = 'failure'; A = 'skipped'; B = 'skipped'; Pass = $false }
  @{ Id = 'invalid-requirement'; Required = 'unknown'; Changes = 'success'; A = 'success'; B = 'success'; Pass = $false }
)
foreach ($case in $cases) {
  Test-RootCase $case.Id {
    $needs = [ordered]@{
      changes = @{ result = $case.Changes; outputs = @{} }
      a = @{ result = $case.A; outputs = @{} }
      b = @{ result = $case.B; outputs = @{} }
    } | ConvertTo-Json -Depth 4 -Compress
    $accepted = $true
    try { & $gate -NeedsJson $needs -Required $case.Required | Out-Null } catch { $accepted = $false }
    Assert-Root ($accepted -eq $case.Pass) "Aggregate decision changed for $($case.Id)"
  }
}
foreach ($case in @(
    @{ Id = 'skipped'; LeftOut = 'b'; A = 'success'; B = 'skipped'; Pass = $true }
    @{ Id = 'ran'; LeftOut = 'b'; A = 'success'; B = 'failure'; Pass = $false }
    @{ Id = 'other-part-skipped'; LeftOut = 'b'; A = 'skipped'; B = 'skipped'; Pass = $false }
    @{ Id = 'unknown-part'; LeftOut = 'c'; A = 'success'; B = 'success'; Pass = $false }
    @{ Id = 'everything'; LeftOut = 'a,b'; A = 'skipped'; B = 'skipped'; Pass = $false }
  )) {
  Test-RootCase "left-out.$($case.Id)" {
    $needs = @{ changes = @{ result = 'success' }; a = @{ result = $case.A }; b = @{ result = $case.B } } |
      ConvertTo-Json -Depth 4 -Compress
    $accepted = $true
    try { & $gate -NeedsJson $needs -Required true -LeftOut $case.LeftOut | Out-Null } catch { $accepted = $false }
    Assert-Root ($accepted -eq $case.Pass) "Aggregate decision changed for left-out part: $($case.Id)"
  }
}
Test-RootCase 'empty-parts' {
  $accepted = $true
  try { & $gate -NeedsJson '{"changes":{"result":"success"}}' -Required true | Out-Null } catch { $accepted = $false }
  Assert-Root (-not $accepted) 'Empty aggregate passed'
}
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('root-runner-parts-' + [guid]::NewGuid().ToString('N'))
$verifier = Join-Path $RepositoryRoot 'Tools\windows\Test-ValidationRunnerParts.ps1'
$manifests = Join-Path $scratch 'manifests'
$null = New-Item -ItemType Directory -Path $manifests -Force
@{ units = @(@{ id = 'a' }, @{ id = 'b' }, @{ id = 'e' }) } | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $manifests 'host.json')
@{ units = @(@{ id = 'c' }) } | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $manifests 'ui.json')
@{ units = @(@{ id = 'd' }) } | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $manifests 'ownership.json')
foreach ($kind in @('complete', 'missing-part', 'missing-unit', 'repeated-unit', 'failed-unit', 'incomplete-report')) {
  Test-RootCase "runner-parts.$kind" {
    $units = @{ capture = @('a'); 'capture-scenes' = @('b'); 'capture-quick-chat' = @('e'); scenarios = @('c'); contracts = @('d') }
    if ($kind -eq 'missing-unit') { $units.scenarios = @() }
    if ($kind -eq 'repeated-unit') { $units.contracts = @('a', 'd') }
    foreach ($part in @('capture', 'capture-scenes', 'capture-quick-chat', 'scenarios', 'contracts')) {
      if ($kind -eq 'missing-part' -and $part -eq 'capture') { continue }
      $directory = Join-Path $scratch "$kind\$part"
      $null = New-Item -ItemType Directory -Path $directory -Force
      @{
        runner = 'CompiledValidationRunner'; part = $part; errors = @(); selectedSuites = @()
        complete = -not ($kind -eq 'incomplete-report' -and $part -eq 'capture')
        units = @($units[$part] | ForEach-Object {
          @{ id = $_; executedCount = 1; status = $(if ($kind -eq 'failed-unit' -and $_ -eq 'd') { 'Failed' } else { 'Passed' }) }
        })
      } | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $directory 'coverage.json')
    }
    $accepted = $true
    try { & $verifier -Directory (Join-Path $scratch $kind) -ManifestDirectory $manifests | Out-Null } catch { $accepted = $false }
    Assert-Root ($accepted -eq ($kind -eq 'complete')) "Runner part verifier changed its decision for $kind"
  }
}
Remove-Item -LiteralPath $scratch -Recurse -Force
Write-RootSummary 'host.ci-aggregate'
