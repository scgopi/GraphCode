[CmdletBinding()]
param([switch] $RetentionPropagationOnly)

$ErrorActionPreference = "Stop"
$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..\..\..")
$portWorkflow = Get-Content `
  (Join-Path $repoRoot ".github\workflows\windows-port-validation.yml") -Raw
$hardeningWorkflow = Get-Content `
  (Join-Path $repoRoot ".github\workflows\windows-hardening.yml") -Raw
$portWorkflow = $portWorkflow.Replace("`r`n", "`n")
$hardeningWorkflow = $hardeningWorkflow.Replace("`r`n", "`n")
$checks = 0

function Assert-Contract([object] $Condition, [string] $Message) {
  $values = @($Condition)
  if ($values.Count -ne 1 -or -not [bool] $values[0]) {
    throw "RED: $Message"
  }
  $script:checks++
}

function Get-WorkflowJobs([string] $Workflow) {
  $body = $Workflow.Replace("`r`n", "`n")
  $jobsStart = [regex]::Match($body, '(?m)^jobs:\s*$')
  if (-not $jobsStart.Success) { throw "Workflow has no jobs mapping" }
  $body = $body.Substring($jobsStart.Index + $jobsStart.Length)
  $heads = @([regex]::Matches($body, '(?m)^  ([A-Za-z0-9_-]+):\s*$'))
  $jobs = [ordered]@{}
  for ($index = 0; $index -lt $heads.Count; $index++) {
    $end = if ($index + 1 -lt $heads.Count) { $heads[$index + 1].Index } else { $body.Length }
    $jobs[$heads[$index].Groups[1].Value] =
      $body.Substring($heads[$index].Index, $end - $heads[$index].Index)
  }
  $jobs
}

function Get-CompiledInvocationCount([string] $Text) {
  [regex]::Matches($Text,
    '(?m)^\s*\.\\Tools\\windows\\ValidationRunner\\bin\\Release\\net10\.0-windows\\ValidationRunner\.exe --repository-root \$PWD --artifact-root \.ci-validation-runner[ \t]*$').Count
}

# The pull request job runs the host as five parts. Requires the part at each place
# it matters, then returns the equivalent full run for the assertions below.
function ConvertTo-FullRunner([string] $Text) {
  Assert-Contract ($Text -match '(?m)^        part: \[capture, capture-scenes, capture-quick-chat, scenarios, contracts\][ \t]*$' -and
    $Text -match '(?m)^      VALIDATION_PART: \$\{\{ matrix\.part \}\}[ \t]*$') `
    "the runner matrix must be exactly the five invocation parts"
  foreach ($pair in @(
      @('--artifact-root .ci-validation-runner --part $env:VALIDATION_PART', '--artifact-root .ci-validation-runner'),
      @('$report.part -cne $env:VALIDATION_PART', '$false'),
      @('"CompiledValidationRunner: PART PASS part=$env:VALIDATION_PART"', "'CompiledValidationRunner: PASS'"),
      @("'VALIDATION_RUNNER_PART_EXECUTED=1'", "'VALIDATION_RUNNER_EXECUTED=1'")
    )) {
    Assert-Contract ([regex]::Matches($Text, [regex]::Escape($pair[0])).Count -eq 1) `
      "the runner job must pass and prove its own part exactly once"
    $Text = $Text.Replace($pair[0], $pair[1])
  }
  return $Text
}

function Assert-CompiledBuild([string] $Job) {
  Assert-Contract ($Job -match 'actions/setup-dotnet@[0-9a-f]{40}' -and
    $Job -match '(?m)^\s+dotnet-version: 10\.0\.403[ \t]*$') `
    "the compiled runner must install the exact pinned SDK"
  $steps = @([regex]::Matches($Job, '(?ms)^      - .*?(?=^      - |\z)') |
    ForEach-Object Value | Where-Object { $_ -match '(?m)^\s+dotnet build -c Release[ \t]*$' })
  Assert-Contract ($steps.Count -eq 1 -and
    $steps[0] -match '(?m)^        working-directory: Tools/windows/ValidationRunner[ \t]*$' -and
    $steps[0] -match 'dotnet --version' -and
    $steps[0] -match "\`$version -cne '10\.0\.403'" -and
    $steps[0] -match '\$LASTEXITCODE -ne 0') `
    "the host build must select global.json from its nested directory and fail on an SDK/build error"
}

