[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$bootstrapPath = Join-Path $root 'bootstrap.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $bootstrapPath, [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw "Bootstrap parse errors: $errors" }

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$MessagePattern)
    $caught = $null
    try { & $Action } catch { $caught = $_ }
    Assert-True ($null -ne $caught) "Expected failure: $MessagePattern"
    Assert-True ($caught.Exception.Message -like $MessagePattern) "Unexpected error: $caught"
}

foreach ($name in @('Write-Step', 'Invoke-WinGetConfig')) {
    $functionAst = $ast.Find({
        param($node)
        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq $name
    }, $true)
    . ([scriptblock]::Create($functionAst.Extent.Text))
}

$baseAst = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.IfStatementAst] -and
        $node.Extent.Text.StartsWith('if (-not $Resume -and -not $SkipProvision)')
}, $true)
$baseRunner = [scriptblock]::Create(
    "[CmdletBinding(SupportsShouldProcess)] param()`n" + $baseAst.Extent.Text)
$nativeText = (Get-Content -LiteralPath $bootstrapPath -Raw)
$nativeRunner = [scriptblock]::Create(
    "[CmdletBinding(SupportsShouldProcess)] param()`n" +
    $nativeText.Substring($nativeText.IndexOf('# --- Native extras')))

function Reset-Mocks {
    param([int[]]$ApplyCodes, [bool[]]$PwshStates = @($true, $true))
    $script:applyCodes = New-Object 'System.Collections.Generic.Queue[int]'
    foreach ($code in $ApplyCodes) { $script:applyCodes.Enqueue($code) }
    $script:pwshStates = New-Object 'System.Collections.Generic.Queue[bool]'
    foreach ($state in $PwshStates) { $script:pwshStates.Enqueue($state) }
    $script:commands = New-Object 'System.Collections.Generic.List[string]'
    $script:validateExitCode = 1
    $script:vmcomputePresent = $true
    $script:wslMockState = @{ Calls = 0; Fail = $false }
    $script:driftChecks = New-Object 'System.Collections.Generic.List[string]'
    $script:markers = New-Object 'System.Collections.Generic.List[string]'
    $global:LASTEXITCODE = 0
}

# The dry-run report (lib\Get-WinGetConfigDrift.ps1) and the completion marker
# are tested elsewhere; here they only record that bootstrap called them.
function Show-WinGetConfigDrift {
    param([string]$Path, [string]$Description)
    $script:driftChecks.Add($Path)
}
function Write-CompletionMarker {
    param([string]$Status)
    $script:markers.Add($Status)
}

function winget {
    $script:commands.Add(($args -join ' '))
    if ($args[0] -eq 'configure' -and $args[1] -eq 'validate') {
        $global:LASTEXITCODE = $script:validateExitCode
    } elseif ($args[0] -eq 'configure' -and $args[1] -eq '-f') {
        $global:LASTEXITCODE = $script:applyCodes.Dequeue()
    } else {
        $global:LASTEXITCODE = 0
    }
    'Mock WinGet output'
}

function Get-Command {
    param([string]$Name, [string]$ErrorAction)
    if ($Name -ne 'pwsh') { throw "Unexpected command lookup: $Name" }
    if ($script:pwshStates.Dequeue()) { return [pscustomobject]@{ Name = 'pwsh' } }
}

function Update-SessionPath {}

function Get-CimInstance {
    param([string]$ClassName, [string]$Filter, [string]$ErrorAction)
    if ($script:vmcomputePresent) { return [pscustomobject]@{ Name = 'vmcompute' } }
}

function Invoke-ConfigTest {
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$PassThru)
    Invoke-WinGetConfig -Path $bootstrapPath -Description 'test configuration' -PassThru:$PassThru
}

function Invoke-NativeTest {
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $wslStorageScript = Join-Path $env:TEMP "WindowsSetup-WslMock-$([guid]::NewGuid()).ps1"
    try {
        Set-Content -LiteralPath $wslStorageScript -Value @'
[CmdletBinding(SupportsShouldProcess)]
param()
if ($WhatIfPreference) { return }
$wslMockState.Calls++
if ($wslMockState.Fail) { throw 'Mock WSL storage failure.' }
'@
        & $nativeRunner
    } finally {
        Remove-Item -LiteralPath $wslStorageScript -Force -ErrorAction Stop
    }
}

