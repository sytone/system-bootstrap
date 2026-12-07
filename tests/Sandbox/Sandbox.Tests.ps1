#Requires -Version 7
BeforeAll {
    . "$PSScriptRoot\SandboxTestLibrary.ps1"
    $hostAst = [Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot\Start-SandboxTest.ps1", [ref]$null, [ref]$null)
    $cliFunction = $hostAst.Find({
            param($node)
            $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Invoke-SandboxCli'
        }, $false)
    . ([scriptblock]::Create($cliFunction.Extent.Text))

    function New-TestGuestResult {
        $passes = foreach ($number in 1..2) {
            [pscustomobject]@{
                Number   = $number
                ExitCode = 0
                Phases   = @(
                    foreach ($phase in @('download', 'bootstrap', 'setup')) {
                        [pscustomobject]@{
                            Phase   = $phase
                            Summary = [pscustomobject]@{
                                SchemaVersion = 1
                                ExitCode      = 0
                                FailedSteps   = 0
                                BlockedSteps  = 0
                                Steps         = @([pscustomobject]@{ Status = 'Succeeded' })
                            }
                        }
                    }
                )
            }
        }
        [pscustomobject]@{
            SchemaVersion = 1
            RunId         = 'test-run'
            ExitCode      = 0
            Error         = $null
            Checks        = @([pscustomobject]@{ Name = 'repeat apply'; Passed = $true; Details = 'stable' })
            Passes        = @($passes)
        }
    }
}

Describe 'Sandbox isolation configuration' {
    It 'waits for CLI exit, not inherited GUI stdout or locked log files' {
        $fixture = Join-Path $TestDrive 'fake-cli.ps1'
        $pidFile = Join-Path $TestDrive 'child-pid.txt'
        $outputDirectory = $TestDrive
        $script:cli = [pscustomobject]@{ Source = (Get-Process -Id $PID).Path }
        @'
param([string]$PidFile)
$child = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 30"' -NoNewWindow -PassThru
[IO.File]::WriteAllText($PidFile, [string]$child.Id)
Write-Host 'CLI parent has finished.'
exit 0
'@ | Set-Content -LiteralPath $fixture
        try {
            $clock = [Diagnostics.Stopwatch]::StartNew()
            Invoke-SandboxCli -Arguments @('-NoProfile', '-File', $fixture, '-PidFile', $pidFile) -TimeoutSeconds 5
            $clock.Elapsed.TotalSeconds | Should -BeLessThan 10
            $childId = [int][IO.File]::ReadAllText($pidFile)
            Get-Process -Id $childId -ErrorAction Stop | Should -Not -BeNullOrEmpty
        }
        finally {
            if (Test-Path -LiteralPath $pidFile) {
                $childId = [int][IO.File]::ReadAllText($pidFile)
                if (Get-Process -Id $childId -ErrorAction SilentlyContinue) { Stop-Process -Id $childId -ErrorAction Stop }
            }
        }
    }

    It 'round-trips Windows arguments containing spaces, quotes and trailing backslashes' {
        $fixture = Join-Path $TestDrive 'native argument fixture.ps1'
        @'
param([string]$Value, [string]$OutputFile)
[IO.File]::WriteAllText($OutputFile, $Value)
'@ | Set-Content -LiteralPath $fixture
        foreach ($value in @('C:\folder with spaces\', 'embedded "quotes"', '<Configuration><HostFolder>C:\a & b</HostFolder></Configuration>')) {
            $outputFile = Join-Path $TestDrive 'argument output.txt'
            $arguments = @('-NoProfile', '-File', $fixture, '-Value', $value, '-OutputFile', $outputFile)
            $quoted = @($arguments | ForEach-Object { ConvertTo-SandboxNativeArgument $_ }) -join ' '
            $process = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $quoted -Wait -PassThru -NoNewWindow
            $process.ExitCode | Should -Be 0
            [IO.File]::ReadAllText($outputFile) | Should -BeExactly $value
        }
    }

    It 'escapes host paths and exposes only one dedicated writable mapping' {
        [xml]$xml = New-SandboxTestXml -InputPath 'C:\input & staged' -ResultsPath 'C:\results & run'
        $folders = @($xml.Configuration.MappedFolders.MappedFolder)
        $folders.Count | Should -Be 2
        $folders[0].HostFolder | Should -Be 'C:\input & staged'
        $folders[0].ReadOnly | Should -Be 'true'
        $folders[1].HostFolder | Should -Be 'C:\results & run'
        @($folders | Where-Object ReadOnly -EQ 'false').Count | Should -Be 1
        $xml.Configuration.ClipboardRedirection | Should -Be 'Disable'
    }

    It 'prepares a local snapshot without copying private configuration, history or AI assets' {
        $scripts = Join-Path $TestDrive 'scripts'
        $bootstrap = Join-Path $TestDrive 'bootstrap'
        $results = Join-Path $TestDrive 'results'
        $null = New-Item -ItemType Directory -Path "$scripts\powershell\CoreFunctions", "$scripts\.git",
        "$scripts\.github\skills", "$bootstrap\.git" -Force
        foreach ($name in @('defaultprofile.ps1', 'localprofile.ps1')) {
            '# profile fixture' | Set-Content -LiteralPath "$scripts\powershell\$name"
        }
        foreach ($name in @('Add-ComplexAlias.ps1', 'Add-Function.ps1', 'Set-RelativeLocation.ps1',
                'Show-SystemInfo.ps1', 'Update-Profile.ps1', 'Update-System.ps1')) {
            '# helper fixture' | Set-Content -LiteralPath "$scripts\powershell\CoreFunctions\$name"
        }
        foreach ($name in @('Get-BootstrapAndRun.ps1', 'Start-SystemBootstrap.ps1', 'Start-SystemSetup.ps1',
                'CommonLibrary.ps1', 'SetupLibrary.ps1', 'BundleLibrary.ps1', 'basesystem.dsc.yaml')) {
            '# bootstrap fixture' | Set-Content -LiteralPath "$bootstrap\$name"
        }
        'PRIVATE CONFIG MUST NOT BE STAGED' | Set-Content -LiteralPath "$scripts\systemconfiguration.json"
        'PRIVATE CONFIG MUST NOT BE STAGED' | Set-Content -LiteralPath "$bootstrap\systemconfiguration.json"
        & (Get-Process -Id $PID).Path -NoProfile -File "$PSScriptRoot\Start-SandboxTest.ps1" `
            -ScriptsRoot $scripts -BootstrapRoot $bootstrap -ResultsRoot $results -PrepareOnly | Out-Null
        $LASTEXITCODE | Should -Be 0
        $run = Get-ChildItem -LiteralPath $results -Directory
        $configuration = Get-Content -LiteralPath "$($run.FullName)\input\systemconfiguration.json" -Raw
        $configuration | Should -Not -Match 'PRIVATE CONFIG'
        Test-Path -LiteralPath "$($run.FullName)\input\Scripts\.git" | Should -BeFalse
        Test-Path -LiteralPath "$($run.FullName)\input\Scripts\.github" | Should -BeFalse
        Test-Path -LiteralPath "$($run.FullName)\input\Scripts\systemconfiguration.json" | Should -BeFalse
        $manifest = Get-Content -LiteralPath "$($run.FullName)\input\sandbox-test.json" -Raw | ConvertFrom-Json
        $file = $manifest.Files | Where-Object Path -EQ 'Scripts\powershell\defaultprofile.ps1'
        $file.Sha256 | Should -Be (Get-FileHash -LiteralPath "$scripts\powershell\defaultprofile.ps1").Hash
    }
}

Describe 'Sandbox completion validation' {
    It 'renders a host failure and escapes diagnostic text even when the guest exited zero' {
        $path = Join-Path $TestDrive 'report.html'
        Write-SandboxTestReport -Result (New-TestGuestResult) -Path $path -HostError '<source changed>' -HostValidated
        $html = [IO.File]::ReadAllText($path)
        $html | Should -Match 'setup test: FAILED'
        $html | Should -Match '&lt;source changed&gt;'
        $html | Should -Not -Match '<source changed>'
        $html | Should -Match 'host-result.json'
    }

    It 'accepts all successful phases across both completed passes' {
        Test-SandboxGuestResult -Result (New-TestGuestResult) -RunId 'test-run' -SetupPasses 2 | Should -BeTrue
    }

    It 'rejects a result from another guest' {
        { Test-SandboxGuestResult -Result (New-TestGuestResult) -RunId 'wrong-run' -SetupPasses 2 } |
            Should -Throw '*another run*'
    }

    It 'rejects a zero exit code with missing setup evidence' {
        $result = New-TestGuestResult
        $result.Passes[1].Phases = @($result.Passes[1].Phases | Where-Object Phase -NE 'setup')
        { Test-SandboxGuestResult -Result $result -RunId 'test-run' -SetupPasses 2 } | Should -Throw '*setup summary*'
    }

    It 'rejects blocked or failed steps even if the aggregate exit says success' {
        $result = New-TestGuestResult
        $result.Passes[0].Phases[2].Summary.Steps[0].Status = 'Blocked'
        { Test-SandboxGuestResult -Result $result -RunId 'test-run' -SetupPasses 2 } | Should -Throw '*unsuccessful*'
    }

    It 'rejects a missing or nonboolean assertion instead of treating a string as success' {
        $result = New-TestGuestResult
        $result.Checks[0].Passed = 'false'
        { Test-SandboxGuestResult -Result $result -RunId 'test-run' -SetupPasses 2 } | Should -Throw '*assertion failed*'
    }
}

Describe 'Guest-only safety guard' {
    It 'refuses execution on the host before any provisioning' {
        & (Get-Process -Id $PID).Path -NoProfile -File "$PSScriptRoot\Invoke-SandboxValidation.ps1" 2>&1 |
            Out-String | Should -Match 'Guest validation may run only'
        $LASTEXITCODE | Should -Not -Be 0
    }

    It 'refuses to load the profile smoke test on the host' {
        & (Get-Process -Id $PID).Path -NoProfile -File "$PSScriptRoot\Test-SandboxProfile.ps1" 2>&1 |
            Out-String | Should -Match 'Profile smoke test may run only'
        $LASTEXITCODE | Should -Not -Be 0
    }
}
