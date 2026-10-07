<#
.SYNOPSIS
  Keeps PowerShell profiles and current-user modules out of redirected
  Documents storage.

.DESCRIPTION
  Migrates the Windows PowerShell and PowerShell 7 directories from the
  Documents known folder into LocalAppData, then replaces the standard
  Documents paths with directory junctions.

  Existing source content is copied before the source directory is removed.
  Copy errors are terminating, so a failed migration leaves the source intact.

.PARAMETER LocalAppDataPath
  Physical parent for the local PowerShell directories. Defaults to
  %LOCALAPPDATA%.

.PARAMETER DocumentsPath
  Documents known folder containing WindowsPowerShell and PowerShell.

.PARAMETER ModulePathTarget
  Environment-variable target for PSModulePath. User is the normal persistent
  setup behavior; Process is intended for isolated verification.

.PARAMETER ModulePathOnly
  Clean the module search path without copying or enumerating Documents.
  Bootstrap uses this before command discovery, including post-reboot resume.
  The full migration also configures PowerShell 7's startup module path.

.EXAMPLE
  .\Configure-PowerShellStorage.ps1
  .\Configure-PowerShellStorage.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$LocalAppDataPath = $env:LOCALAPPDATA,
    [string]$DocumentsPath = [Environment]::GetFolderPath('MyDocuments'),

    [ValidateSet('User', 'Process')]
    [string]$ModulePathTarget = 'User',
    [switch]$ModulePathOnly
)

$ErrorActionPreference = 'Stop'

function Get-NormalizedPath {
    param([Parameter(Mandatory)][string]$Path)

    $expandedPath = [Environment]::ExpandEnvironmentVariables($Path.Trim().Trim('"')).Replace('/', '\')
    try {
        return [IO.Path]::GetFullPath($expandedPath).TrimEnd('\')
    } catch [ArgumentException], [NotSupportedException] {
        # Preserve unusual provider-qualified module paths rather than failing
        # the entire setup while comparing them with filesystem paths.
        return $expandedPath.TrimEnd('\')
    }
}

function Test-SamePath {
    param(
        [Parameter(Mandatory)][string]$Left,
        [Parameter(Mandatory)][string]$Right
    )

    return [string]::Equals(
        (Get-NormalizedPath $Left),
        (Get-NormalizedPath $Right),
        [StringComparison]::OrdinalIgnoreCase
    )
}

function Ensure-Directory {
    param([Parameter(Mandatory)][string]$Path)

    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        throw "A file exists where a directory is required: $Path"
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Container) -and
        $PSCmdlet.ShouldProcess($Path, 'Create local PowerShell directory')) {
        New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null
    }
}

function Assert-NoCopyConflict {
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestinationPath
    )

    $sourceRoot = (Get-NormalizedPath $SourcePath) + '\'
    foreach ($sourceItem in Get-ChildItem -LiteralPath $SourcePath -Recurse -Force) {
        $relativePath = $sourceItem.FullName.Substring($sourceRoot.Length)
        $destinationItemPath = Join-Path $DestinationPath $relativePath

        if ($sourceItem.PSIsContainer) {
            if (Test-Path -LiteralPath $destinationItemPath -PathType Leaf) {
                throw "Cannot migrate $($sourceItem.FullName): a file exists at $destinationItemPath"
            }
            continue
        }

        if (Test-Path -LiteralPath $destinationItemPath -PathType Container) {
            throw "Cannot migrate $($sourceItem.FullName): a directory exists at $destinationItemPath"
        }
        if (-not (Test-Path -LiteralPath $destinationItemPath -PathType Leaf)) {
            continue
        }

        $destinationItem = Get-Item -LiteralPath $destinationItemPath -Force
        $sameLength = $sourceItem.Length -eq $destinationItem.Length
        $sameHash = $sameLength -and
            ((Get-FileHash -LiteralPath $sourceItem.FullName -Algorithm SHA256).Hash -eq
             (Get-FileHash -LiteralPath $destinationItemPath -Algorithm SHA256).Hash)

        if (-not $sameHash) {
            throw "Cannot migrate $($sourceItem.FullName): different content exists at $destinationItemPath"
        }
    }
}

