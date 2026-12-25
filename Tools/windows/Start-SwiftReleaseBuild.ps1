<#
.SYNOPSIS
  Starts the Swift release build in the background so a CI job can build its Zig
  products at the same time.

.DESCRIPTION
  The release build is one long single-threaded compile, and the jobs that need it
  have several minutes of other work that does not. This runs
  stage-swift-products.ps1, the build the release workflow uses, in a separate
  process and publishes GRAPHCODE_SWIFT_RELEASE_BUILD to later steps. validate.ps1
  waits for that build where it would otherwise run its own, and fails if the build
  failed. Without this script validate.ps1 builds in the foreground as before.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$stateRoot = Join-Path $repoRoot ".build\swift-release-build"
if (Test-Path -LiteralPath $stateRoot) {
  throw "A background Swift release build was already started: $stateRoot"
}
New-Item -ItemType Directory -Path $stateRoot | Out-Null

$quote = { param([string] $value) "'" + $value.Replace("'", "''") + "'" }
$log = Join-Path $stateRoot "build.log"
$receipt = Join-Path $stateRoot "exit-code.txt"
# The receipt is renamed into place, so a reader never sees it half written.
$command = @"
`$code = 1
try {
  & $(& $quote (Join-Path $PSScriptRoot "stage-swift-products.ps1")) *> $(& $quote $log)
  `$code = 0
} catch {
  `$_ | Out-String | Add-Content -LiteralPath $(& $quote $log)
}
[IO.File]::WriteAllText($(& $quote "$receipt.partial"), "`$code")
[IO.File]::Move($(& $quote "$receipt.partial"), $(& $quote $receipt))
"@
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
$process = Start-Process -FilePath (Get-Command pwsh).Source -WindowStyle Hidden -PassThru `
  -ArgumentList @("-NoProfile", "-NonInteractive", "-EncodedCommand", $encoded)
[IO.File]::WriteAllText((Join-Path $stateRoot "process-id.txt"), "$($process.Id)")

if ($env:GITHUB_ENV) {
  "GRAPHCODE_SWIFT_RELEASE_BUILD=$stateRoot" | Add-Content -LiteralPath $env:GITHUB_ENV
}
Write-Host "Started the Swift release build in the background: pid=$($process.Id) state=$stateRoot"
