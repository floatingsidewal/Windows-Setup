[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'dotfiles\Ensure-Node.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $scriptPath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "Node script parse errors: $errors" }

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}
function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern)
    $caught = $null
    try { & $Action } catch { $caught = $_ }
    Assert-True ($null -ne $caught) "Expected failure: $Pattern"
    Assert-True ($caught.Exception.Message -like $Pattern) "Unexpected failure: $caught"
}

foreach ($statement in $ast.EndBlock.Statements) {
    if ($statement -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($statement.Extent.Text))
    }
}
$body = @($ast.EndBlock.Statements |
    Where-Object { $_ -isnot [System.Management.Automation.Language.FunctionDefinitionAst] } |
    ForEach-Object { $_.Extent.Text }) -join "`n"
$runner = [scriptblock]::Create("[CmdletBinding(SupportsShouldProcess)] param()`n$body")

function Reset-Mocks {
    param([string]$Node = 'v24.0.0', [bool]$Npm = $true)
    $script:nodeVersion = $Node
    $script:npmHealthy = $Npm
    $script:installExit = 0
    $script:repairHealthy = $true
    $script:installs = New-Object 'System.Collections.Generic.List[string]'
    $script:pathRefreshes = 0
    $global:LASTEXITCODE = 0
}
function Get-Command {
    param($Name, $CommandType, $ErrorAction)
    if ($Name -eq 'node.exe' -and $script:nodeVersion) {
        return [pscustomobject]@{ Source = 'Mock-Node' }
    }
    if ($Name -eq 'npm.cmd') { return [pscustomobject]@{ Source = 'Mock-Npm' } }
    if ($Name -eq 'winget.exe') { return [pscustomobject]@{ Source = 'Mock-WinGet' } }
}
function Mock-Node { $global:LASTEXITCODE = 0; $script:nodeVersion }
function Mock-Npm {
    $global:LASTEXITCODE = 0
    if (-not $script:npmHealthy) { $global:LASTEXITCODE = 1 }
    '10.0.0'
}
function Mock-WinGet {
    $script:installs.Add(($args -join ' '))
    $global:LASTEXITCODE = $script:installExit
    if ($script:repairHealthy) { $script:nodeVersion = 'v24.0.0'; $script:npmHealthy = $true }
}
function Update-NodeSessionPath { $script:pathRefreshes++ }

Reset-Mocks
& $runner
Assert-True ($script:installs.Count -eq 0) 'Healthy runtime was reinstalled.'

foreach ($case in @(
    @{ Node = ''; Npm = $true },
    @{ Node = 'v18.0.0'; Npm = $true },
    @{ Node = 'v24.0.0'; Npm = $false }
)) {
    Reset-Mocks @case
    & $runner
    Assert-True ($script:installs.Count -eq 1) 'Unhealthy runtime was not repaired.'
    Assert-True ($script:installs[0] -like '*--id OpenJS.NodeJS.LTS*--force*') 'Repair did not reinstall LTS.'
    Assert-True ($script:pathRefreshes -eq 2) 'Repair did not refresh PATH and re-probe.'
}

Reset-Mocks -Node ''
& $runner -WhatIf
Assert-True ($script:installs.Count -eq 0) '-WhatIf invoked the installer.'

Reset-Mocks -Node ''
$script:installExit = 7
Assert-Throws { & $runner } '*installation failed (exit 7)*incomplete*'

Reset-Mocks -Node ''
$script:repairHealthy = $false
Assert-Throws { & $runner } '*installer finished*unusable*incomplete*'

$pathBody = @($ast.EndBlock.Statements |
    Where-Object { $_.Extent.StartLineNumber -ge
        ($ast.EndBlock.Statements | Where-Object { $_.Extent.Text.StartsWith('$userPath =') }).Extent.StartLineNumber } |
    ForEach-Object { $_.Extent.Text }) -join "`n"
$pathRunner = [scriptblock]::Create("[CmdletBinding(SupportsShouldProcess)] param()`n$pathBody")
$fixtureBin = Join-Path $env:TEMP "WindowsSetup-NodeBin-$([guid]::NewGuid())"
$runtime = @{
    NodePath = Join-Path $fixtureBin 'node.exe'
    NpmPath = Join-Path $fixtureBin 'npm.cmd'
    Node = 'v24.0.0'; Npm = '10.0.0'
}
$beforePath = [Environment]::GetEnvironmentVariable('Path', 'User')
. $pathRunner -WhatIf
Assert-True ($missingBins.Count -eq 1 -and $missingBins[0] -eq $fixtureBin) 'Missing runtime directories were not planned for PATH.'
Assert-True ([Environment]::GetEnvironmentVariable('Path', 'User') -eq $beforePath) '-WhatIf changed user PATH.'

$bootstrap = Get-Content -LiteralPath (Join-Path $root 'bootstrap.ps1') -Raw
$bootstrapAst = [System.Management.Automation.Language.Parser]::ParseInput(
    $bootstrap, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) 'Bootstrap does not parse.'
$nodeBlock = $bootstrapAst.Find({
    param($node)
    $node -is [System.Management.Automation.Language.IfStatementAst] -and
        $node.Extent.Text.StartsWith('if (-not $SkipProvision)') -and
        $node.Extent.Text.Contains('& $nodeScript @nodeArgs')
}, $true)
Assert-True ($null -ne $nodeBlock) 'Bootstrap does not gate the runtime step with -SkipProvision.'
$blockRunner = [scriptblock]::Create(
    "[CmdletBinding(SupportsShouldProcess)] param()`n" + $nodeBlock.Extent.Text)
function Write-Step {}
$nodeScript = Join-Path $env:TEMP "WindowsSetup-NodeMock-$([guid]::NewGuid()).ps1"
$state = @{ Calls = 0; DryRuns = 0 }
try {
    Set-Content -LiteralPath $nodeScript -Value @'
[CmdletBinding(SupportsShouldProcess)] param()
if ($WhatIfPreference) { $state.DryRuns++ } else { $state.Calls++ }
'@
    $SkipProvision = $false
    $Resume = $false
    & $blockRunner
    $Resume = $true
    & $blockRunner
    Assert-True ($state.Calls -eq 2) 'Provision or resume omitted the runtime check.'
    & $blockRunner -WhatIf
    Assert-True ($state.DryRuns -eq 1 -and $state.Calls -eq 2) 'Bootstrap did not forward -WhatIf.'
    $SkipProvision = $true
    & $blockRunner
    Assert-True ($state.Calls -eq 2) '-SkipProvision ran the runtime step.'
} finally {
    Remove-Item -LiteralPath $nodeScript -Force
}
$config = Get-Content -LiteralPath (Join-Path $root 'config\dev-config.winget') -Raw
Assert-True ($config.Contains('id: OpenJS.NodeJS.LTS')) 'Base config lost Node LTS.'
Assert-True (-not $config.Contains('id: CoreyButler.NVMforWindows')) 'Base config still installs competing NVM.'

Write-Host 'Node runtime tests passed.' -ForegroundColor Green
