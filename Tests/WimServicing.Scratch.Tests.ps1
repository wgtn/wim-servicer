$repoRoot = Split-Path -Parent $PSScriptRoot

Describe 'DISM scratch directory' {
    BeforeEach {
        Import-Module (Join-Path $repoRoot 'Modules\WimServicing.psm1') -Force
    }

    It 'defaults to Scratch beside the script' {
        $actual = & (Get-Module WimServicing) { $script:DismScratchDir }
        $actual | Should Be (Join-Path $repoRoot 'Scratch')
    }

    It 'passes a custom path to the image cmdlet' {
        $expected = Join-Path (Get-Item TestDrive:\).FullName 'scratch with spaces'
        Set-DismScratchDirectory -Path $expected | Out-Null
        Mock Initialize-DismScratchDirectory -ModuleName WimServicing {}
        Mock Get-WindowsImage -ModuleName WimServicing {
            [pscustomobject]@{ ImageIndex = 1; ImageName = 'Test image' }
        }

        Get-WimIndexes -WimPath 'C:\example.wim' | Out-Null
        Assert-MockCalled Get-WindowsImage -ModuleName WimServicing -Times 1 -Exactly -ParameterFilter {
            $ScratchDirectory -eq $expected
        }
    }

    It 'passes a quoted custom path to the DISM executable' {
        $expected = Join-Path (Get-Item TestDrive:\).FullName 'scratch with spaces'
        Set-DismScratchDirectory -Path $expected | Out-Null
        Mock Initialize-DismExe -ModuleName WimServicing { $script:DismExe = 'C:\dism.exe' }
        Mock Start-Process -ModuleName WimServicing {
            $process = [pscustomobject]@{ HasExited = $true; ExitCode = 0 }
            $process | Add-Member ScriptMethod WaitForExit {}
            $process | Add-Member ScriptMethod Refresh {}
            $process
        }

        Invoke-DismAddPackage -MountDir 'C:\mount' -PackagePath 'C:\update.msu' -LogCallback { param($message, $level) }
        Assert-MockCalled Start-Process -ModuleName WimServicing -Times 1 -Exactly -ParameterFilter {
            $ArgumentList -contains "/ScratchDir:`"$expected`""
        }
    }

    It 'rejects non-filesystem scratch paths' {
        { Set-DismScratchDirectory -Path 'Env:\TEMP' } | Should Throw
    }
}

Describe 'ScratchDirectory script parameter' {
    It 'resolves a relative override and does not create it during a dry run' {
        $testRoot = (Get-Item TestDrive:\).FullName
        Copy-Item (Join-Path $repoRoot 'Invoke-WindowsImageServicing.ps1') $testRoot
        Copy-Item (Join-Path $repoRoot 'Modules') $testRoot -Recurse
        $config = Get-Content (Join-Path $repoRoot 'sample-config.json') -Raw | ConvertFrom-Json
        $config.settings.logsRoot = 'Logs'
        $config.settings.artifactsRoot = 'Artifacts'
        $config.settings.mountRoot = 'Mount'
        foreach ($family in $config.osFamilies) { $family.enabled = $false }
        $configPath = Join-Path $testRoot 'config.json'
        $config | ConvertTo-Json -Depth 10 | Set-Content $configPath

        Push-Location $testRoot
        try {
            & (Join-Path $testRoot 'Invoke-WindowsImageServicing.ps1') -ConfigPath $configPath -ScratchDirectory '.\scratch with spaces' -DryRun
        } finally {
            Pop-Location
        }

        $expected = Join-Path $testRoot 'scratch with spaces'
        Test-Path -LiteralPath $expected | Should Be $false
        $log = Get-Content (Get-ChildItem (Join-Path $testRoot 'Logs') -Filter '*.log' | Select-Object -First 1).FullName -Raw
        $log.Contains("DISM scratch directory: $expected") | Should Be $true
    }
}
