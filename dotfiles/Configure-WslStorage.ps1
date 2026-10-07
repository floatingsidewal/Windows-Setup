<#
.SYNOPSIS
  Installs or relocates Ubuntu on the largest fixed NTFS drive.

.DESCRIPTION
  Stores the distro under <drive>:\wsl\Ubuntu. Existing Ubuntu registrations
  are moved with WSL's native move command, never unregistered or reimported.
  Other distributions and Docker-managed storage are not changed.

.PARAMETER StorageRoot
  Override the automatically selected <drive>:\wsl parent directory.

.EXAMPLE
  .\Configure-WslStorage.ps1 -WhatIf
  .\Configure-WslStorage.ps1 -StorageRoot D:\wsl
#>
[CmdletBinding(SupportsShouldProcess)]
param([string]$StorageRoot)

$ErrorActionPreference = 'Stop'
$wslExe = [IO.Path]::Combine($env:SystemRoot, 'System32\wsl.exe')

function Get-WslStorageDrives {
    foreach ($drive in [IO.DriveInfo]::GetDrives()) {
        if ($drive.DriveType -eq [IO.DriveType]::Fixed -and $drive.IsReady -and
            $drive.DriveFormat -eq 'NTFS') {
            [pscustomobject]@{
                Name = $drive.Name
                TotalSize = $drive.TotalSize
                AvailableFreeSpace = $drive.AvailableFreeSpace
            }
        }
    }
}

function Select-WslStorageRoot {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Drives)

    $selected = $Drives | Where-Object { $_.AvailableFreeSpace -gt 0 } |
        Sort-Object @{ Expression = 'TotalSize'; Descending = $true },
                    @{ Expression = 'AvailableFreeSpace'; Descending = $true },
                    @{ Expression = 'Name'; Descending = $false } |
        Select-Object -First 1
    if (-not $selected) {
        throw 'No ready fixed NTFS drive with available space was found for WSL storage.'
    }
    return [IO.Path]::Combine($selected.Name, 'wsl')
}

