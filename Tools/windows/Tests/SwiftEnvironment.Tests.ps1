. (Join-Path $PSScriptRoot '..\Import-PinnedPester.ps1')

Describe 'Swift environment initialization' {
  BeforeAll {
    $runner = (Resolve-Path (Join-Path $PSScriptRoot '..\validate.ps1')).Path
    $ast = [Management.Automation.Language.Parser]::ParseFile($runner, [ref]$null, [ref]$null)
    $definitions = @($ast.FindAll({
          param($node)
          $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -ceq 'Initialize-SwiftEnvironment'
        }, $true))
    if ($definitions.Count -ne 1) { throw 'Missing unique Initialize-SwiftEnvironment' }
    . ([scriptblock]::Create($definitions[0].Extent.Text))
    # Function under test, plus every process variable it changes.
    $names = @('PATH', 'SDKROOT', 'INCLUDE', 'LIB', 'LIBPATH', 'VCINSTALLDIR', 'VCToolsInstallDir',
      'VCToolsVersion', 'VSINSTALLDIR', 'VisualStudioVersion', 'WindowsSdkDir', 'WindowsSDKVersion',
      'UniversalCRTSdkDir', 'UCRTVersion')
  }
  BeforeEach {
    $saved = @{}
    foreach ($name in $names) { $saved[$name] = [Environment]::GetEnvironmentVariable($name) }
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $toolBin = Join-Path $root 'Toolchains\6.3.3+Asserts\usr\bin'
    $runtime = Join-Path $root 'Runtimes\6.3.3\usr\bin'
    foreach ($directory in @($toolBin, $runtime)) { $null = New-Item -ItemType Directory -Force -Path $directory }
    $swift = "$root\Toolchains\6.3.3+Asserts\usr\bin\swift.exe"
    $inherited = 'C:\First;C:\Second;C:\first'
  }
  AfterEach {
    foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
  }

  It 'puts the toolchain first, then its runtime, then the inherited entries unchanged' {
    $env:PATH = $inherited
    Initialize-SwiftEnvironment $swift
    $actual = $env:PATH
    $actual | Should -BeExactly "$toolBin;$runtime;$inherited"
  }
  It 'does not grow PATH when initialized once per Swift task' {
    $env:PATH = $inherited
    Initialize-SwiftEnvironment $swift
    $once = $env:PATH
    foreach ($repeat in 2..9) { Initialize-SwiftEnvironment $swift }
    $actual = $env:PATH
    Write-Host "SWIFT_ENVIRONMENT_PATH_LENGTH before=$($inherited.Length) once=$($once.Length) nine=$($actual.Length)"
    $actual | Should -BeExactly $once
  }
  It 'moves inherited Swift entries that differ by case or trailing separator to the front' {
    $env:PATH = "C:\First;$($toolBin.ToUpperInvariant())\;C:\Second;$($runtime.ToUpperInvariant())\;$toolBin"
    Initialize-SwiftEnvironment $swift
    $actual = $env:PATH
    $actual | Should -BeExactly "$toolBin;$runtime;C:\First;C:\Second"
  }
  It 'handles a toolchain outside the standard layout' {
    $env:PATH = $inherited
    $custom = "$root\custom\swift.exe"
    foreach ($repeat in 1..3) { Initialize-SwiftEnvironment $custom }
    $actual = $env:PATH
    $actual | Should -BeExactly "$(Split-Path $custom);$inherited"
  }
  It 'keeps cmd.exe able to extend PATH after nine initializations' -Skip:(-not $IsWindows) {
    # Hosted runners start near 5743 characters and vcvars adds about 1800.
    $filler = (1..70 | ForEach-Object { 'C:\Filler\{0:d3}\{1}' -f $_, ('x' * 66) }) -join ';'
    $env:PATH = "$([Environment]::SystemDirectory);$filler"
    foreach ($repeat in 1..9) { Initialize-SwiftEnvironment $swift }
    $length = $env:PATH.Length
    $script = Join-Path $root 'extend-path.cmd'
    [IO.File]::WriteAllText($script,
      "@echo off`r`nset `"PATH=$('y' * 1800);%PATH%`"`r`nif errorlevel 1 exit /b 1`r`necho extended`r`n")
    $output = @(& (Join-Path ([Environment]::SystemDirectory) 'cmd.exe') /d /c $script 2>&1)
    $exitCode = $LASTEXITCODE
    Write-Host "SWIFT_ENVIRONMENT_CMD_PATH_LENGTH inherited=$length extended=$($length + 1801) limit=8191"
    $exitCode | Should -Be 0
    ($output -join "`n") | Should -BeExactly 'extended'
    ($length + 1801) | Should -BeLessThan 8191
  }
}