function Assert-CompleteProof([string] $Text) {
  Assert-Contract ($Text -match '\$exitCode -ne 0' -and
    $Text.Contains('coverage.json') -and
    $Text -match '-not \$report\.complete' -and
    $Text -match '\$report\.requiredCount -le 0' -and
    $Text -match '\$report\.passedCount -ne \$report\.requiredCount' -and
    $Text -match '@\(\$report\.units\)\.Count -ne \$report\.requiredCount' -and
    $Text -match '@\(\$report\.errors\)\.Count -ne 0') `
    "normal execution must require exit zero and complete positive full coverage, not an empty or filtered report"
  Assert-Contract ($Text.Contains('CompiledValidationRunner: PASS') -and
    $Text.Contains('VALIDATION_RUNNER_EXECUTED=1') -and
    $Text -match '\$passMarkers -ne 1' -and
    $Text -match '\$executedMarkers -ne 1') `
    "normal execution must require exactly one full PASS marker and one positive execution marker"
}

function Test-CompiledCompatibilityWrapper([string] $Text) {
  $withoutCompilerFlags = $Text.Replace('"--fixture-compiler-input"', '""').
    Replace('"--fixture-compiler-input-sha256"', '""')
  return $Text.Contains('Build-CompiledValidationRunner.ps1') -and
    $Text.Contains('ValidationRunner.exe') -and
    $Text -match '(?m)^\s*& \$runner --repository-root \$repoRoot --artifact-root \$artifactRoot @compilerArguments 2>&1 \| ForEach-Object \{' -and
    $Text -match '(?m)^\$compilerArguments = @\(\)\s*$' -and
    $Text.Contains('if ($FixtureCompilerInput -or $FixtureCompilerInputSha256)') -and
    $Text -match '\$compilerArguments = @\("--fixture-compiler-input", \$FixtureCompilerInput,\s*"--fixture-compiler-input-sha256", \$FixtureCompilerInputSha256\)' -and
    $withoutCompilerFlags -notmatch 'ValidationRunner\.Tests\.ps1|--suite\b|--self-test\b|--fixture\b'
}

function Test-GobjectSwiftRoute([string] $Job) {
  $steps = @([regex]::Matches($Job, '(?ms)^      - .*?(?=^      - |\z)') |
    ForEach-Object Value | Where-Object { $_ -match 'name: Prefetch verified official gobject package' })
  return $steps.Count -eq 1 -and
    $steps[0] -match '(?m)^        timeout-minutes: 5[ \t]*$' -and
    $steps[0].Contains('. .\.ci-tools\environment.ps1') -and
    $steps[0].Contains('$env:GRAPHCODE_VALIDATION_ASSEMBLY = & .\Tools\windows\Build-CompiledValidationRunner.ps1') -and
    $steps[0].Contains('./Tools/windows/Initialize-GobjectPackageCache.ps1 -PublishJobEnvironment') -and
    $steps[0].Contains('GH_TOKEN: ${{ github.token }}') -and
    $Job -notmatch 'ValidationRunner\.exe|ValidationRunner\.Tests\.ps1|Invoke-ValidationRunnerContract\.ps1|--suite\b|--self-test\b|--fixture\b' -and
    $Job.IndexOf('name: Prefetch verified official gobject package') -lt
      $Job.IndexOf('name: Run real zmx empty-list test') -and
    $Job.Contains('./Tools/windows/Test-RealZmxEmptyList.ps1')
}

