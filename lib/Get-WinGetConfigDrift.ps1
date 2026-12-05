<#
.SYNOPSIS
  Dry-run support for the winget configurations: which units would change.

.DESCRIPTION
  `winget configure test` is read-only. It prints every unit (type, [name] and
  settings), then one result line per unit. ConvertFrom-WinGetConfigTest turns
  that text into the units that are not in their described state; Show-
  WinGetConfigDrift runs the test and reports them, saying for each package
  whether it would be installed or upgraded.
#>

$script:NotInState = 'System is not in the described configuration state.'
$script:InState    = 'System is in the described configuration state.'

function ConvertFrom-WinGetConfigTest {
    param([AllowEmptyString()][string[]]$Lines)

    $packageIds = @{}
    $drift = New-Object System.Collections.Generic.List[object]
    $inState = 0
    $current = $null

    foreach ($raw in $Lines) {
        # Progress spinners rewrite a line with carriage returns; keep the last frame.
        $line = ($raw -split "`r")[-1].TrimEnd()
        # Between the type and [name] winget prints a shield emoji for units that
        # need elevation. Captured through a non-UTF-8 console it arrives as
        # mojibake letters, so allow anything there except brackets.
        if ($line -cmatch '^(?<type>[A-Za-z][A-Za-z0-9.]*/[A-Za-z0-9.]+)[^\[\]\s]*\s*\[(?<name>[^\]]+)\]$') {
            $current = [pscustomobject]@{ Type = $Matches.type; Name = $Matches.name }
            continue
        }
        if (-not $current) { continue }
        if ($line -match '^\s+id:\s*(?<id>\S+)$' -and $current.Type -eq 'Microsoft.WinGet/Package') {
            $packageIds[$current.Name] = $Matches.id
            continue
        }
        $text = $line.Trim()
        if ($text -eq $script:InState) {
            $inState++
            $current = $null
        } elseif ($text -eq $script:NotInState) {
            $drift.Add([pscustomobject]@{
                Type = $current.Type; Name = $current.Name; PackageId = $null
            })
            $current = $null
        }
    }

    foreach ($unit in $drift) {
        if ($packageIds.ContainsKey($unit.Name)) { $unit.PackageId = $packageIds[$unit.Name] }
    }
    [pscustomobject]@{ InState = $inState; Drift = $drift.ToArray() }
}

function Test-WinGetPackageInstalled {
    param([Parameter(Mandatory)][string]$Id)
    # Not --exact: that match is case-sensitive, and a manifest id can differ in
    # case from what is installed (Microsoft.winappcli vs Microsoft.WinAppCli).
    $out = winget list --id $Id --accept-source-agreements --disable-interactivity 2>$null | Out-String
    return $out -match "(?im)\s$([regex]::Escape($Id))\s"
}

function Show-WinGetConfigDrift {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Description = (Split-Path -Leaf $Path)
    )

    Write-Host "    Checking what would change (winget configure test, read-only)..." -ForegroundColor DarkGray
    $lines = @(winget configure test -f $Path --accept-configuration-agreements --disable-interactivity 2>&1 |
        ForEach-Object { "$_" })
    $result = ConvertFrom-WinGetConfigTest -Lines $lines

    if ($result.InState -eq 0 -and $result.Drift.Count -eq 0) {
        Write-Warning "Could not test $Description (winget configure test exit $LASTEXITCODE). Last lines:"
        $lines | Select-Object -Last 5 | ForEach-Object { Write-Host "      $_" -ForegroundColor DarkGray }
        return $result
    }

    $total = $result.InState + $result.Drift.Count
    if ($result.Drift.Count -eq 0) {
        Write-Host "    All $total units already in place - applying would change nothing." -ForegroundColor Green
        return $result
    }

    Write-Host "    $($result.InState) of $total units already in place. Applying would change:" -ForegroundColor Yellow
    foreach ($unit in $result.Drift) {
        if ($unit.PackageId) {
            $action = if (Test-WinGetPackageInstalled -Id $unit.PackageId) { 'upgrade' } else { 'install' }
            Write-Host ("      {0,-8} {1} ({2})" -f $action, $unit.Name, $unit.PackageId)
        } else {
            Write-Host ("      {0,-8} {1} ({2})" -f 'run', $unit.Name, $unit.Type)
        }
    }
    return $result
}
