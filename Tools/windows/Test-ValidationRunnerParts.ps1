[CmdletBinding()]
param(
  # Directory holding one coverage.json per invocation part.
  [Parameter(Mandatory)] [string] $Directory,
  [string] $ManifestDirectory = (Join-Path $PSScriptRoot "ValidationRunner/Manifests")
)

# Aggregate gate for the compiled validation runner, which CI runs as five parts on
# five machines. Each part must have reported complete coverage of its own units, and
# together they must have passed every unit in the manifests exactly once.
$ErrorActionPreference = "Stop"

function Fail([string] $message) { throw "Validation runner parts: $message" }

$parts = @("capture", "capture-scenes", "capture-quick-chat", "scenarios", "contracts")
$required = @(foreach ($name in @("host.json", "ui.json", "ownership.json")) {
    (Get-Content -LiteralPath (Join-Path $ManifestDirectory $name) -Raw | ConvertFrom-Json).units.id
  })
if ($required.Count -eq 0) { Fail "the manifests require no units" }
$files = @(Get-ChildItem -LiteralPath $Directory -Filter "coverage.json" -File -Recurse)
if ($files.Count -ne $parts.Count) { Fail "expected $($parts.Count) coverage reports, found $($files.Count)" }

$seenParts = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$passedBy = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
foreach ($file in $files) {
  $report = Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json
  $part = [string] $report.part
  if ($parts -cnotcontains $part) { Fail "unknown part '$part'" }
  if (-not $seenParts.Add($part)) { Fail "part '$part' reported twice" }
  if ($report.runner -cne "CompiledValidationRunner" -or $report.complete -ne $true -or
      @($report.errors).Count -ne 0 -or @($report.selectedSuites).Count -ne 0) {
    Fail "part '$part' did not report complete coverage"
  }
  foreach ($unit in @($report.units)) {
    if ($unit.status -cne "Passed" -or $unit.executedCount -le 0) { Fail "unit '$($unit.id)' did not pass in '$part'" }
    if ($passedBy.ContainsKey($unit.id)) { Fail "unit '$($unit.id)' ran in two parts" }
    $passedBy[$unit.id] = $part
  }
}
$missing = @($required | Where-Object { -not $passedBy.ContainsKey($_) })
if ($missing.Count -ne 0) { Fail "no part ran: $($missing -join ', ')" }
if ($passedBy.Count -ne $required.Count) { Fail "reported $($passedBy.Count) units, but the manifests require $($required.Count)" }
Write-Output "Validation runner parts: PASS ($($required.Count) units across $($parts.Count) parts)"