function Get-GobjectRetentionBody([string] $Text) {
  $parseErrors = $null
  $ast = [Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$parseErrors)
  if ($parseErrors.Count -gt 0) { throw "Invalid prefetch helper syntax" }
  $guards = @($ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.IfStatementAst] -and
      $node.Clauses[0].Item1.Extent.Text.Contains('OwnedChildSupervisor]::RequiresLifetimeHold')
  }, $true))
  if ($guards.Count -ne 1) { throw "Expected one production retention guard" }
  $body = $guards[0].Clauses[0].Item2
  if ($body.Statements.Count -ne 3 -or
      $body.Statements[0].Extent.Text -cne '[Console]::Out.WriteLine("GRAPHCODE_VALIDATION_ROOT_RETENTION_REQUIRED=ownership_unproven")' -or
      $body.Statements[1].Extent.Text -cne '[Console]::Out.Flush()' -or
      -not $body.Statements[2].Extent.Text.Contains('HoldRetainedResourcesAsync().GetAwaiter().GetResult()')) {
    throw "Retention sentinel and flush must precede the original lifetime hold"
  }
  return $body
}

$portJobs = Get-WorkflowJobs $portWorkflow
$hardeningJobs = Get-WorkflowJobs $hardeningWorkflow

$prefetchHelper = Join-Path $repoRoot "Tools\windows\Initialize-GobjectPackageCache.ps1"
Assert-Contract (Test-Path -LiteralPath $prefetchHelper -PathType Leaf) `
  "the Swift provider build needs a bounded official gobject package prefetch helper"
. $prefetchHelper
$retentionSource = (Get-Content -LiteralPath $prefetchHelper -Raw).Replace("`r`n", "`n")
$retentionBody = Get-GobjectRetentionBody $retentionSource
Assert-Contract ($retentionBody.Statements.Count -eq 3) `
  "unknown helper lifetime must announce and flush retention before holding"
if ($RetentionPropagationOnly) {
  & (Join-Path $repoRoot "Tools\windows\Import-CompiledValidationAssembly.ps1") `
    -AssemblyPath $env:GRAPHCODE_VALIDATION_ASSEMBLY `
    -RequiredType "GraphCode.Validation.Ownership.RetentionSignalObserver" | Out-Null
  $script:retentionSignals = 0
  $observer = [GraphCode.Validation.Ownership.RetentionSignalObserver]::new(
    [Action]{ $script:retentionSignals++ })
  $writer = [IO.StringWriter]::new()
  $priorWriter = [Console]::Out
  try {
    [Console]::SetOut($writer)
    $announcer = [scriptblock]::Create(($retentionBody.Statements[0..1] |
      ForEach-Object { $_.Extent.Text }) -join "`n")
    & $announcer
    $text = $writer.ToString()
    $observer.OnText($text.Substring(0, 20))
    Assert-Contract ($script:retentionSignals -eq 0) "partial stdout cannot imply a completed retention signal"
    $observer.OnText($text.Substring(20))
    Assert-Contract ($script:retentionSignals -eq 1) "the flushed helper marker must propagate through the actual outer observer"
    $observer.OnText($text)
    Assert-Contract ($script:retentionSignals -eq 1) "the actual observer must signal retention once"
  } finally {
    [Console]::SetOut($priorWriter)
    $writer.Dispose()
  }
  Write-Host "Gobject retention propagation: 1 managed case, $checks checks, 0 failures; no native lifetime hold"
  exit 0
}
foreach ($mutation in @(
    $retentionSource.Replace('GRAPHCODE_VALIDATION_ROOT_RETENTION_REQUIRED=ownership_unproven', 'wrong-retention-marker'),
    $retentionSource.Replace('[Console]::Out.Flush()', ''),
    $retentionSource.Replace('[Console]::Out.Flush()', '[Console]::Out.WriteLine("not-a-flush")')
  )) {
  $refused = $false
  try { $null = Get-GobjectRetentionBody $mutation } catch { $refused = $true }
  Assert-Contract ($mutation -cne $retentionSource -and $refused) `
    "retention source must reject missing or foreign markers and missing flush before hold"
}
Assert-GobjectArchiveProof 1867503 "D572886E8672A46AC6C740E3FE3A1F1C9D9A1A9F09D59FD62328A41FCDB70196"
Assert-Contract $true "the exact official archive byte proof must pass"
foreach ($proof in @(
    @(1867502, "D572886E8672A46AC6C740E3FE3A1F1C9D9A1A9F09D59FD62328A41FCDB70196"),
    @(1867503, "D572886E8672A46AC6C740E3FE3A1F1C9D9A1A9F09D59FD62328A41FCDB70195")
  )) {
  $refused = $false
  try { Assert-GobjectArchiveProof $proof[0] $proof[1] } catch { $refused = $true }
  Assert-Contract $refused "wrong archive size or digest must stop before fetch"
}
$expectedGobjectHash = "gobject-0.3.2-Skun7F6HogCMynX2JqeSHS7xr-8pK4ob-qRFIcEasVi3"
$fetchResult = [pscustomobject]@{
  ExitCode = 0; StandardOutput = "$expectedGobjectHash`n"; StandardError = ""
  Cleanup = [pscustomobject]@{ CanRelease = $true; ResourcesClosed = $true }
}
Assert-GobjectFetchProof $fetchResult
Assert-Contract $true "one exact pinned package hash and complete owned cleanup must pass"
foreach ($mutation in @("exit", "empty", "foreign", "duplicate", "blank", "stderr", "cleanup", "resources")) {
  $candidate = [pscustomobject]@{
    ExitCode = 0; StandardOutput = "$expectedGobjectHash`n"; StandardError = ""
    Cleanup = [pscustomobject]@{ CanRelease = $true; ResourcesClosed = $true }
  }
  switch ($mutation) {
    "exit" { $candidate.ExitCode = 1 }
    "empty" { $candidate.StandardOutput = "" }
    "foreign" { $candidate.StandardOutput = "wrong-package`n" }
    "duplicate" { $candidate.StandardOutput += "$expectedGobjectHash`n" }
    "blank" { $candidate.StandardOutput += "`n" }
    "stderr" { $candidate.StandardError = "fetch error" }
    "cleanup" { $candidate.Cleanup.CanRelease = $false }
    "resources" { $candidate.Cleanup.ResourcesClosed = $false }
  }
  $refused = $false
  try { Assert-GobjectFetchProof $candidate } catch { $refused = $true }
  Assert-Contract $refused "fetch must reject $mutation rather than treating exit zero as equivalence"
}

