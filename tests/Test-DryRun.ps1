[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

# --- winget configure test parsing -------------------------------------------
. (Join-Path $root 'lib\Get-WinGetConfigDrift.ps1')

$shield = [char]::ConvertFromUtf32(0x1F6E1)
$fixture = @(
    'Microsoft.WinGet/Package [Terminal]'
    '  Install Windows Terminal'
    '  Settings:'
    '    id: Microsoft.WindowsTerminal'
    '    useLatest: true'
    "Microsoft.WinGet/Package$shield  [WireGuard]"
    '  Settings:'
    '    id: WireGuard.WireGuard'
    'Microsoft.Windows/Registry [TipsOff]'
    '  Settings:'
    '    keyPath: HKCU\Software\Example'
    'Microsoft.DSC.Transitional/PowerShellScript [InstallPsmux]'
    '  Settings:'
    '    testScript: return $false'
    "Microsoft.WinGet/Package [Terminal]`r"
    "  \ `r  System is in the described configuration state."
    "Microsoft.WinGet/Package$shield  [WireGuard]"
    '  System is not in the described configuration state.'
    'Microsoft.Windows/Registry [TipsOff]'
    '  System is in the described configuration state.'
    'Microsoft.DSC.Transitional/PowerShellScript [InstallPsmux]'
    '  System is not in the described configuration state.'
    'System is not in the described configuration state.'
)
$result = ConvertFrom-WinGetConfigTest -Lines $fixture
Assert-True ($result.InState -eq 2) "Expected 2 units in state, got $($result.InState)."
Assert-True ($result.Drift.Count -eq 2) "Expected 2 drifted units, got $($result.Drift.Count) (the overall summary line must not count)."
Assert-True ($result.Drift[0].Name -eq 'WireGuard' -and $result.Drift[0].PackageId -eq 'WireGuard.WireGuard') 'Package drift lost its id.'
Assert-True ($result.Drift[1].Name -eq 'InstallPsmux' -and -not $result.Drift[1].PackageId) 'Script drift was given a package id.'

# The shield as it arrives through a non-UTF-8 console: mojibake letters.
$mojibake = [string][char]0x00F0 + [char]0x0178 + [char]0x203A + [char]0x00A1
$garbled = ConvertFrom-WinGetConfigTest -Lines @(
    "Microsoft.WinGet/Package$mojibake  [Python]", '    id: Python.Python.3.14',
    "Microsoft.WinGet/Package$mojibake  [NodeJS]", '    id: OpenJS.NodeJS.LTS',
    "Microsoft.WinGet/Package$mojibake  [Python]", '  System is not in the described configuration state.',
    "Microsoft.WinGet/Package$mojibake  [NodeJS]", '  System is not in the described configuration state.')
Assert-True ($garbled.Drift.Count -eq 2) 'Units with a garbled elevation shield were not recognised.'
Assert-True ($garbled.Drift[0].PackageId -eq 'Python.Python.3.14' -and $garbled.Drift[1].PackageId -eq 'OpenJS.NodeJS.LTS') 'Garbled headers mixed up package ids.'

$empty = ConvertFrom-WinGetConfigTest -Lines @('Configuration is disabled. Run winget configure --enable.')
Assert-True ($empty.InState -eq 0 -and $empty.Drift.Count -eq 0) 'Unparseable output produced units.'

# --- bootstrap wiring ----------------------------------------------------------
$tokens = $null; $errors = $null
$bootstrapPath = Join-Path $root 'bootstrap.ps1'
$bootstrapAst = [System.Management.Automation.Language.Parser]::ParseFile($bootstrapPath, [ref]$tokens, [ref]$errors)
Assert-True ($errors.Count -eq 0) 'Bootstrap does not parse.'
$bootstrap = Get-Content -LiteralPath $bootstrapPath -Raw

$invoke = $bootstrapAst.Find({ param($n)
    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-WinGetConfig' }, $true)
Assert-True ($invoke.Extent.Text -match 'elseif \(\$WhatIfPreference\)\s*\{[^}]*Show-WinGetConfigDrift') 'A -WhatIf apply does not report drift.'

Assert-True ($bootstrap -match "if \(-not \`$isAdmin -and \`$WhatIfPreference\)") 'A -WhatIf run still elevates.'
foreach ($forwarded in "'-KeyboardManagerSource', `$KeyboardManagerSource", "`$fwd += '-SkipKeyboardManager'",
                       "`$fwd += '-SkipFancyZones'", "`$fwd += '-WhatIf'") {
    Assert-True ($bootstrap.Contains($forwarded)) "The sudo re-invoke does not forward: $forwarded"
}
# Every switch/string parameter except the internal ones must be forwarded.
$params = $bootstrapAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }
$notForwarded = @('RepoRoot', 'Mode', 'DetectOnly', 'NoElevate') # forwarded differently, or meaningless elevated
foreach ($p in $params | Where-Object { $_ -notin $notForwarded }) {
    Assert-True ($bootstrap -match "'-$p'") "The sudo re-invoke does not forward -$p."
}

# --- PowerToys importers compare before writing -------------------------------
$realLocal = $env:LOCALAPPDATA
$sandbox = Join-Path $env:TEMP "WindowsSetup-DryRun-$([guid]::NewGuid())"
try {
    $env:LOCALAPPDATA = $sandbox
    New-Item -ItemType Directory -Path (Join-Path $sandbox 'PowerToys') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $sandbox 'PowerToys\PowerToys.exe') -Value ''
    $pt = Join-Path $sandbox 'Microsoft\PowerToys'

    # FancyZones: seed the live state to match the repo exactly.
    $fzSource = Join-Path $root 'powertoys\fancyzones'
    $fzDir = Join-Path $pt 'FancyZones'
    New-Item -ItemType Directory -Path $fzDir -Force | Out-Null
    foreach ($f in Get-ChildItem $fzSource -Filter *.json) {
        # Different formatting, same content: must still count as up to date.
        Get-Content $f.FullName -Raw | ConvertFrom-Json | ConvertTo-Json -Depth 32 -Compress |
            Set-Content (Join-Path $fzDir $f.Name)
    }
    @{ enabled = @{ FancyZones = $true; 'Keyboard Manager' = $true } } | ConvertTo-Json -Depth 5 |
        Set-Content (Join-Path $pt 'settings.json')
    @{ name = 'FancyZones'; properties = @{
        fancyzones_overrideSnapHotkeys = @{ value = $true }
        fancyzones_moveWindowsBasedOnPosition = @{ value = $true }
        fancyzones_moveWindowAcrossMonitors = @{ value = $true }
        fancyzones_quickLayoutSwitch = @{ value = $true } } } | ConvertTo-Json -Depth 5 |
        Set-Content (Join-Path $fzDir 'settings.json')

    # Real (not -WhatIf) run: matching state must return before PowerToys is touched.
    $out = & (Join-Path $root 'powertoys\Import-FancyZones.ps1') -SourcePath $fzSource 6>&1 | Out-String
    Assert-True ($out -match 'already matches - nothing to change') "FancyZones re-imported a matching config: $out"
    Assert-True (-not (Get-ChildItem $pt -Filter 'FancyZones.bak-*')) 'FancyZones made a backup with nothing to change.'

    # A local edit is reported as a replacement.
    '{"custom-layouts":[]}' | Set-Content (Join-Path $fzDir 'custom-layouts.json')
    $warnings = @(& (Join-Path $root 'powertoys\Import-FancyZones.ps1') -SourcePath $fzSource -WhatIf 3>&1 6>$null |
        Where-Object { $_ -is [System.Management.Automation.WarningRecord] })
    Assert-True ($warnings.Count -eq 1 -and "$($warnings[0])" -like '*custom-layouts.json*replaces the local version*') 'A differing layout file was not called out.'

    # Keyboard Manager: matching state is left alone.
    $kbmSource = Join-Path $root 'powertoys\keyboard-manager'
    $kbmDir = Join-Path $pt 'Keyboard Manager'
    New-Item -ItemType Directory -Path $kbmDir -Force | Out-Null
    Copy-Item (Join-Path $kbmSource '*.json') $kbmDir
    @{ name = 'Keyboard Manager'; properties = @{
        activeConfiguration = @{ value = 'default' }; keyboardConfigurations = @{ value = @('default') } } } |
        ConvertTo-Json -Depth 5 | Set-Content (Join-Path $kbmDir 'settings.json')
    $out = & (Join-Path $root 'powertoys\Import-KeyboardManager.ps1') -SourcePath $kbmSource 6>&1 | Out-String
    Assert-True ($out -match 'already matches - nothing to change') "Keyboard Manager re-imported a matching config: $out"
} finally {
    $env:LOCALAPPDATA = $realLocal
    Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'Dry-run tests passed.' -ForegroundColor Green