function Get-ReparsePointTag {
    param([Parameter(Mandatory)][string]$Path)

    if (-not ('WindowsSetup.PowerShellStorage.ReparsePoint' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace WindowsSetup.PowerShellStorage
{
    public static class ReparsePoint
    {
        [StructLayout(LayoutKind.Sequential)]
        private struct AttributeTagInfo
        {
            public uint FileAttributes;
            public uint ReparseTag;
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern SafeFileHandle CreateFile(
            string path, uint access, uint share, IntPtr security,
            uint creation, uint flags, IntPtr template);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetFileInformationByHandleEx(
            SafeFileHandle handle, int infoClass, out AttributeTagInfo info, uint size);

        public static uint GetTag(string path)
        {
            // Read the directory itself, not a junction's target.
            const uint OpenExisting = 3;
            const uint BackupSemantics = 0x02000000;
            const uint OpenReparsePoint = 0x00200000;
            using (SafeFileHandle handle = CreateFile(
                path, 0, 7, IntPtr.Zero, OpenExisting,
                BackupSemantics | OpenReparsePoint, IntPtr.Zero))
            {
                if (handle.IsInvalid)
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot open " + path);

                AttributeTagInfo info;
                if (!GetFileInformationByHandleEx(handle, 9, out info, 8))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot read reparse tag for " + path);
                return info.ReparseTag;
            }
        }

        public static bool IsCloudTag(uint tag)
        {
            // IO_REPARSE_TAG_CLOUD and CLOUD_1 through CLOUD_F.
            return (tag & ~0x0000F000U) == 0x9000001AU;
        }
    }
}
'@
    }

    return [WindowsSetup.PowerShellStorage.ReparsePoint]::GetTag($Path)
}

function Set-DirectoryJunction {
    param(
        [Parameter(Mandatory)][string]$LinkPath,
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][string]$Label
    )

    if (Test-Path -LiteralPath $LinkPath) {
        $existing = Get-Item -LiteralPath $LinkPath -Force

        if ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            $tag = Get-ReparsePointTag -Path $LinkPath
            if (-not [WindowsSetup.PowerShellStorage.ReparsePoint]::IsCloudTag($tag)) {
                $targets = @($existing.Target)
                if ($targets.Count -eq 1 -and
                    -not [string]::IsNullOrWhiteSpace([string]$targets[0]) -and
                    (Test-SamePath ([string]$targets[0]) $TargetPath)) {
                    Write-Host "$Label already points to local storage." -ForegroundColor DarkGray
                    return
                }

                throw "$LinkPath is already a reparse point with an unexpected target: $($targets -join ', ') (tag 0x$($tag.ToString('X8')))"
            }
        }

        if (-not $existing.PSIsContainer) {
            throw "A file exists where the $Label directory is required: $LinkPath"
        }

        if ($PSCmdlet.ShouldProcess($LinkPath, "Copy existing $Label content to $TargetPath")) {
            Assert-NoCopyConflict -SourcePath $LinkPath -DestinationPath $TargetPath
            $children = @(Get-ChildItem -LiteralPath $LinkPath -Force)
            foreach ($child in $children) {
                Copy-Item -LiteralPath $child.FullName -Destination $TargetPath `
                    -Recurse -Force -ErrorAction Stop
            }

            Remove-Item -LiteralPath $LinkPath -Recurse -Force -ErrorAction Stop
        } else {
            return
        }
    }

    if ($PSCmdlet.ShouldProcess($LinkPath, "Create junction to $TargetPath")) {
        New-Item -ItemType Junction -Path $LinkPath -Target $TargetPath `
            -ErrorAction Stop | Out-Null
        Write-Host "$Label redirected to $TargetPath" -ForegroundColor Green
    }
}

function Test-OneDrivePath {
    param([Parameter(Mandatory)][string]$Path)

    $normalized = Get-NormalizedPath $Path
    if ($normalized -match '(?i)(^|\\)OneDrive(?: - [^\\]+)?(\\|$)') {
        return $true
    }

    foreach ($variable in @('OneDrive', 'OneDriveConsumer', 'OneDriveCommercial')) {
        $root = [Environment]::GetEnvironmentVariable($variable)
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        $root = Get-NormalizedPath $root
        if ((Test-SamePath $normalized $root) -or
            $normalized.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Get-LocalModulePathValue {
    param(
        [Parameter(Mandatory)][string[]]$RedirectedPaths,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$LocalPaths,
        [AllowNull()][AllowEmptyCollection()][string[]]$Candidates
    )

    foreach ($localPath in $LocalPaths) {
        if (Test-OneDrivePath $localPath) {
            throw "Local PowerShell module storage must not be under OneDrive: $localPath"
        }
    }

    $cleanPaths = [System.Collections.Generic.List[string]]::new()
    foreach ($candidateSet in @($LocalPaths) + @($Candidates)) {
        foreach ($candidate in @($candidateSet -split ';')) {
            if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
            $candidate = Get-NormalizedPath $candidate
            if (Test-OneDrivePath $candidate) { continue }

            $isRedirected = $false
            foreach ($redirectedPath in $RedirectedPaths) {
                if ((Test-SamePath $candidate $redirectedPath) -or
                    $candidate.StartsWith(
                        (Get-NormalizedPath $redirectedPath) + '\',
                        [StringComparison]::OrdinalIgnoreCase)) {
                    $isRedirected = $true
                    break
                }
            }
            if ($isRedirected) { continue }

            $alreadyAdded = $false
            foreach ($existingPath in $cleanPaths) {
                if (Test-SamePath $existingPath $candidate) {
                    $alreadyAdded = $true
                    break
                }
            }
            if (-not $alreadyAdded) { $cleanPaths.Add($candidate) }
        }
    }

    return $cleanPaths -join ';'
}

function Set-LocalModulePath {
    param(
        [Parameter(Mandatory)][string[]]$RedirectedPaths,
        [Parameter(Mandatory)][string[]]$LocalPaths,
        [Parameter(Mandatory)][ValidateSet('User', 'Process')]
        [string]$Target
    )

    $candidates = @(
        [Environment]::GetEnvironmentVariable('PSModulePath', $Target)
        [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
        if ($Target -eq 'User') {
            [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
        }
    )
    $newValue = Get-LocalModulePathValue -RedirectedPaths $RedirectedPaths `
        -LocalPaths $LocalPaths -Candidates $candidates
    $currentValue = [Environment]::GetEnvironmentVariable('PSModulePath', $Target)
    if ($newValue -eq $currentValue) {
        Write-Host "PSModulePath ($Target) already uses local PowerShell storage." -ForegroundColor DarkGray
        return
    }

    if ($PSCmdlet.ShouldProcess("PSModulePath ($Target)", 'Use local PowerShell module directories')) {
        [Environment]::SetEnvironmentVariable('PSModulePath', $newValue, $Target)
        Write-Host "PSModulePath ($Target) updated." -ForegroundColor Green
    }
}

function Set-PowerShellStartupModulePath {
    param(
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string[]]$RedirectedPaths,
        [Parameter(Mandatory)][string[]]$LocalPaths
    )

    $config = [pscustomobject]@{}
    if (Test-Path -LiteralPath $ConfigPath) {
        $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $config -or $config -isnot [pscustomobject]) {
            throw "PowerShell startup configuration must contain a JSON object: $ConfigPath"
        }
    }
    $modulePathProperty = $config.PSObject.Properties['PSModulePath']
    if ($modulePathProperty -and $modulePathProperty.Value -isnot [string]) {
        throw "PSModulePath must be a string in $ConfigPath"
    }
    $candidates = @()
    if ($modulePathProperty) { $candidates += $modulePathProperty.Value }
    $newValue = Get-LocalModulePathValue -RedirectedPaths $RedirectedPaths `
        -LocalPaths $LocalPaths -Candidates $candidates
    if ($modulePathProperty -and $modulePathProperty.Value -eq $newValue) { return }

    if ($PSCmdlet.ShouldProcess($ConfigPath, 'Configure local PowerShell 7 startup module path')) {
        $config | Add-Member -MemberType NoteProperty -Name PSModulePath -Value $newValue -Force
        $config | ConvertTo-Json -Depth 100 |
            Set-Content -LiteralPath $ConfigPath -Encoding UTF8 -ErrorAction Stop
        Write-Host 'PowerShell 7 startup module path configured.' -ForegroundColor Green
    }
}

if ([string]::IsNullOrWhiteSpace($LocalAppDataPath)) {
    throw 'LocalAppDataPath could not be resolved.'
}
if ([string]::IsNullOrWhiteSpace($DocumentsPath)) {
    throw 'DocumentsPath could not be resolved.'
}

$localWinPSDir = [IO.Path]::Combine($LocalAppDataPath, 'WindowsPowerShell')
$localPwshDir = [IO.Path]::Combine($LocalAppDataPath, 'PowerShell')
$documentsWinPSDir = [IO.Path]::Combine($DocumentsPath, 'WindowsPowerShell')
$documentsPwshDir = [IO.Path]::Combine($DocumentsPath, 'PowerShell')

$redirectedModulePaths = @(
    ([IO.Path]::Combine($documentsWinPSDir, 'Modules'))
    ([IO.Path]::Combine($documentsPwshDir, 'Modules'))
)
$localModulePaths = @(
    ([IO.Path]::Combine($localWinPSDir, 'Modules'))
    ([IO.Path]::Combine($localPwshDir, 'Modules'))
)

# Clean the process before any filesystem cmdlet can trigger module discovery.
# Persistent user policy also suppresses the Windows PowerShell Documents default.
Set-LocalModulePath -RedirectedPaths $redirectedModulePaths `
    -LocalPaths $localModulePaths -Target 'Process'

if ($ModulePathTarget -eq 'User') {
    Set-LocalModulePath -RedirectedPaths $redirectedModulePaths `
        -LocalPaths $localModulePaths -Target 'User'

    # PowerShell 7 can append the machine policy again at startup.
    $machineValue = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
    $cleanMachineValue = Get-LocalModulePathValue -RedirectedPaths $redirectedModulePaths `
        -LocalPaths @() -Candidates @($machineValue)
    if ($machineValue -and $machineValue -ne $cleanMachineValue -and
        $PSCmdlet.ShouldProcess('PSModulePath (Machine)', 'Remove redirected and OneDrive module directories')) {
        [Environment]::SetEnvironmentVariable('PSModulePath', $cleanMachineValue, 'Machine')
        Write-Host 'PSModulePath (Machine) cleaned.' -ForegroundColor Green
    }
}

if ($ModulePathOnly) { return }

Ensure-Directory $localWinPSDir
Ensure-Directory $localPwshDir

Set-DirectoryJunction -LinkPath $documentsWinPSDir `
    -TargetPath $localWinPSDir -Label 'Windows PowerShell storage'
Set-DirectoryJunction -LinkPath $documentsPwshDir `
    -TargetPath $localPwshDir -Label 'PowerShell storage'

Set-PowerShellStartupModulePath -ConfigPath ([IO.Path]::Combine($localPwshDir, 'powershell.config.json')) `
    -RedirectedPaths $redirectedModulePaths -LocalPaths @($localModulePaths[1])