$fetchStart = New-GobjectFetchStart "D:\owned\zig.exe" "D:\owned\project" `
  "D:\owned\global" "D:\owned\official.tar.gz" "D:\owned\temp"
Assert-Contract ($fetchStart.WorkingDirectory -ceq "D:\owned\project" -and
  $fetchStart.ArgumentList.Count -eq 4 -and $fetchStart.Arguments -ceq "" -and
  $fetchStart.ArgumentList[0] -ceq "fetch" -and
  $fetchStart.ArgumentList[1] -ceq "--global-cache-dir" -and
  $fetchStart.ArgumentList[2] -ceq "D:\owned\global" -and
  $fetchStart.ArgumentList[3] -ceq "D:\owned\official.tar.gz" -and
  $fetchStart.Environment["ZIG_GLOBAL_CACHE_DIR"] -ceq "D:\owned\global" -and
  $fetchStart.Environment["TEMP"] -ceq "D:\owned\temp" -and
  -not $fetchStart.Environment.ContainsKey("GH_TOKEN") -and
  -not $fetchStart.Environment.ContainsKey("GITHUB_TOKEN") -and
  -not $fetchStart.Environment.ContainsKey("ZIG_LOCAL_CACHE_DIR")) `
  "local fetch must preserve actual argument transport, private paths and token exclusion"
