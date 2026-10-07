[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = [IO.Directory]::GetParent($PSScriptRoot).FullName
$scriptPath = [IO.Path]::Combine($root, 'dotfiles\Configure-PowerShellStorage.ps1')
$originalModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
$originalOneDrive = [Environment]::GetEnvironmentVariable('OneDrive', 'Process')
& $scriptPath -ModulePathTarget Process -ModulePathOnly
$testRoot = Join-Path $env:TEMP "WindowsSetup-PowerShellStorage-$([guid]::NewGuid())"
$script:cloudPath = $null
$script:failCopy = $false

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
    param([string]$Name)
    $base = Join-Path $testRoot $Name
    $documents = Join-Path $base 'Documents'
    $local = Join-Path $base 'Local'
    New-Item -ItemType Directory -Path $documents, $local -Force | Out-Null
    return @{ DocumentsPath = $documents; LocalAppDataPath = $local; ModulePathTarget = 'Process' }
}

try {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile(
        $scriptPath, [ref]$tokens, [ref]$errors)
    Assert-True ($errors.Count -eq 0) "PowerShell parse errors: $errors"

    $fixture = New-Fixture 'ordinary'
    $source = Join-Path $fixture.DocumentsPath 'WindowsPowerShell'
    $target = Join-Path $fixture.LocalAppDataPath 'WindowsPowerShell'
    New-Item -ItemType Directory -Path (Join-Path $source 'Modules\Example') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $source 'profile.ps1') -Value 'profile'
    Set-Content -LiteralPath (Join-Path $source 'Modules\Example\Example.psm1') -Value 'module'
    [Environment]::SetEnvironmentVariable('PSModulePath', (Join-Path $source 'Modules'), 'Process')

    # Load helpers using only isolated directories and a process-scoped module path.
    . $scriptPath @fixture
    Assert-True ((Get-Item -LiteralPath $source).LinkType -eq 'Junction') 'Migration did not create a junction.'
    Assert-True ((Get-Content -LiteralPath (Join-Path $target 'profile.ps1')) -eq 'profile') 'Profile was lost.'
    Assert-True ((Get-Content -LiteralPath (Join-Path $target 'Modules\Example\Example.psm1')) -eq 'module') 'Module was lost.'
    $modulePaths = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process') -split ';'
    Assert-True ($modulePaths -contains (Join-Path $target 'Modules')) 'Local modules are missing from PSModulePath.'
    Assert-True ($modulePaths -notcontains (Join-Path $source 'Modules')) 'Redirected modules remain in PSModulePath.'
    $startupConfig = Join-Path $fixture.LocalAppDataPath 'PowerShell\powershell.config.json'
    $config = Get-Content -LiteralPath $startupConfig -Raw | ConvertFrom-Json
    Assert-True ($config.PSModulePath -eq (Join-Path $fixture.LocalAppDataPath 'PowerShell\Modules')) `
        'PowerShell 7 startup did not override the Documents module default.'
    & $scriptPath @fixture
    Assert-True ((Get-Item -LiteralPath $source).Target -contains $target) 'Repeated setup changed the junction target.'

    $nativeGetTag = ${function:Get-ReparsePointTag}
    Assert-True ((Get-ReparsePointTag $source) -eq [Convert]::ToUInt32('A0000003', 16)) 'Native tag query did not identify a junction.'
    Assert-True ((Get-ReparsePointTag $target) -eq 0) 'Ordinary directory has an unexpected tag.'
    [Environment]::SetEnvironmentVariable('OneDrive', (Join-Path $testRoot 'RenamedSyncRoot'), 'Process')
    $cloudPaths = @(
        (Join-Path $testRoot 'OneDrive\Modules'),
        (Join-Path $testRoot 'OneDrive - Example\Documents\PowerShell\Modules'),
        '%OneDrive%\CustomModules',
        (Join-Path $source 'Modules\Az.PowerBIEmbedded\2.1.0'),
        ((Join-Path $testRoot 'onedrive - Example\OtherModules') -replace '\\', '/')
    )
    $safePath = Join-Path $testRoot 'OneDriveTools\Modules'
    $customPath = Join-Path $testRoot 'Custom\Modules'
    $cleaned = Get-LocalModulePathValue -RedirectedPaths @((Join-Path $source 'Modules')) `
        -LocalPaths @((Join-Path $target 'Modules')) `
        -Candidates @(($cloudPaths + @($safePath, $customPath, $customPath.ToUpperInvariant())) -join ';')
    $cleanedPaths = $cleaned -split ';'
    Assert-True ($cleanedPaths.Count -eq 3) "Unexpected cleaned paths: $cleaned"
    Assert-True ($cleanedPaths -contains $safePath) 'A similarly named non-OneDrive directory was removed.'
    Assert-True ($cleanedPaths -contains $customPath) 'A safe custom module directory was removed.'
    Assert-Throws {
        Get-LocalModulePathValue -RedirectedPaths @($source) `
            -LocalPaths @('%OneDrive%\Modules') -Candidates @()
    } '*must not be under OneDrive*'

    $configText = '{"ExperimentalFeatures":["ExampleFeature"],"PowerShellPolicies":{"ScriptExecution":{"EnableScripts":true}},"PSModulePath":"%OneDrive%\\Modules"}'
    Set-Content -LiteralPath $startupConfig -Value $configText
    Set-PowerShellStartupModulePath -ConfigPath $startupConfig -RedirectedPaths @($source) `
        -LocalPaths @((Join-Path $fixture.LocalAppDataPath 'PowerShell\Modules'))
    $config = Get-Content -LiteralPath $startupConfig -Raw | ConvertFrom-Json
    Assert-True ($config.ExperimentalFeatures[0] -eq 'ExampleFeature') 'Startup configuration lost unrelated settings.'
    Assert-True ($config.PowerShellPolicies.ScriptExecution.EnableScripts -eq $true) 'Startup configuration lost nested policies.'
    $beforeConfig = Get-Content -LiteralPath $startupConfig -Raw
    Set-PowerShellStartupModulePath -ConfigPath $startupConfig -RedirectedPaths @($source) `
        -LocalPaths @((Join-Path $fixture.LocalAppDataPath 'PowerShell\Modules'))
    Assert-True ((Get-Content -LiteralPath $startupConfig -Raw) -eq $beforeConfig) 'Startup configuration changed on a repeated run.'
    Set-Content -LiteralPath $startupConfig -Value '{invalid'
    Assert-Throws {
        Set-PowerShellStartupModulePath -ConfigPath $startupConfig -RedirectedPaths @($source) `
            -LocalPaths @((Join-Path $fixture.LocalAppDataPath 'PowerShell\Modules'))
    } '*'
    Assert-True ((Get-Content -LiteralPath $startupConfig -Raw).Trim() -eq '{invalid') 'Invalid configuration was overwritten.'

    $policyFixture = New-Fixture 'module-policy-only'
    [Environment]::SetEnvironmentVariable('PSModulePath', ($cloudPaths -join ';'), 'Process')
    & $scriptPath @policyFixture -ModulePathOnly
    Assert-True (-not ([Environment]::GetEnvironmentVariable('PSModulePath', 'Process') -match '(?i)OneDrive|RenamedSyncRoot')) `
        'Module-only cleanup retained a OneDrive directory.'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $policyFixture.DocumentsPath 'WindowsPowerShell'))) `
        'Module-only cleanup migrated Documents.'
    [Environment]::SetEnvironmentVariable('PSModulePath', ($cloudPaths -join ';'), 'Process')
    $beforeModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Process')
    & $scriptPath @policyFixture -ModulePathOnly -WhatIf
    Assert-True ([Environment]::GetEnvironmentVariable('PSModulePath', 'Process') -eq $beforeModulePath) `
        '-WhatIf changed the process module policy.'
    & $scriptPath @policyFixture -ModulePathOnly
    foreach ($variant in 0..15) {
        $tag = [Convert]::ToUInt32('9000001A', 16) + ($variant * 4096)
        Assert-True ([WindowsSetup.PowerShellStorage.ReparsePoint]::IsCloudTag($tag)) "Cloud variant $variant was rejected."
    }
    foreach ($tagText in @('A0000003', 'A000000C', '9000001C', '80000017', '00000000')) {
        Assert-True (-not [WindowsSetup.PowerShellStorage.ReparsePoint]::IsCloudTag(
            [Convert]::ToUInt32($tagText, 16))) "Non-cloud tag $tagText was accepted."
    }

    # Real Cloud Files tags require a sync provider; mock metadata, not migration.
    function Get-Item {
        param([string]$LiteralPath, [switch]$Force)
        if ($LiteralPath -eq $script:cloudPath) {
            return [pscustomobject]@{
                FullName = $LiteralPath
                Attributes = [IO.FileAttributes]::Directory -bor [IO.FileAttributes]::ReparsePoint
                PSIsContainer = $true
                Target = @()
            }
        }
        Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath -Force:$Force
    }
    function Get-ReparsePointTag {
        param([string]$Path)
        if ($Path -eq $script:cloudPath) { return $script:cloudTag }
        & $nativeGetTag -Path $Path
    }
    function Copy-Item {
        param([string]$LiteralPath, [string]$Destination, [switch]$Recurse, [switch]$Force, [string]$ErrorAction)
        if ($script:failCopy) { throw 'Simulated cloud hydration failure.' }
        Microsoft.PowerShell.Management\Copy-Item -LiteralPath $LiteralPath -Destination $Destination `
            -Recurse:$Recurse -Force:$Force -ErrorAction Stop
    }

    foreach ($case in @('cloud', 'whatif', 'conflict', 'copy-failure', 'unknown')) {
        $fixture = New-Fixture $case
        $source = Join-Path $fixture.DocumentsPath 'WindowsPowerShell'
        $target = Join-Path $fixture.LocalAppDataPath 'WindowsPowerShell'
        New-Item -ItemType Directory -Path $source, $target -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $source 'profile.ps1') -Value 'cloud profile'
        $script:cloudPath = $source
        $script:cloudTag = [Convert]::ToUInt32('9000601A', 16)
        $junctionArgs = @{ LinkPath = $source; TargetPath = $target; Label = 'Test storage' }

        switch ($case) {
            'cloud' {
                Set-DirectoryJunction @junctionArgs
                $script:cloudPath = $null
                Assert-True ((Get-Item -LiteralPath $source).LinkType -eq 'Junction') 'Cloud migration did not create a junction.'
                Assert-True ((Get-Content -LiteralPath (Join-Path $target 'profile.ps1')) -eq 'cloud profile') 'Cloud profile was lost.'
            }
            'whatif' {
                & { $WhatIfPreference = $true; Set-DirectoryJunction @junctionArgs }
                Assert-True (Test-Path -LiteralPath (Join-Path $source 'profile.ps1')) '-WhatIf removed the source.'
                Assert-True (-not (Test-Path -LiteralPath (Join-Path $target 'profile.ps1'))) '-WhatIf copied data.'
            }
            'conflict' {
                Set-Content -LiteralPath (Join-Path $target 'profile.ps1') -Value 'local profile'
                Assert-Throws { Set-DirectoryJunction @junctionArgs } '*different content exists*'
                Assert-True ((Get-Content -LiteralPath (Join-Path $target 'profile.ps1')) -eq 'local profile') 'Conflict overwrote local data.'
                Assert-True (Test-Path -LiteralPath (Join-Path $source 'profile.ps1')) 'Conflict removed the source.'
            }
            'copy-failure' {
                $script:failCopy = $true
                Assert-Throws { Set-DirectoryJunction @junctionArgs } '*Simulated cloud hydration failure*'
                $script:failCopy = $false
                Assert-True (Test-Path -LiteralPath (Join-Path $source 'profile.ps1')) 'Failed copy removed the source.'
            }
            'unknown' {
                $script:cloudTag = [Convert]::ToUInt32('9000001C', 16)
                Assert-Throws { Set-DirectoryJunction @junctionArgs } '*unexpected target*tag 0x9000001C*'
                Assert-True (Test-Path -LiteralPath (Join-Path $source 'profile.ps1')) 'Unknown reparse point was changed.'
            }
        }
        $script:cloudPath = $null
    }

    $fixture = New-Fixture 'unexpected-junction'
    $source = Join-Path $fixture.DocumentsPath 'WindowsPowerShell'
    $target = Join-Path $fixture.LocalAppDataPath 'WindowsPowerShell'
    $other = Join-Path $fixture.LocalAppDataPath 'Other'
    New-Item -ItemType Directory -Path $target, $other -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $other 'keep.txt') -Value 'keep'
    New-Item -ItemType Junction -Path $source -Target $other | Out-Null
    Assert-Throws { Set-DirectoryJunction -LinkPath $source -TargetPath $target -Label 'Test storage' } '*unexpected target*'
    Assert-True ((Get-Item -LiteralPath $source).Target -contains $other) 'Unexpected junction was replaced.'
    Assert-True (Test-Path -LiteralPath (Join-Path $other 'keep.txt')) 'Unexpected junction target was modified.'

    Write-Host 'PowerShell storage tests passed.' -ForegroundColor Green
} finally {
    [Environment]::SetEnvironmentVariable('PSModulePath', $originalModulePath, 'Process')
    [Environment]::SetEnvironmentVariable('OneDrive', $originalOneDrive, 'Process')
    $script:cloudPath = $null
    # Remove test junctions without traversing their targets before deleting fixtures.
    if (Test-Path -LiteralPath $testRoot) {
        Get-ChildItem -LiteralPath $testRoot -Directory -Recurse -Force |
            Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } |
            ForEach-Object { [IO.Directory]::Delete($_.FullName) }
        Remove-Item -LiteralPath $testRoot -Recurse -Force
    }
}
