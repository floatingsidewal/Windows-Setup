<#
.SYNOPSIS
  Installs the No BS apps (NoBSPhotos, NoBSSounds, NoBSVideo) from winget.

.DESCRIPTION
  An app that is already installed is left alone; `winget upgrade` keeps it
  current. An app winget does not know yet (not published to winget-pkgs) is
  skipped with a warning, so it is picked up on the first run after it is
  published. Any other install failure stops setup.

  This only installs. To make an app the default for its file types, open it
  and use ... > Register locally, then click Set default in Settings.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string[]]$PackageId = @(
        'floatingsidewal.NoBSPhotos'
        'floatingsidewal.NoBSSounds'
        'floatingsidewal.NoBSVideo'
    )
)

$ErrorActionPreference = 'Stop'

# APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND (0x8A150014): `winget list` uses
# it for "not installed", `winget install` for "no such package in the source".
$NoPackageFound = -1978335212

function Invoke-WinGet {
    param([string[]]$Arguments, [switch]$Quiet)
    if ($Quiet) { & $script:wingetPath @Arguments *> $null }
    else        { & $script:wingetPath @Arguments | Out-Host }
    $LASTEXITCODE
}

$winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue
if (-not $winget) { throw 'winget not found. Install App Installer before the No BS apps.' }
$script:wingetPath = $winget.Source

foreach ($id in $PackageId) {
    # Quiet: "No installed package found" is the expected answer, not news.
    $listExit = Invoke-WinGet -Quiet @('list', '--id', $id, '--exact', '--accept-source-agreements', '--disable-interactivity')
    if ($listExit -eq 0) {
        Write-Host "    $id is already installed." -ForegroundColor Green
        continue
    }

    if (-not $PSCmdlet.ShouldProcess($id, 'winget install')) { continue }

    $installExit = Invoke-WinGet @('install', '--id', $id, '--exact', '--source', 'winget', '--silent',
        '--accept-package-agreements', '--accept-source-agreements', '--disable-interactivity')
    if ($installExit -eq 0) {
        Write-Host "    Installed $id." -ForegroundColor Green
    } elseif ($installExit -eq $NoPackageFound) {
        Write-Warning "$id is not in the winget source yet (not published). Skipping; a later run installs it."
    } else {
        throw "Installing $id failed (exit $installExit). Setup is incomplete."
    }
}