foreach ($token in @("", "controlled token")) {
  $refused = $false
  try { Save-OfficialGobjectArchive "D:\not-created.tar.gz" $token } catch { $refused = $true }
  Assert-Contract $refused "missing or malformed job tokens must refuse before any transport"
}
$prefetchSource = $retentionSource
Assert-Contract ($prefetchSource.Contains('releases/assets/493157198') -and
  $prefetchSource.Contains('"application/octet-stream"') -and
  $prefetchSource.Contains('[TimeSpan]::FromSeconds(60)') -and
  $prefetchSource.Contains('[TimeSpan]::FromSeconds(120)') -and
  $prefetchSource.Contains('$output.Write($buffer, 0, $read)') -and
  $prefetchSource.Contains('CreateOwnedByCurrentUser') -and
  $prefetchSource.Contains('[IO.FileMode]::CreateNew') -and
  $prefetchSource.Contains('OwnedChildSupervisor]::RunAsync') -and
  $prefetchSource.Contains('HoldRetainedResourcesAsync') -and
  $prefetchSource.IndexOf('Assert-GobjectArchiveProof $archiveInfo') -lt
    $prefetchSource.IndexOf('Assert-GobjectFetchProof $result') -and
  $prefetchSource.IndexOf('Assert-GobjectFetchProof $result') -lt
    $prefetchSource.IndexOf('[IO.File]::AppendAllText($env:GITHUB_ENV') -and
  $prefetchSource -notmatch '--save|--insecure|releases/download|Set-Acl|icacls|Copy-Item|Start-Sleep') `
  "official transport must be bounded and binary, exclusive, source-owned and publish only after both proofs"

Assert-Contract $portJobs.Contains("validation-runner") `
  "Windows port CI needs a dedicated validation-runner job"
$runnerJob = $portJobs["validation-runner"]
Assert-Contract ($runnerJob -match '(?m)^    needs: changes\s*$' -and
  $runnerJob -match "needs\.changes\.outputs\.windows == 'true'" -and
  $runnerJob -match "needs\.changes\.result != 'success'") `
  "the validation-runner job must use the fail-closed Windows path gate"
Assert-Contract ($runnerJob -match '(?m)^    runs-on: windows-2022\s*$' -and
  [regex]::Matches($runnerJob, '(?m)^\s+(strategy|matrix):').Count -eq 2) `
  "the validation-runner job must execute each part once on Windows 2022"
$fullRunnerJob = ConvertTo-FullRunner $runnerJob
Assert-Contract ($runnerJob -match
  'compnerd/gha-setup-swift@397094e75494a93fa8d81db0268dbc8f5d6cf7c6' -and
  $runnerJob -match 'swift-version: swift-6\.3\.3-release' -and
  $runnerJob -match 'swift-build: 6\.3\.3-RELEASE') `
  "the validation-runner job must install the pinned Swift formatter"
Assert-CompiledBuild $runnerJob
Assert-Contract ((Get-CompiledInvocationCount $fullRunnerJob) -eq 1 -and
  $runnerJob -notmatch '--suite\b|--self-test\b|--fixture\b|ValidationRunner\.Tests\.ps1|Invoke-ValidationRunnerContract\.ps1') `
  "the dedicated job must run the normal full compiled host exactly once, never a filtered, fixture, or legacy entry"
Assert-CompleteProof $fullRunnerJob
Assert-Contract ($runnerJob -notmatch 'bootstrap\.ps1|\.ci-providers|validate\.ps1|continue-on-error') `
  "the source-only validation runner job must not bootstrap providers or hide failures"

$spikesZmx = $portJobs["spikes-zmx"]
Assert-Contract (Test-GobjectSwiftRoute $spikesZmx) `
  "the real zmx job must compile existing bindings only and prefetch before its unchanged required real-empty test"