function Get-NormalizedWslPath {
    param([Parameter(Mandatory)][string]$Path)
    if ($Path.StartsWith('\\?\')) { $Path = $Path.Substring(4) }
    return [IO.Path]::GetFullPath($Path).TrimEnd('\')
}

function Get-UbuntuRegistration {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(
        'Software\Microsoft\Windows\CurrentVersion\Lxss')
    if (-not $key) { return $null }
    try {
        foreach ($name in $key.GetSubKeyNames()) {
            $distro = $key.OpenSubKey($name)
            if (-not $distro) { throw "Cannot read WSL registration: $name" }
            try {
                if ($distro.GetValue('DistributionName') -eq 'Ubuntu') {
                    $diskName = $distro.GetValue('VhdFileName', 'ext4.vhdx')
                    return [pscustomobject]@{
                        Id = $name
                        BasePath = [string]$distro.GetValue('BasePath')
                        Version = $distro.GetValue('Version')
                        VhdFileName = [string]$diskName
                    }
                }
            } finally {
                $distro.Dispose()
            }
        }
    } finally {
        $key.Dispose()
    }
    return $null
}

function Invoke-WslStorageCommand {
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [switch]$NewConsole
    )

    $oldUtf8 = [Environment]::GetEnvironmentVariable('WSL_UTF8', 'Process')
    $out = $null
    $err = $null
    try {
        $env:WSL_UTF8 = '1'
        $startArgs = @{
            FilePath = $wslExe
            ArgumentList = $Arguments
            Wait = $true
            PassThru = $true
            ErrorAction = 'Stop'
        }
        if (-not $NewConsole) {
            $out = [IO.Path]::GetTempFileName()
            $err = [IO.Path]::GetTempFileName()
            $startArgs['NoNewWindow'] = $true
            $startArgs['RedirectStandardOutput'] = $out
            $startArgs['RedirectStandardError'] = $err
        }
        # Installing a distro needs its own console when bootstrap has no console.
        $process = Start-Process @startArgs
        $text = ''
        if (-not $NewConsole) {
            $text = ([IO.File]::ReadAllText($out) + [IO.File]::ReadAllText($err)) -replace "`0", ''
        }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $text }
    } finally {
        [Environment]::SetEnvironmentVariable('WSL_UTF8', $oldUtf8, 'Process')
        if ($out) { [IO.File]::Delete($out) }
        if ($err) { [IO.File]::Delete($err) }
    }
}

function Assert-WslStorageCommand {
    param(
        [Parameter(Mandatory)]$Result,
        [Parameter(Mandatory)][string]$Operation
    )
    if ($Result.ExitCode -ne 0) {
        throw "$Operation failed (exit $($Result.ExitCode)). $($Result.Output)"
    }
}

function Set-UbuntuStorage {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Root)

    $rootPath = Get-NormalizedWslPath $Root
    $driveRoot = [IO.Path]::GetPathRoot($rootPath)
    $drive = @(Get-WslStorageDrives | Where-Object { $_.Name -eq $driveRoot })
    if ($drive.Count -ne 1) {
        throw "WSL storage must be on a ready fixed NTFS drive: $rootPath"
    }
    $target = [IO.Path]::Combine($rootPath, 'Ubuntu')
    $registration = Get-UbuntuRegistration
    if ($registration) {
        if ($registration.Version -ne 2 -or [string]::IsNullOrWhiteSpace($registration.BasePath)) {
            throw 'Ubuntu must have a valid WSL 2 registration before it can be moved.'
        }
        $source = Get-NormalizedWslPath $registration.BasePath
        $diskPath = [IO.Path]::Combine($source, $registration.VhdFileName)
        if (-not [IO.File]::Exists($diskPath)) {
            throw "The registered Ubuntu virtual disk was not found: $diskPath"
        }
        if ([string]::Equals($source, $target, [StringComparison]::OrdinalIgnoreCase)) {
            Write-Host "Ubuntu already uses $target" -ForegroundColor DarkGray
            return
        }
        if ($target.StartsWith($source + '\', [StringComparison]::OrdinalIgnoreCase) -or
            $source.StartsWith($target + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw 'The current and destination Ubuntu storage directories must not overlap.'
        }
        $diskSize = ([IO.FileInfo]$diskPath).Length
        if ($drive[0].AvailableFreeSpace -lt $diskSize) {
            throw "Insufficient free space on $driveRoot to move the Ubuntu virtual disk ($diskSize bytes)."
        }
    } elseif ($drive[0].AvailableFreeSpace -le 0) {
        throw "No free space is available on $driveRoot for Ubuntu."
    }
    if (Test-Path -LiteralPath $rootPath -PathType Leaf) {
        throw "A file exists where the WSL storage directory is required: $rootPath"
    }
    if (Test-Path -LiteralPath $rootPath) {
        $rootItem = Get-Item -LiteralPath $rootPath -Force
        if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "WSL storage must be a physical directory, not a reparse point: $rootPath"
        }
    }
    if (Test-Path -LiteralPath $target) {
        throw "Refusing to replace an existing Ubuntu destination: $target"
    }

    $operation = "Install Ubuntu at $target"
    if ($registration) { $operation = "Stop Ubuntu and move its virtual disk to $target" }
    if (-not $PSCmdlet.ShouldProcess('Ubuntu', $operation)) { return }

    $help = Invoke-WslStorageCommand -Arguments @('--help')
    # WSL 3 returns -1 for --help even when it prints supported options.
    if ($help.ExitCode -ne 0 -and $help.ExitCode -ne -1) {
        Assert-WslStorageCommand -Result $help -Operation 'Reading WSL capabilities'
    }
    $requiredOption = '--location'
    if ($registration) { $requiredOption = '--move' }
    if (-not $help.Output.Contains($requiredOption)) {
        throw "This WSL version does not support $requiredOption. Run wsl --update, then retry; no distro was changed."
    }
    New-Item -ItemType Directory -Path $rootPath -Force -ErrorAction Stop | Out-Null

    if ($registration) {
        $result = Invoke-WslStorageCommand -Arguments @('--terminate', 'Ubuntu')
        Assert-WslStorageCommand -Result $result -Operation 'Stopping Ubuntu for relocation'
        $result = Invoke-WslStorageCommand -Arguments @('--manage', 'Ubuntu', '--move', "`"$target`"")
        Assert-WslStorageCommand -Result $result -Operation "Moving Ubuntu to $target"
    } else {
        $lxssPath = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
        New-Item -Path $lxssPath -Force | Out-Null
        Set-ItemProperty -Path $lxssPath -Name OOBEComplete -Value 1 -Type DWord -Force
        $result = Invoke-WslStorageCommand -Arguments @(
            '--install', '-d', 'Ubuntu', '--no-launch', '--location', "`"$target`"") -NewConsole
        Assert-WslStorageCommand -Result $result -Operation "Installing Ubuntu at $target"
    }

    $updated = Get-UbuntuRegistration
    if (-not $updated -or $updated.Version -ne 2 -or
        -not [string]::Equals(
            (Get-NormalizedWslPath $updated.BasePath), $target, [StringComparison]::OrdinalIgnoreCase) -or
        -not [IO.File]::Exists([IO.Path]::Combine($target, $updated.VhdFileName))) {
        throw "WSL reported success but Ubuntu storage was not verified at $target."
    }
    if ($registration -and $updated.Id -ne $registration.Id) {
        throw 'Ubuntu registration changed unexpectedly during relocation.'
    }
    Write-Host "Ubuntu storage verified at $target" -ForegroundColor Green
}

if (-not $StorageRoot) {
    $StorageRoot = Select-WslStorageRoot -Drives @(Get-WslStorageDrives)
}
Set-UbuntuStorage -Root $StorageRoot -WhatIf:$WhatIfPreference
