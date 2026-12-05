[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$bootstrap = Join-Path $root 'bootstrap.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($bootstrap, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "Bootstrap parse errors: $errors" }

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$fn = $ast.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-CompletionMarker'
}, $true)
Assert-True ($null -ne $fn) 'Bootstrap has no Write-CompletionMarker.'

# Every successful exit records a status; the throw paths do not.
$text = Get-Content -LiteralPath $bootstrap -Raw
$doneCount = ([regex]::Matches($text, "(?m)^\s*Write-Step 'Done'")).Count
$completeCount = ([regex]::Matches($text, "(?m)^\s*Write-CompletionMarker -Status complete\s*\r?\n\s*Write-Step 'Done'")).Count
Assert-True ($doneCount -eq 3 -and $completeCount -eq $doneCount) "Not every 'Done' records completion ($completeCount of $doneCount)."
Assert-True (([regex]::Matches($text, 'Write-CompletionMarker -Status awaiting-reboot')).Count -eq 2) 'Reboot exits do not record awaiting-reboot.'

$runner = [scriptblock]::Create(
    "[CmdletBinding(SupportsShouldProcess)] param([string]`$Status)`n" + $fn.Extent.Text + "`nWrite-CompletionMarker -Status `$Status")

$stateDir = Join-Path $env:TEMP "WindowsSetup-Marker-$([guid]::NewGuid())"
$RepoRoot = $root
$effectiveMode = 'Parallels'
$Resume = $false; $SkipProvision = $false; $M365 = $true; $DarkTheme = $false
$markerPath = Join-Path $stateDir 'last-run.json'
try {
    & $runner -Status complete -WhatIf
    Assert-True (-not (Test-Path -LiteralPath $markerPath)) '-WhatIf wrote the marker.'

    & $runner -Status complete
    $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
    Assert-True ($marker.status -eq 'complete') 'Marker status is wrong.'
    Assert-True ($marker.mode -eq 'Parallels' -and $marker.m365 -eq $true -and $marker.skipProvision -eq $false) 'Marker lost the run options.'
    Assert-True ($marker.commit -match '^[0-9a-f]{40}$') 'Marker has no commit.'
    Assert-True ([datetimeoffset]::Parse($marker.finishedAt) -gt [datetimeoffset]::Now.AddMinutes(-5)) 'Marker time is wrong.'

    & $runner -Status awaiting-reboot
    $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
    Assert-True ($marker.status -eq 'awaiting-reboot') 'A later run did not overwrite the marker.'
} finally {
    Remove-Item -LiteralPath $stateDir -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'Completion marker tests passed.' -ForegroundColor Green