Assert-Contract ($spikesZmx -match "(?m)^        id: built-zmx\r?\n        if: github\.event_name == 'pull_request'`$" -and
  [regex]::Matches($spikesZmx, "(?m)^          key: windows-zmx-exe-v1-\`$\{\{ hashFiles\('graphcode-windows/provider-pins\.json', 'Tools/windows/bootstrap\.ps1'\) \}\}`$").Count -eq 2 -and
  $spikesZmx.IndexOf('name: Run real zmx empty-list test') -lt $spikesZmx.IndexOf('name: Save built pinned zmx')) `
  "only pull requests may reuse a built zmx, keyed by its pins and saved after its test passed"
foreach ($suffix in @(
    "`n          ValidationRunner.exe",
    "`n          ValidationRunner.Tests.ps1",
    "`n          Invoke-ValidationRunnerContract.ps1",
    "`n          command --suite owned",
    "`n          command --fixture owned",
    "`n          command --self-test"
  )) {
  Assert-Contract (-not (Test-GobjectSwiftRoute ($spikesZmx + $suffix))) `
    "build-only preparation must not admit duplicate runner, test, contract, suite or fixture execution"
}
Assert-Contract ($spikesZmx.Contains('if: always()') -and
  $spikesZmx.Contains('${{ runner.temp }}\gobject-prefetch-*\**') -and
  $spikesZmx.Contains('include-hidden-files: true') -and
  $spikesZmx -notmatch 'continue-on-error|permissions:') `
  "prefetch failure evidence must be retained without waiving failure or adding permissions"
$spikesSwift = $portJobs["spikes-swift"]
Assert-Contract ($spikesSwift -notmatch
  'ValidationRunner\.Tests\.ps1|Invoke-ValidationRunnerContract\.ps1|ValidationRunner\.exe') `
  "the sequential Swift job must not repeat the validation runner contract"
Assert-Contract ([regex]::Matches(
    $spikesSwift,
    '(?m)^\s+run: \./Tools/windows/Tests/WindowsCiTopology\.Tests\.ps1\s*$'
  ).Count -eq 1) `
  "the Swift job must verify runner scheduling before expensive setup"
Assert-Contract ((Get-CompiledInvocationCount $portWorkflow) -eq 0 -and
  (Get-CompiledInvocationCount (ConvertTo-FullRunner $portWorkflow)) -eq 1 -and
  $portWorkflow -notmatch '(?m)^\s+run:.*(?:ValidationRunner\.Tests\.ps1|Invoke-ValidationRunnerContract\.ps1)') `
  "Windows port CI must declare exactly one direct compiled validation run and no legacy invocation"

$aggregate = $portJobs["windows-spikes"]
Assert-Contract ($aggregate -match
  '(?m)^    needs: \[changes, validation-runner, spikes-swift, spikes-swift-contracts, spikes-swift-production, spikes-swift-release, spikes-zmx, spikes-other\]\s*$' -and
  $aggregate.Contains('run: ./Tools/windows/Test-ValidationRunnerParts.ps1 -Directory .ci-runner-parts') -and
  $aggregate -match
  'Assert-CiPartResults\.ps1 -NeedsJson \$env:NEEDS_JSON -Required \$env:WINDOWS_REQUIRED') `
  "the required windows-spikes aggregate must fail closed over the dedicated runner job"

# windows-shell has no part left when the classifier leaves out both the self-tests and
# the release checks. Its own requirement expression is evaluated here and handed to the
# real gate, so the two cannot disagree about such a run.
$shellWorkflow = (Get-Content (Join-Path $repoRoot ".github\workflows\windows-shell.yml") -Raw).Replace("`r`n", "`n")
$shellAggregate = (Get-WorkflowJobs $shellWorkflow)["windows-shell"]
$requirement = [regex]::Match($shellAggregate, '(?m)^      WINDOWS_REQUIRED: \$\{\{ (.+) \}\}[ \t]*$')
Assert-Contract $requirement.Success "windows-shell must state when it is required"
$gateScript = Join-Path $repoRoot "Tools/windows/Assert-CiPartResults.ps1"
$selfTestParts = @("shell-unit", "packaging-contracts", "packaging-harness")
$releaseParts = @("shell-integration", "packaging-real")
foreach ($case in @(
    @{ Name = "everything left out"; Event = "pull_request"; Changes = "success"; Windows = "true"; Self = "false"; Release = "false"; Pass = $true },
    @{ Name = "everything left out, but one part failed"; Event = "pull_request"; Changes = "success"; Windows = "true"; Self = "false"; Release = "false"; Odd = "failure"; Pass = $false },
    @{ Name = "everything left out, but one part ran"; Event = "pull_request"; Changes = "success"; Windows = "true"; Self = "false"; Release = "false"; Odd = "success"; Pass = $false },
    @{ Name = "self-tests required"; Event = "pull_request"; Changes = "success"; Windows = "true"; Self = "true"; Release = "false"; Pass = $true },
    @{ Name = "a required self-test was skipped"; Event = "pull_request"; Changes = "success"; Windows = "true"; Self = "true"; Release = "false"; Odd = "skipped"; Pass = $false },
    @{ Name = "a required self-test was cancelled"; Event = "pull_request"; Changes = "success"; Windows = "true"; Self = "true"; Release = "false"; Odd = "cancelled"; Pass = $false },
    @{ Name = "only the release checks required"; Event = "pull_request"; Changes = "success"; Windows = "true"; Self = "false"; Release = "true"; Pass = $true },
    @{ Name = "no Windows path changed"; Event = "pull_request"; Changes = "success"; Windows = "false"; Self = "false"; Release = "false"; Pass = $true },
    @{ Name = "the classifier failed and a part was skipped"; Event = "pull_request"; Changes = "failure"; Windows = ""; Self = ""; Release = ""; Odd = "skipped"; Pass = $false },
    @{ Name = "a part was skipped on main"; Event = "push"; Changes = "success"; Windows = "true"; Self = "true"; Release = "true"; Odd = "skipped"; Pass = $false })) {
  $expression = $requirement.Groups[1].Value
  foreach ($pair in @(
      @("github.event_name", $case.Event), @("needs.changes.result", $case.Changes),
      @("needs.changes.outputs.windows_selftests", $case.Self),
      @("needs.changes.outputs.windows_release", $case.Release),
      @("needs.changes.outputs.windows", $case.Windows))) {
    $expression = $expression.Replace($pair[0], "'$($pair[1])'")
  }
  $expression = $expression.Replace("==", "-eq").Replace("!=", "-ne").Replace("&&", "-and").Replace("||", "-or")
  Assert-Contract ($expression -match "^(?:'[a-z_]*'|-eq|-ne|-and|-or|[() ])+$") `
    "the windows-shell requirement uses something this check cannot evaluate: $expression"
  # GitHub binds && tighter than ||; PowerShell does not, so the grouping must be written out.
  Assert-Contract ($expression -notmatch "-and[^()]*-or|-or[^()]*-and") `
    "the windows-shell requirement must group && and || with parentheses: $expression"
  $required = if (& ([scriptblock]::Create($expression))) { "true" } else { "false" }
  $leftOut = @()
  if ($case.Release -eq "false") { $leftOut += $releaseParts }
  if ($case.Self -eq "false") { $leftOut += $selfTestParts }
  $needs = [ordered]@{ changes = @{ result = $case.Changes } }
  foreach ($part in $selfTestParts + $releaseParts) {
    $needs[$part] = @{ result = if ($leftOut -ccontains $part -or $case.Windows -eq "false") { "skipped" } else { "success" } }
  }
  if ($case.Odd) { $needs["shell-unit"].result = $case.Odd }
  $passed = $true
  try {
    & $gateScript -NeedsJson ($needs | ConvertTo-Json -Compress) -Required $required -LeftOut ($leftOut -join ",") | Out-Null
  } catch { $passed = $false }
  Assert-Contract ($passed -eq $case.Pass) `
    "windows-shell decided wrongly for '$($case.Name)' (required=$required, passed=$passed)"
}

$hardeningRunnerStep = [regex]::Match(
  $hardeningJobs["deterministic"],
  '(?ms)^      - name: Verify complete compiled validation runner contract\s+.*?(?=^      - |\z)'
)
$hardeningRunnerIf = [regex]::Match(
  $hardeningRunnerStep.Value,
  '(?m)^        if: ([^\r\n]+)\s*$'
)
Assert-Contract ($hardeningRunnerStep.Success -and $hardeningRunnerIf.Success -and
  (Get-CompiledInvocationCount $hardeningRunnerStep.Value) -eq 1 -and
  $hardeningRunnerIf.Groups[1].Value -match "env\.HARDENING_REQUIRED == 'true'" -and
  $hardeningRunnerIf.Groups[1].Value -match "github\.event_name != 'pull_request'" -and
  $hardeningRunnerIf.Groups[1].Value -match "matrix\.os == 'windows-2022'") `
  "hardening must keep one scheduled/manual fallback without duplicating the PR contract"
Assert-Contract ((Get-CompiledInvocationCount $hardeningWorkflow) -eq 1 -and
  $hardeningWorkflow -notmatch '(?m)^\s+run:.*(?:ValidationRunner\.Tests\.ps1|Invoke-ValidationRunnerContract\.ps1)') `
  "hardening must declare exactly one non-PR compiled runner fallback and no legacy invocation"
Assert-CompiledBuild $hardeningJobs["deterministic"]
Assert-CompleteProof $hardeningRunnerStep.Value
Assert-Contract ($runnerJob.Contains('path: .ci-validation-runner') -and
  $hardeningJobs["deterministic"].Contains('path: .ci-validation-runner')) `
  "both canonical execution paths must retain their compiled coverage and payload evidence"

$wrapper = Get-Content `
  (Join-Path $repoRoot "Tools\windows\Invoke-ValidationRunnerContract.ps1") -Raw
Assert-Contract (Test-CompiledCompatibilityWrapper $wrapper) `
  "the compatibility wrapper must build and execute only the normal compiled host"
foreach ($mutation in @(
    $wrapper.Replace(' @compilerArguments 2>&1', ' 2>&1'),
    $wrapper.Replace('"--fixture-compiler-input"', '"--fixture"'),
    $wrapper.Replace('"--fixture-compiler-input"', '"--suite"'),
    $wrapper.Replace('"--fixture-compiler-input"', '"--fixture-compiler-input-extra"'),
    $wrapper.Replace('"--fixture-compiler-input-sha256"', '"--other-sha256"'),
    $wrapper.Replace('if ($FixtureCompilerInput -or $FixtureCompilerInputSha256)', 'if ($true)')
  )) {
  Assert-Contract ($mutation -cne $wrapper -and -not (Test-CompiledCompatibilityWrapper $mutation)) `
    "the wrapper must reject missing forwarding, selectors, legacy/foreign fixture flags or unguarded compiler arguments"
}
Assert-CompleteProof $wrapper

$privateSdkArtifacts = Join-Path $repoRoot (".build\private-sdk-caller-" + [guid]::NewGuid().ToString("N"))
$null = New-Item -ItemType Directory -Path $privateSdkArtifacts
& (Join-Path $repoRoot "Tools\windows\ValidationRunner\Host\CiContracts\PrivateSdkCaller.Tests.ps1") `
  -RepositoryRoot $repoRoot.Path -ArtifactRoot $privateSdkArtifacts

Write-Host "Windows CI topology: $checks checks, 0 failures"
exit 0
