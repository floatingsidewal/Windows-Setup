[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$originalModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
$env:PSModulePath = [IO.Path]::Combine($PSHOME, 'Modules') + ';' +
    [IO.Path]::Combine($env:ProgramFiles, 'WindowsPowerShell\Modules')
$root = [IO.Directory]::GetParent($PSScriptRoot).FullName
$scriptPath = Join-Path $root 'dotfiles\Configure-WslStorage.ps1'
$testRoot = Join-Path $env:TEMP "WindowsSetup-WslStorage-$([guid]::NewGuid())"
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    $scriptPath, [ref]$tokens, [ref]$errors)
if ($errors.Count -ne 0) { throw "WSL storage parse errors: $errors" }

foreach ($functionAst in $ast.FindAll({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
}, $true)) {
    . ([scriptblock]::Create($functionAst.Extent.Text))
}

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

function New-Fixture {
    param([string]$Name, [switch]$NoDistro)
    $base = Join-Path $testRoot $Name
    $storage = Join-Path $base 'wsl'
    $source = Join-Path $base 'oldUbuntu'
    New-Item -ItemType Directory -Path $source -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $source 'ext4.vhdx'), 'fake disk content')
    $script:registration = $null
    if (-not $NoDistro) {
        $script:registration = [pscustomobject]@{
            Id = 'test-distro-id'; BasePath = $source; Version = 2; VhdFileName = 'ext4.vhdx'
        }
    }
    $script:drives = @([pscustomobject]@{
        Name = [IO.Path]::GetPathRoot($storage); TotalSize = 100GB; AvailableFreeSpace = 80GB
    })
    $script:commands = [Collections.Generic.List[string]]::new()
    $script:failOperation = $null
    $script:wrongRegistration = $false
    $script:helpOptions = '--location --move'
    return @{ Root = $storage; Source = $source; Destination = (Join-Path $storage 'Ubuntu') }
}

function Get-WslStorageDrives { return $script:drives }
function Get-UbuntuRegistration { return $script:registration }

function Invoke-WslStorageCommand {
    param([string[]]$Arguments, [switch]$NewConsole)
    $script:commands.Add(($Arguments -join ' '))
    if ($Arguments[0] -eq '--help') {
        return [pscustomobject]@{ ExitCode = -1; Output = $script:helpOptions }
    }
    if ($Arguments[0] -eq $script:failOperation) {
        return [pscustomobject]@{ ExitCode = 17; Output = 'Simulated WSL command failure' }
    }
    if ($Arguments[0] -eq '--manage' -and -not $script:wrongRegistration) {
        $destination = $Arguments[3].Trim('"')
        [void][IO.Directory]::CreateDirectory($destination)
        [IO.File]::Move(
            [IO.Path]::Combine($script:registration.BasePath, 'ext4.vhdx'),
            [IO.Path]::Combine($destination, 'ext4.vhdx'))
        $script:registration.BasePath = $destination
    }
    if ($Arguments[0] -eq '--install') {
        Assert-True ([bool]$NewConsole) 'Installation did not request a fresh console.'
        Assert-True ($Arguments -contains '--no-launch') 'Installation launched Ubuntu OOBE.'
        $destination = $Arguments[5].Trim('"')
        [void][IO.Directory]::CreateDirectory($destination)
        [IO.File]::WriteAllText([IO.Path]::Combine($destination, 'ext4.vhdx'), 'new disk')
        $script:registration = [pscustomobject]@{
            Id = 'new-distro-id'; BasePath = $destination; Version = 2; VhdFileName = 'ext4.vhdx'
        }
    }
    return [pscustomobject]@{ ExitCode = 0; Output = '' }
}

