[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$scriptPath = Join-Path $root 'dotfiles\Install-NoBSApps.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $scriptPath, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "No BS apps script parse errors: $errors" }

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

$body = @($ast.EndBlock.Statements | ForEach-Object { $_.Extent.Text }) -join "`n"
$runner = [scriptblock]::Create(
    "[CmdletBinding(SupportsShouldProcess)]`n" + $ast.ParamBlock.Extent.Text + "`n" + $body)

$notFound = -1978335212
$ids = 'floatingsidewal.NoBSPhotos', 'floatingsidewal.NoBSSounds', 'floatingsidewal.NoBSVideo'

# Per-package exit codes the mock winget returns for `list` and `install`.
function Reset-Mocks {
    param([hashtable]$List = @{}, [hashtable]$Install = @{})
    $script:listExit = $List
    $script:installExit = $Install
    $script:installs = New-Object 'System.Collections.Generic.List[string]'
}
function Get-Command {
    param($Name, $CommandType, $ErrorAction)
    if ($Name -eq 'winget.exe') { return [pscustomobject]@{ Source = 'Mock-WinGet' } }
}
function Mock-WinGet {
    $verb = $args[0]
    $id = $args[[array]::IndexOf($args, '--id') + 1]
    if ($verb -eq 'list') {
        $global:LASTEXITCODE = if ($script:listExit.ContainsKey($id)) { $script:listExit[$id] } else { $notFound }
    } else {
        $script:installs.Add(($args -join ' '))
        $global:LASTEXITCODE = if ($script:installExit.ContainsKey($id)) { $script:installExit[$id] } else { 0 }
    }
}

# Nothing installed, everything published: all three install, exactly, from winget.
Reset-Mocks
& $runner
Assert-True ($script:installs.Count -eq 3) 'Not every app was installed.'
foreach ($id in $ids) {
    Assert-True (@($script:installs | Where-Object { $_ -like "install --id $id --exact --source winget*" }).Count -eq 1) "$id was not installed exactly from winget."
}

# Already installed: left alone.
Reset-Mocks -List @{ 'floatingsidewal.NoBSPhotos' = 0 }
& $runner
Assert-True ($script:installs.Count -eq 2) 'An installed app was reinstalled.'
Assert-True (-not ($script:installs -like '*NoBSPhotos*')) 'NoBSPhotos was reinstalled.'

# Not published yet: warn, skip, keep going.
Reset-Mocks -Install @{ 'floatingsidewal.NoBSSounds' = $notFound }
$warnings = @(& $runner 3>&1 | Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
Assert-True ($script:installs.Count -eq 3) 'An unpublished app stopped the others.'
Assert-True ($warnings.Count -eq 1 -and "$($warnings[0])" -like '*NoBSSounds*not in the winget source*') 'Unpublished app did not warn.'

# Real install failure: stop setup.
Reset-Mocks -Install @{ 'floatingsidewal.NoBSVideo' = 5 }
Assert-Throws { & $runner } '*NoBSVideo failed (exit 5)*incomplete*'

# -WhatIf installs nothing.
Reset-Mocks
& $runner -WhatIf
Assert-True ($script:installs.Count -eq 0) '-WhatIf invoked the installer.'

# Bootstrap runs the step on provision only, and forwards -WhatIf.
$bootstrap = Get-Content -LiteralPath (Join-Path $root 'bootstrap.ps1') -Raw
$bootstrapAst = [System.Management.Automation.Language.Parser]::ParseInput(
    $bootstrap, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) 'Bootstrap does not parse.'
$block = $bootstrapAst.Find({
    param($node)
    $node -is [System.Management.Automation.Language.IfStatementAst] -and
        $node.Extent.Text.Contains('& $noBSAppsScript @noBSArgs')
}, $true)
Assert-True ($null -ne $block) 'Bootstrap does not run Install-NoBSApps.ps1.'
$blockRunner = [scriptblock]::Create(
    "[CmdletBinding(SupportsShouldProcess)] param()`n" + $block.Extent.Text)
function Write-Step {}
$noBSAppsScript = Join-Path $env:TEMP "WindowsSetup-NoBSMock-$([guid]::NewGuid()).ps1"
$state = @{ Calls = 0; DryRuns = 0 }
try {
    Set-Content -LiteralPath $noBSAppsScript -Value @'
[CmdletBinding(SupportsShouldProcess)] param()
if ($WhatIfPreference) { $state.DryRuns++ } else { $state.Calls++ }
'@
    $SkipProvision = $false
    $Resume = $false
    & $blockRunner
    Assert-True ($state.Calls -eq 1) 'Provision skipped the No BS apps.'
    & $blockRunner -WhatIf
    Assert-True ($state.DryRuns -eq 1 -and $state.Calls -eq 1) 'Bootstrap did not forward -WhatIf.'
    $Resume = $true
    & $blockRunner
    $Resume = $false
    $SkipProvision = $true
    & $blockRunner
    Assert-True ($state.Calls -eq 1) 'Resume or -SkipProvision ran the No BS apps step.'
} finally {
    Remove-Item -LiteralPath $noBSAppsScript -Force
}

Write-Host 'No BS apps tests passed.' -ForegroundColor Green
