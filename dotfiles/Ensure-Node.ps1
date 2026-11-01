<#
.SYNOPSIS
  Ensures Node 20+ and npm actually run, repairing Node.js LTS when necessary.

.DESCRIPTION
  Package registration alone is insufficient: an NVM link can be broken even
  when WinGet considers Node installed. A healthy runtime, including one
  managed by NVM, is left alone. An unhealthy runtime is repaired with the
  standalone LTS installer, then checked again after refreshing the process
  PATH. No existing NVM installation or versions are removed.
#>
[CmdletBinding(SupportsShouldProcess)]
param()

$ErrorActionPreference = 'Stop'

function Get-NodeRuntime {
    $node = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    $npm = Get-Command npm.cmd -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $node -or -not $npm) {
        return @{ Ready = $false; Reason = 'node.exe or npm.cmd is not on PATH.' }
    }
    try {
        $nodeVersion = (& $node.Source --version | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $nodeVersion -notmatch '^v(\d+)\.\d+\.\d+' -or [int]$Matches[1] -lt 20) {
            return @{ Ready = $false; Reason = "Node 20+ required; found '$nodeVersion'." }
        }
        $npmVersion = (& $npm.Source --version | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $npmVersion -notmatch '^\d+\.\d+\.\d+') {
            return @{ Ready = $false; Reason = 'npm --version failed.' }
        }
        return @{
            Ready = $true; Node = $nodeVersion; Npm = $npmVersion
            NodePath = $node.Source; NpmPath = $npm.Source
        }
    } catch {
        return @{ Ready = $false; Reason = "Runtime probe failed: $($_.Exception.Message)" }
    }
}

function Update-NodeSessionPath {
    $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $user = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (($machine, $user, $env:Path) -join ';' -split ';' |
        Where-Object { $_ } | Select-Object -Unique) -join ';'
    $installed = Join-Path $env:ProgramFiles 'nodejs'
    $nodeOnPath = Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue
    $npmOnPath = Get-Command npm.cmd -CommandType Application -ErrorAction SilentlyContinue
    if ((-not $nodeOnPath -or -not $npmOnPath) -and
        (Test-Path -LiteralPath (Join-Path $installed 'node.exe')) -and
        (Test-Path -LiteralPath (Join-Path $installed 'npm.cmd')) -and
        (($env:Path -split ';') -notcontains $installed)) {
        $env:Path = "$installed;$env:Path"
    }
}

Update-NodeSessionPath
$runtime = Get-NodeRuntime
if (-not $runtime.Ready) {
    Write-Warning $runtime.Reason
    if (-not $PSCmdlet.ShouldProcess('OpenJS.NodeJS.LTS', 'Install or repair Node.js LTS and npm')) {
        return
    }

    $winget = Get-Command winget.exe -CommandType Application -ErrorAction SilentlyContinue
    if (-not $winget) { throw 'winget not found. Install App Installer before repairing Node.' }
    & $winget.Source install --id OpenJS.NodeJS.LTS --exact --source winget --force --silent `
        --accept-package-agreements --accept-source-agreements --disable-interactivity | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "Node.js LTS installation failed (exit $LASTEXITCODE). Setup is incomplete."
    }

    Update-NodeSessionPath
    $runtime = Get-NodeRuntime
    if (-not $runtime.Ready) {
        throw "Node.js LTS installer finished but the runtime is unusable: $($runtime.Reason) Inspect PATH and any NVM configuration; setup is incomplete."
    }
}

$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$persistentPaths = ([Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + $userPath) -split ';'
$missingBins = @(@((Split-Path -Parent $runtime.NodePath), (Split-Path -Parent $runtime.NpmPath)) |
    Where-Object { $_ -and $persistentPaths -notcontains $_ } | Select-Object -Unique)
if ($missingBins.Count -gt 0 -and
    $PSCmdlet.ShouldProcess('user PATH', "Prepend Node runtime directories: $($missingBins -join ';')")) {
    [Environment]::SetEnvironmentVariable('Path', (($missingBins -join ';') + ';' + $userPath), 'User')
    Write-Host '    Added the Node runtime to user PATH for new shells.' -ForegroundColor Green
}
Write-Host "    Node $($runtime.Node); npm $($runtime.Npm) are ready." -ForegroundColor Green