# Mock only Ubuntu OOBE registry changes; retain real fixture directory creation.
function New-Item {
    param([string]$Path, [string]$ItemType, [switch]$Force, [string]$ErrorAction)
    if ($Path -eq 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss') { return }
    Microsoft.PowerShell.Management\New-Item -Path $Path -ItemType $ItemType -Force:$Force -ErrorAction Stop
}
function Set-ItemProperty {
    param([string]$Path, [string]$Name, [object]$Value, [string]$Type, [switch]$Force)
    if ($Path -ne 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -or $Name -ne 'OOBEComplete') {
        throw 'Unexpected registry write in WSL storage test.'
    }
}

try {
    $choices = @(
        [pscustomobject]@{ Name = 'C:\'; TotalSize = 1TB; AvailableFreeSpace = 900GB },
        [pscustomobject]@{ Name = 'D:\'; TotalSize = 8TB; AvailableFreeSpace = 100GB },
        [pscustomobject]@{ Name = 'E:\'; TotalSize = 10TB; AvailableFreeSpace = 0 }
    )
    Assert-True ((Select-WslStorageRoot $choices) -eq 'D:\wsl') 'Selection did not choose greatest capacity among non-full drives.'
    $choices[0].TotalSize = 8TB
    Assert-True ((Select-WslStorageRoot $choices) -eq 'C:\wsl') 'Equal capacity did not prefer greater available space.'
    Assert-Throws { Select-WslStorageRoot -Drives @() } '*No ready fixed NTFS drive*'

    $fixture = New-Fixture 'move'
    Set-UbuntuStorage -Root $fixture.Root
    Assert-True ($script:registration.BasePath -eq $fixture.Destination) 'Relocation did not update the registered path.'
    Assert-True ($script:registration.Id -eq 'test-distro-id') 'Relocation lost distro identity.'
    Assert-True (-not [IO.File]::Exists((Join-Path $fixture.Source 'ext4.vhdx'))) 'Relocation left the disk at its old location.'
    Assert-True ($script:commands[1] -eq '--terminate Ubuntu') 'Relocation did not stop only Ubuntu.'
    Assert-True ($script:commands[2] -like '--manage Ubuntu --move *') 'Relocation did not use the native move command.'
    $beforeCommands = $script:commands.Count
    Set-UbuntuStorage -Root $fixture.Root
    Assert-True ($script:commands.Count -eq $beforeCommands) 'Repeated setup moved an already-correct distro.'

    $fixture = New-Fixture 'install' -NoDistro
    Set-UbuntuStorage -Root $fixture.Root
    Assert-True ($script:registration.BasePath -eq $fixture.Destination) 'Fresh installation did not use selected storage.'
    Assert-True ($script:commands[1] -like '--install -d Ubuntu --no-launch --location *') 'Fresh installation omitted --location.'

    $fixture = New-Fixture 'whatif'
    Set-UbuntuStorage -Root $fixture.Root -WhatIf
    Assert-True ($script:commands.Count -eq 0) '-WhatIf invoked WSL.'
    Assert-True (-not [IO.Directory]::Exists($fixture.Root)) '-WhatIf created storage.'
    Assert-True ($script:registration.BasePath -eq $fixture.Source) '-WhatIf moved the registered path.'

    $fixture = New-Fixture 'occupied'
    New-Item -ItemType Directory -Path $fixture.Destination -Force | Out-Null
    Assert-Throws { Set-UbuntuStorage -Root $fixture.Root } '*Refusing to replace*'
    Assert-True ($script:commands.Count -eq 0) 'Occupied destination stopped or moved Ubuntu.'

    $fixture = New-Fixture 'no-space'
    $script:drives[0].AvailableFreeSpace = 1
    Assert-Throws { Set-UbuntuStorage -Root $fixture.Root } '*Insufficient free space*'
    Assert-True ($script:commands.Count -eq 0) 'Low free space stopped or moved Ubuntu.'

    $fixture = New-Fixture 'unsupported'
    $script:helpOptions = '--install'
    Assert-Throws { Set-UbuntuStorage -Root $fixture.Root } '*does not support --move*'
    Assert-True ($script:commands.Count -eq 1) 'Unsupported WSL changed the distro.'

    $fixture = New-Fixture 'failed-move'
    $script:failOperation = '--manage'
    Assert-Throws { Set-UbuntuStorage -Root $fixture.Root } '*Moving Ubuntu*exit 17*'
    Assert-True ($script:registration.BasePath -eq $fixture.Source) 'Failed relocation changed the registration.'
    Assert-True ([IO.File]::Exists((Join-Path $fixture.Source 'ext4.vhdx'))) 'Failed relocation deleted the original disk.'

    $fixture = New-Fixture 'failed-stop'
    $script:failOperation = '--terminate'
    Assert-Throws { Set-UbuntuStorage -Root $fixture.Root } '*Stopping Ubuntu*exit 17*'
    Assert-True ($script:commands.Count -eq 2) 'Failed termination still attempted a move.'

    $fixture = New-Fixture 'failed-install' -NoDistro
    $script:failOperation = '--install'
    Assert-Throws { Set-UbuntuStorage -Root $fixture.Root } '*Installing Ubuntu*exit 17*'
    Assert-True ($null -eq $script:registration) 'Failed installation produced a success-shaped registration.'

    $fixture = New-Fixture 'bad-verification'
    $script:wrongRegistration = $true
    Assert-Throws { Set-UbuntuStorage -Root $fixture.Root } '*storage was not verified*'

    $bootstrap = Get-Content -LiteralPath (Join-Path $root 'bootstrap.ps1') -Raw
    Assert-True ($bootstrap.IndexOf('& $wslStorageScript @wslStorageArgs') -ge 0 -and
        $bootstrap.IndexOf('& $wslStorageScript @wslStorageArgs') -lt
        $bootstrap.LastIndexOf('Invoke-WinGetConfig -Path $nativePostFile')) 'Bootstrap installs Docker before configuring WSL storage.'
    Write-Host 'WSL storage tests passed.' -ForegroundColor Green
} finally {
    if (Test-Path -LiteralPath $testRoot) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
    [Environment]::SetEnvironmentVariable('PSModulePath', $originalModulePath, 'Process')
}
