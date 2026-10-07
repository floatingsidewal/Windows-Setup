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
    $global:LASTEXITCODE = 0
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
    & $nativeRunner 6>&1 | ForEach-Object { $script:resumeOutput += [string]$_ }
} '*native overlay: Ubuntu distro and Docker Desktop*Setup is incomplete*'
Assert-True (-not ($script:resumeOutput -match '==> Done|Docker Desktop adds you')) 'Failed resume printed success guidance.'

Reset-Mocks @(0)
$resumeOutput = @(& $nativeRunner 6>&1 | ForEach-Object { [string]$_ })
Assert-True ([bool]($resumeOutput -match '==> Done')) 'Successful resume did not report completion.'
Assert-True ([bool]($resumeOutput -match 'Docker Desktop adds you')) 'Successful resume lost first-use guidance.'

Reset-Mocks @(0)
$script:vmcomputePresent = $false
Assert-Throws { & $nativeRunner } '*Virtual Machine Platform still is not active*'
Assert-True ($script:commands.Count -eq 0) 'Resume invoked WinGet without active Virtual Machine Platform.'

Write-Host 'Bootstrap failure-reporting tests passed.' -ForegroundColor Green