Reset-Mocks @(0)
$output = @(Invoke-ConfigTest)
Assert-True ($output.Count -eq 0) 'Normal configuration leaked success pipeline output.'
Assert-True ($script:applyCodes.Count -eq 0) 'Advisory validation prevented apply.'

Reset-Mocks @(-1978286075)
Assert-Throws { Invoke-ConfigTest } '*exit -1978286075*Setup is incomplete*'

Reset-Mocks @(-1978286075)
$exitCode = Invoke-ConfigTest -PassThru
Assert-True ($exitCode -is [int] -and $exitCode -eq -1978286075) 'Deferred result was contaminated by WinGet output.'

Reset-Mocks @(0)
$null = Invoke-ConfigTest -WhatIf
Assert-True ($script:commands.Count -eq 0) '-WhatIf invoked WinGet.'
Assert-True ($script:driftChecks.Count -eq 1) '-WhatIf did not report what would change.'

Reset-Mocks @(0)
$null = Invoke-ConfigTest
Assert-True ($script:driftChecks.Count -eq 0) 'A real apply ran the dry-run report.'

$configFile = $bootstrapPath
$Resume = $false
$SkipProvision = $false

Reset-Mocks @(-1978286075, 0) @($false, $true)
& $baseRunner
Assert-True ($script:applyCodes.Count -eq 0) 'PowerShell 7 recovery pass did not run.'

Reset-Mocks @(-1978286075, -1978286075) @($false, $true)
Assert-Throws { & $baseRunner } '*recovery pass*Setup is incomplete*'

Reset-Mocks @(-1978286075) @($true, $true)
Assert-Throws { & $baseRunner } '*base configuration*Setup is incomplete*'
Assert-True ($script:applyCodes.Count -eq 0) 'Existing PowerShell triggered an unnecessary recovery pass.'

Reset-Mocks @(-1978286075) @($false, $false)
Assert-Throws { & $baseRunner } '*base configuration*Setup is incomplete*'

$Resume = $true
$effectiveMode = 'Native'
$nativePostFile = $bootstrapPath
$script:resumeOutput = @()
Reset-Mocks @(-1978286075)
Assert-Throws {
    Invoke-NativeTest 6>&1 | ForEach-Object { $script:resumeOutput += [string]$_ }
} '*native overlay: Docker Desktop*Setup is incomplete*'
Assert-True (-not ($script:resumeOutput -match '==> Done|Docker Desktop adds you')) 'Failed resume printed success guidance.'
Assert-True ($script:wslMockState.Calls -eq 1) 'Resume skipped WSL storage before applying Docker.'
Assert-True ($script:markers.Count -eq 0) 'A failed resume recorded completion.'

Reset-Mocks @(0)
$resumeOutput = @(Invoke-NativeTest 6>&1 | ForEach-Object { [string]$_ })
Assert-True ([bool]($resumeOutput -match '==> Done')) 'Successful resume did not report completion.'
Assert-True ([bool]($resumeOutput -match 'Docker Desktop adds you')) 'Successful resume lost first-use guidance.'
Assert-True ($script:markers.Count -eq 1 -and $script:markers[0] -eq 'complete') 'Successful resume did not record completion.'

Reset-Mocks @(0)
$script:vmcomputePresent = $false
Assert-Throws { Invoke-NativeTest } '*Virtual Machine Platform still is not active*'
Assert-True ($script:commands.Count -eq 0) 'Resume invoked WinGet without active Virtual Machine Platform.'
Assert-True ($script:wslMockState.Calls -eq 0) 'Resume configured WSL storage without active Virtual Machine Platform.'

Reset-Mocks @(0)
$script:wslMockState.Fail = $true
Assert-Throws { Invoke-NativeTest } '*Mock WSL storage failure*'
Assert-True ($script:commands.Count -eq 0) 'Resume installed Docker after WSL storage failed.'

Write-Host 'Bootstrap failure-reporting tests passed.' -ForegroundColor Green
