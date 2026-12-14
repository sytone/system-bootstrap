Describe 'Bootstrap reliability regressions' {
    BeforeAll {
        $script:testDriveBase = $TestDrive
        $script:repo = Split-Path $PSScriptRoot -Parent
        . "$repo\CommonLibrary.ps1"
        . "$repo\SetupLibrary.ps1"
        . "$repo\BundleLibrary.ps1"
        # Import only function definitions from the launcher, never its executable body.
        $tokens = $null
        $parseErrors = $null
        $script:launcherAst = [Management.Automation.Language.Parser]::ParseFile("$repo\Get-BootstrapAndRun.ps1", [ref]$tokens, [ref]$parseErrors)
        foreach ($function in $launcherAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
            . ([scriptblock]::Create($function.Extent.Text))
        }
        $script:bootstrapAst = [Management.Automation.Language.Parser]::ParseFile("$repo\Start-SystemBootstrap.ps1", [ref]$tokens, [ref]$parseErrors)
        foreach ($function in $bootstrapAst.FindAll({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
            . ([scriptblock]::Create($function.Extent.Text))
        }
        $script:savedEnvironment = @{}
        $script:savedStepEnvironment = @{}
        foreach ($item in Get-ChildItem Env:SYSTEM_STEP_*) {
            $savedStepEnvironment[$item.Name] = $item.Value
        }
        $script:flagNames = @('SYSTEM_GIT_ENABLED', 'SYSTEM_GIT_REPO', 'SYSTEM_SKIP_WINGET_DSC', 'SYSTEM_AUTO_RUN_SETUP',
            'SYSTEM_SKIP_DESKTOP_SHORTCUT_CREATION', 'SYSTEM_USE_LOCAL_PSGALLERY', 'SYSTEM_LOCAL_TEST', 'SYSTEM_SCRIPTS_ROOT',
            'SIMPLESETTINGS_CONFIG_FILE', 'SCRIPTS', 'OneDriveConsumer', 'OneDriveCommercial', 'USERDOMAIN', 'USERDOMAIN_ROAMINGPROFILE')
        foreach ($name in $flagNames) {
            $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name)
        }
        function New-TestConfiguration {
            param([hashtable]$Settings = @{})
            $root = Join-Path $TestDrive 'scripts'
            $null = New-Item -ItemType Directory -Path "$root\powershell" -Force
            Set-Content -LiteralPath "$root\powershell\defaultprofile.ps1" -Value '# test loader only'
            $Settings.ToolsPath = Join-Path $TestDrive 'tools'
            $path = Join-Path $TestDrive 'configuration.json'
            @{ SystemSetup = $Settings } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $path
            Get-BootstrapConfiguration -ConfigurationPath $path -ScriptsRoot $root -DomainOverride 'TESTDOMAIN'
        }
        function Get-TestBootstrapStep {
            param([string]$Id, [string]$ScriptName = 'Start-SystemBootstrap.ps1')
            $tokens = $null
            $errors = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $repo $ScriptName), [ref]$tokens, [ref]$errors)
            foreach ($table in $ast.FindAll({ param($node) $node -is [Management.Automation.Language.HashtableAst] }, $true)) {
                $idPair = @($table.KeyValuePairs | Where-Object { $_.Item1.Extent.Text -eq 'id' })
                if ($idPair.Count -and $idPair[0].Item2.Extent.Text.Trim("'") -eq $Id) {
                    $scriptPair = @($table.KeyValuePairs | Where-Object { $_.Item1.Extent.Text -eq 'script' })[0]
                    $expression = $scriptPair.Item2.Find({ param($node) $node -is [Management.Automation.Language.ScriptBlockExpressionAst] }, $false)
                    return (New-BootstrapStep $Id $Id $expression.ScriptBlock.GetScriptBlock())
                }
            }
            $command = $ast.Find({
                    param($node)
                    $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'New-BootstrapStep' -and
                    $node.CommandElements[1].Extent.Text.Trim("'") -eq $Id
                }, $true)
            if ($command) {
                $expression = $command.Find({ param($node) $node -is [Management.Automation.Language.ScriptBlockExpressionAst] }, $true)
                return (New-BootstrapStep $Id $Id $expression.ScriptBlock.GetScriptBlock())
            }
            throw "Test step not found: $Id"
        }
        function Get-TestBootstrapWorkflow {
            # Evaluate only step-definition assignments, never the entry point's
            # validation, locks, execution policy checks or provisioning body.
            $assignments = $bootstrapAst.FindAll({
                    param($node)
                    $node -is [Management.Automation.Language.AssignmentStatementAst] -and
                    $node.Left.Extent.Text -in @('$steps', '$updateScoopStep', '$getScoopConfigurationStep', '$getScoopStatusStep')
                }, $false) | Sort-Object { $_.Extent.StartOffset }
            . ([scriptblock]::Create(($assignments.Extent.Text -join "`n")))
            return $steps
        }
    }

    BeforeEach {
        $TestDrive = Join-Path $script:testDriveBase ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $TestDrive
        foreach ($name in $flagNames) {
            [Environment]::SetEnvironmentVariable($name, $null, 'Process')
        }
        $env:SYSTEM_SKIP_WINGET_DSC = 'TRUE'
        $env:USERDOMAIN = 'TESTDOMAIN'
    }

    AfterAll {
        foreach ($name in $flagNames) {
            [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process')
        }
        Get-ChildItem Env:SYSTEM_STEP_* | ForEach-Object { Remove-Item -LiteralPath $_.PSPath }
        foreach ($name in $savedStepEnvironment.Keys) {
            [Environment]::SetEnvironmentVariable($name, $savedStepEnvironment[$name], 'Process')
        }
    }

    Describe 'Boolean parsing and validation before mutation' {
        It 'parses true <Value>' -ForEach @(@{Value = $true }, @{Value = 1 }, @{Value = '1' }, @{Value = 'YES' }, @{Value = ' y ' }, @{Value = 'true' }) {
            Test-ValueIsTrue $Value | Should -BeTrue
        }
        It 'parses false <Value>' -ForEach @(@{Value = $false }, @{Value = 0 }, @{Value = '0' }, @{Value = 'FALSE' }, @{Value = 'NO' }, @{Value = $null }, @{Value = '' }) {
            Test-ValueIsTrue $Value | Should -BeFalse
        }
        It 'rejects ambiguous Boolean values' { { Test-ValueIsTrue 'enabled' } | Should -Throw '*Invalid Boolean*' }
        It 'does not persist defaults when the library is imported' {
            Mock Set-EnvironmentVariable { throw 'Unexpected persistence' }
            . "$repo\CommonLibrary.ps1"
            Should -Invoke Set-EnvironmentVariable -Times 0
        }
        It 'rejects invalid JSON without touching profiles or running commands' {
            Mock Set-BootstrapProfile { throw 'Unexpected profile write' }
            Mock Invoke-CheckedCommand { throw 'Unexpected native invocation' }
            $path = Join-Path $TestDrive 'broken.json'
            Set-Content $path '{'
            { Get-BootstrapConfiguration -ConfigurationPath $path -ScriptsRoot $TestDrive } | Should -Throw
            Should -Invoke Set-BootstrapProfile -Times 0
            Should -Invoke Invoke-CheckedCommand -Times 0
        }
        It 'requires an existing configuration even for a future git clone' {
            $env:SYSTEM_GIT_ENABLED = 'TRUE'
            $env:SYSTEM_GIT_REPO = 'https://example.invalid/scripts.git'
            { Get-BootstrapConfiguration -ConfigurationPath "$TestDrive\missing.json" -ScriptsRoot "$TestDrive\future" } | Should -Throw '*Configuration file not found*'
        }
        It 'treats FALSE as disabled git, not a truthy string' {
            $env:SYSTEM_GIT_ENABLED = 'FALSE'
        (New-TestConfiguration).Flags.SYSTEM_GIT_ENABLED | Should -BeFalse
        }
        It 'normalizes paths without evaluating PowerShell' {
            $env:SYSTEM_SCRIPTS_ROOT = $TestDrive
            Resolve-BootstrapPath '$env:SYSTEM_SCRIPTS_ROOT\folder\..\scripts' | Should -Be "$TestDrive\scripts"
            { Resolve-BootstrapPath 'relative\scripts' } | Should -Throw '*absolute*'
            { Resolve-BootstrapPath 'C:\' } | Should -Throw '*root*'
            { Resolve-BootstrapPath '$(Remove-Item C:\anything)' } | Should -Throw
        }
        It 'expands configuration references against the explicit root without changing the environment' {
            $config = New-TestConfiguration @{ localPSGalleryRepoPath = '$env:SYSTEM_SCRIPTS_ROOT\gallery' }
            $config.Paths.localPSGalleryRepoPath | Should -Be "$($config.Root)\gallery"
            $env:SYSTEM_SCRIPTS_ROOT | Should -BeNullOrEmpty
        }
        It 'rejects a scripts root without a loader before any bootstrap work' {
            $path = Join-Path $TestDrive 'config.json'
            Set-Content $path '{"SystemSetup":{}}'
            { Get-BootstrapConfiguration -ConfigurationPath $path -ScriptsRoot $TestDrive } | Should -Throw '*defaultprofile.ps1*'
        }
        It 'normalizes padded DWORD strings for verification without writing registry values' {
            $config = New-TestConfiguration @{
                registryChanges = @(@{
                        RegistryKeyPath   = 'HKCU:\Test'
                        RegistryItemName  = 'Test'
                        RegistryItemType  = 'DWORD'
                        RegistryItemValue = '00000001'
                    })
            }
            $config.Settings.registryChanges[0].RegistryItemValue | Should -Be 1
            $config.Settings.registryChanges[0].RegistryItemValue | Should -BeOfType ([int])
        }
        It 'validates every package list and bucket even if not selected' {
            { New-TestConfiguration @{ OtherMachineScoopApps = @('git --global'); DefaultScoopBuckets = @(@('extras', '')) } } | Should -Throw '*identifier*'
            { New-TestConfiguration @{ DefaultScoopBuckets = , @('extra', '') } } | Should -Throw '*extras*'
            { New-TestConfiguration @{ DefaultScoopApps = 'git' } } | Should -Throw '*array*'
        }
        It 'rejects invalid explicitly supplied WinGet sources <Value>' -ForEach @(
            @{ Value = $null }, @{ Value = '' }, @{ Value = '   ' },
            @{ Value = $true }, @{ Value = 1 }, @{ Value = @('winget') },
            @{ Value = @{ Name = 'winget' } }
        ) {
            { New-TestConfiguration @{ WinGetSource = $Value } } | Should -Throw '*WinGetSource must be a nonempty string*'
        }
        It 'reports an explicit WinGet source in read-only preflight' {
            Mock Invoke-CheckedCommand { throw 'Preflight must not query sources' }
            $config = New-TestConfiguration @{ WinGetSource = 'winget' }
            $config.Settings.WinGetSource | Should -BeExactly winget
            $plan = Get-BootstrapPlan $config Download
            $plan.WinGetSource | Should -BeExactly winget
            $plan.ReadOnly | Should -BeTrue
            Should -Invoke Invoke-CheckedCommand -Times 0
        }
        It 'defaults an omitted WinGet source to all-sources behavior' {
            $config = New-TestConfiguration
            $config.Settings.PSObject.Properties.Name | Should -Not -Contain WinGetSource
            (Get-BootstrapPlan $config Download).WinGetSource | Should -BeNullOrEmpty
        }
        It 'deduplicates selected lists by exact case-insensitive package identity' {
            $settings = @{
                DefaultScoopApps     = @('git', 'extras/7zip')
                TESTDOMAINScoopApps  = @('GIT', '7zip')
                DefaultWinGetApps    = @('Microsoft.PowerToys')
                TESTDOMAINWinGetApps = @('microsoft.powertoys')
            }
            $config = New-TestConfiguration $settings
            @($config.ScoopApps).Count | Should -Be 3
            @($config.WinGetApps).Count | Should -Be 1
            { Get-UniquePackage @('extras/foo', 'other/foo') Scoop } | Should -Throw '*Conflicting*'
        }
        It 'reports preflight prerequisites without querying inventory or writing state' {
            Mock Invoke-CheckedCommand { throw 'Preflight must not invoke native commands' }
            Mock New-BootstrapLogDirectory { throw 'Preflight must not write logs' }
            Mock Enter-BootstrapLock { throw 'Preflight must not acquire/write a lock' }
            $config = New-TestConfiguration
            $plan = Get-BootstrapPlan $config Download
            $plan.ReadOnly | Should -BeTrue
            $plan.InventoryAssessed | Should -BeFalse
            $plan.Ready | Should -BeTrue
            Should -Invoke Invoke-CheckedCommand -Times 0
            Should -Invoke New-BootstrapLogDirectory -Times 0
            Should -Invoke Enter-BootstrapLock -Times 0
        }
        It 'rejects a missing Scoop prerequisite for setup and elevated bootstrap' {
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'scoop' }
            Mock Test-BootstrapAdministrator { $true }
            $config = New-TestConfiguration
            $bootstrap = Get-BootstrapPlan $config Bootstrap
            $bootstrap.Ready | Should -BeFalse
            $bootstrap.Errors | Should -Contain 'Install Scoop from an unelevated process first; the bootstrap does not override Scoop administrative-install safeguards.'
            $setup = Get-BootstrapPlan $config Setup
            $setup.Ready | Should -BeFalse
            $setup.Errors | Should -Contain 'Missing prerequisite: scoop'
        }
        It 'fails unattended administrative preflight rather than prompting' {
            Mock Test-BootstrapAdministrator { $false }
            $config = New-TestConfiguration @{ windowsFeatures = @('TestFeature') }
            $config.NonInteractive = $true
            $plan = Get-BootstrapPlan $config Setup
            $plan.Ready | Should -BeFalse
            $plan.Errors -join ';' | Should -BeLike '*already elevated*'
        }
    }

    Describe 'Typed results, exit codes and JSON logs' {
        It 'retains large diagnostics and executes subsequent steps without environment variables' {
            $step = New-BootstrapStep 'large_diagnostics' 'Large diagnostics' {
                New-StepResult -Details ('x' * 100000)
            }
            $later = New-BootstrapStep 'later' 'Later step' { New-StepResult -Message 'continued' }
            $result = Start-StepExecution @($step, $later) -LogDirectory $TestDrive
            $result.ExitCode | Should -Be 0
            $result.Steps[1].Message | Should -Be 'continued'
            (Get-Content "$TestDrive\001-large_diagnostics.json" -Raw | ConvertFrom-Json).Details.Length | Should -Be 100000
            [Environment]::GetEnvironmentVariable('SYSTEM_STEP_LARGE_DIAGNOSTICS', 'Process') | Should -BeNullOrEmpty
        }
        It 'does not interpret incidental command output as the step result' {
            $step = New-BootstrapStep 'noise' 'Noise' {
                'misleading output'
                123
                New-StepResult -Message 'done' -Details @{ test = 1 }
            }
            $outcome = Start-StepExecution @($step) -LogDirectory $TestDrive
            $outcome.ExitCode | Should -Be 0
            $outcome.Steps[0].Output.Count | Should -Be 2
        (Get-Content "$TestDrive\summary.json" -Raw | ConvertFrom-Json).Steps[0].Status | Should -Be 'Succeeded'
        }
        It 'catches exceptions and distinguishes blocked steps from failures' {
            $steps = @((New-BootstrapStep 'fail' 'Fail' { throw 'expected failure' }), (New-BootstrapStep 'blocked' 'Blocked' { throw 'must not execute' }))
            $result = Start-StepExecution $steps -LogDirectory $TestDrive
            $result.ExitCode | Should -Be 1
            $result.FailedSteps | Should -Be 1
            $result.BlockedSteps | Should -Be 1
            $result.Steps[1].Status | Should -Be Blocked
            Test-Path "$TestDrive\002-blocked.json" | Should -BeTrue
        }
        It 'rejects legacy tuples and multiple typed results' {
            $tuple = New-BootstrapStep 'tuple' 'Tuple' { $true, 'looks successful', $null }
            $double = New-BootstrapStep 'double' 'Double' {
                New-StepResult
                New-StepResult
            }
            (Start-StepExecution @($tuple)).ExitCode | Should -Be 1
            (Start-StepExecution @($double)).ExitCode | Should -Be 1
        }
        It 'accepts skipped outcomes without counting them as failures' {
        (Start-StepExecution @((New-BootstrapStep 'skip' 'Skip' { New-StepResult -Status Skipped }))).ExitCode | Should -Be 0
        }
        It 'checks native exit codes and preserves the failing code' {
            function Test-NativeFailure {
                $global:LASTEXITCODE = 37
                'failed command output'
            }
            { Invoke-CheckedCommand Test-NativeFailure } | Should -Throw '*code 37*'
            $step = New-BootstrapStep 'native' 'Native' {
                Invoke-CheckedCommand Test-NativeFailure
                New-StepResult
            }
            $result = Start-StepExecution @($step)
            $result.Steps[0].ExitCode | Should -Be 37
        }
        It 'does not reuse a stale native exit code' {
            function Test-NativeSuccess {
                'ok'
            }
            $global:LASTEXITCODE = 17
            Invoke-CheckedCommand Test-NativeSuccess | Should -Be 'ok'
        }
        It 'captures and relays all real native stderr and logs the actual exit code 37' {
            $ErrorActionPreference = 'Stop'
            $PSNativeCommandUseErrorActionPreference = $true
            Mock Write-Host {}
            $arguments = @('-NoProfile', '-NonInteractive', '-Command',
                "[Console]::Out.WriteLine('native stdout'); [Console]::Error.WriteLine('native stderr first'); [Console]::Error.WriteLine('native stderr last'); exit 37")
            $caught = $null
            try {
                Invoke-CheckedCommand powershell.exe $arguments -ShowOutput
            } catch {
                $caught = $_
            }
            $caught | Should -Not -BeNullOrEmpty
            $caught.Exception.Data['ExitCode'] | Should -Be 37
            $caught.Exception.Message | Should -BeLike '*exited with code 37*native stdout*'
            $caught.Exception.Message | Should -BeLike '*native stderr first*'
            $caught.Exception.Message | Should -BeLike '*native stderr last*'
            $ErrorActionPreference | Should -Be Stop
            $PSNativeCommandUseErrorActionPreference | Should -BeTrue
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -like '*native stderr first*' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -like '*native stderr last*' }
            $step = New-BootstrapStep 'native_stderr' 'Native stderr failure' {
                param($arguments)
                Invoke-CheckedCommand powershell.exe $arguments -ShowOutput
                New-StepResult
            } -Context $arguments
            $result = Start-StepExecution @($step) -LogDirectory $TestDrive
            $result.Steps[0].ExitCode | Should -Be 37
            $record = Get-Content "$TestDrive\001-native_stderr.json" -Raw | ConvertFrom-Json
            $record.Message | Should -BeLike '*native stderr first*'
            $record.Message | Should -BeLike '*native stderr last*'
            $record.ExitCode | Should -Be 37
            $summary = Get-Content "$TestDrive\summary.json" -Raw | ConvertFrom-Json
            $summary.Steps[0].Message | Should -Be $record.Message
            $summary.Steps[0].ExitCode | Should -Be 37
        }
        It 'accepts real native stderr with exit zero and safely logs nested WinGet-style diagnostics' {
            $ErrorActionPreference = 'Stop'
            $PSNativeCommandUseErrorActionPreference = $true
            Mock Write-Host {}
            $arguments = @('-NoProfile', '-NonInteractive', '-Command',
                "[Console]::Out.WriteLine('native stdout'); [Console]::Error.WriteLine('warning first'); [Console]::Error.WriteLine('warning last'); exit 0")
            $output = @(Invoke-CheckedCommand powershell.exe $arguments)
            $output -join "`n" | Should -BeLike '*warning first*'
            $output -join "`n" | Should -BeLike '*warning last*'
            @($output | Where-Object { $_ -isnot [string] }).Count | Should -Be 0
            $step = New-BootstrapStep 'winget_diagnostics' 'WinGet-style diagnostics' {
                param($output)
                New-StepResult -Details @($output, $output, $output)
            } -Context $output
            $later = New-BootstrapStep 'later' 'Later step' { New-StepResult }
            $result = Start-StepExecution @($step, $later) -LogDirectory $TestDrive -Verbose
            $result.ExitCode | Should -Be 0
            $result.Steps.Count | Should -Be 2
            $record = Get-Content "$TestDrive\001-winget_diagnostics.json" -Raw | ConvertFrom-Json
            @($record.Details).Count | Should -Be 3
            $record.Details | ConvertTo-Json -Depth 10 | Should -BeLike '*warning last*'
            (Get-Content "$TestDrive\summary.json" -Raw | ConvertFrom-Json).Steps[1].Status | Should -Be Succeeded
        }
        It 'does not weaken nonterminating PowerShell shim errors under Stop' {
            $ErrorActionPreference = 'Stop'
            function Test-StrictShim {
                Write-Error 'strict shim failure'
                'must not continue'
            }
            { Invoke-CheckedCommand Test-StrictShim } | Should -Throw '*strict shim failure*'
            $ErrorActionPreference | Should -Be Stop
        }
        It 'does not weaken PowerShell script file errors under Stop' {
            $ErrorActionPreference = 'Stop'
            $path = Join-Path $TestDrive 'strict-shim.ps1'
            Set-Content -LiteralPath $path -Value "Write-Error 'strict script failure'; 'must not continue'"
            { Invoke-CheckedCommand $path } | Should -Throw '*strict script failure*'
            $ErrorActionPreference | Should -Be Stop
        }
        It 'does not mistake a native application launch failure for stderr with exit zero' {
            $ErrorActionPreference = 'Stop'
            $path = Join-Path $TestDrive 'invalid-application.exe'
            [IO.File]::WriteAllBytes($path, [byte[]]@(0))
            { Invoke-CheckedCommand $path } | Should -Throw
            $ErrorActionPreference | Should -Be Stop
        }
        It 'rejects concurrent apply locks and releases them for the next run' {
            $path = Join-Path $TestDrive 'apply.lock'
            $lock = Enter-BootstrapLock $path
            try {
                { Enter-BootstrapLock $path } | Should -Throw '*lock*'
            } finally {
                $lock.Dispose()
            }
            $next = Enter-BootstrapLock $path
            $next.Dispose()
        }
    }

    Describe 'Human output without data-stream pollution' {
        It 'prints a heading, numbered colored results and accurate final counts' {
            Mock Write-Host {}
            Mock Write-Progress {}
            $steps = @(
            (New-BootstrapStep 'success' 'Successful action' { New-StepResult -Message 'Verified' }),
            (New-BootstrapStep 'skip' 'Optional action' { New-StepResult -Status Skipped -Message 'Disabled' }),
            (New-BootstrapStep 'fail' 'Failing action' { throw "First diagnostic`nMore detail" }),
            (New-BootstrapStep 'blocked' 'Later action' { throw 'must not execute' })
            )
            $output = @(Start-StepExecution $steps -Phase 'Test phase')
            $output.Count | Should -Be 1
            $output[0].PSTypeNames | Should -Contain 'Bootstrap.RunResult'
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -eq "`n=== Test phase ===" -and $ForegroundColor -eq 'Cyan' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^\[1/4\] SUCCEEDED .* \(\d+\.\ds\) - Verified$' -and $ForegroundColor -eq 'Green' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^\[2/4\] SKIPPED' -and $ForegroundColor -eq 'DarkYellow' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^\[3/4\] FAILED' -and "$Object" -notmatch 'More detail' -and $ForegroundColor -eq 'Red' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^\[4/4\] BLOCKED' -and $ForegroundColor -eq 'Yellow' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^Summary: 1 succeeded, 1 skipped, 1 failed, 1 blocked \(\d+\.\ds\)$' }
            Should -Invoke Write-Progress -Times 1 -ParameterFilter { $Completed }
            $output[0].Steps[2].Message | Should -Be "First diagnostic`nMore detail"
        }
        It 'keeps command diagnostics and details in JSON but quiet by default' {
            Mock Write-Host {}
            $step = New-BootstrapStep 'quiet' 'Quiet action' {
                'hidden command output'
                New-StepResult -Message 'Done' -Details @{ test = 'hidden details' }
            }
            $result = Start-StepExecution @($step) -LogDirectory $TestDrive -Verbose:$false
            $result.Steps[0].Output | Should -Contain 'hidden command output'
            $record = Get-Content "$TestDrive\001-quiet.json" -Raw | ConvertFrom-Json
            $record.Details.test | Should -Be 'hidden details'
            Should -Invoke Write-Host -Times 0 -ParameterFilter { "$Object" -match 'hidden command output|hidden details' }
            @($record.PSObject.Properties.Name) -join ',' | Should -Be 'Id,Name,Status,Message,Details,ExitCode,StartedUtc,FinishedUtc,Output'
        }
        It 'shows full diagnostics only on the verbose stream when requested' {
            Mock Write-Host {}
            $step = New-BootstrapStep 'verbose' 'Detailed action' {
                'full command diagnostic'
                New-StepResult -Details @{ test = 'full details' }
            }
            $streams = @(Start-StepExecution @($step) -Verbose 4>&1)
            $verboseText = @($streams | Where-Object { $_ -is [Management.Automation.VerboseRecord] }) -join "`n"
            $verboseText | Should -BeLike '*full command diagnostic*'
            $verboseText | Should -BeLike '*full details*'
            @($streams | Where-Object { $_.PSTypeNames -contains 'Bootstrap.RunResult' }).Count | Should -Be 1
        }
        It 'honors the legacy verbose environment flag without changing summary shape' {
            $oldLevel = $env:SYSTEM_LOGGING_LEVEL
            try {
                $env:SYSTEM_LOGGING_LEVEL = 'VERBOSE'
                Mock Write-Host {}
                $step = New-BootstrapStep 'legacy' 'Legacy' {
                    'legacy detail'
                    New-StepResult
                }
                $streams = @(Start-StepExecution @($step) 4>&1)
                @($streams | Where-Object { $_ -is [Management.Automation.VerboseRecord] }) -join "`n" | Should -BeLike '*legacy detail*'
                $result = $streams | Where-Object { $_.PSTypeNames -contains 'Bootstrap.RunResult' }
                @($result.PSObject.Properties.Name) -join ',' | Should -Be 'SchemaVersion,FailedSteps,BlockedSteps,ExitCode,Steps'
            } finally {
                $env:SYSTEM_LOGGING_LEVEL = $oldLevel
            }
        }
        It 'captures PowerShell shim host output and relays child output only when requested' {
            Mock Write-Host {}
            function Test-OutputShim {
                Write-Information 'shim host diagnostic' -InformationAction Continue
                'shim data'
            }
            $captured = @(Invoke-CheckedCommand Test-OutputShim)
            $captured.Count | Should -Be 2
            Should -Invoke Write-Host -Times 0
            $relayed = @(Invoke-CheckedCommand Test-OutputShim -ShowOutput)
            $relayed.Count | Should -Be 2
            Should -Invoke Write-Host -Times 2
        }
        It 'restores child status colors when relaying through a native pipe' {
            Mock Write-Host {}
            function Test-ChildPhaseOutput {
                '=== Child phase ==='
                '[1/2] SUCCEEDED First action (0.1s)'
                '[2/2] SKIPPED   Second action (0.0s)'
                'Summary: 1 succeeded, 1 skipped, 0 failed, 0 blocked (0.2s)'
            }
            $output = @(Invoke-CheckedCommand Test-ChildPhaseOutput -ShowOutput)
            $output.Count | Should -Be 4
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^=== Child phase' -and $ForegroundColor -eq 'Cyan' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^\[1/2\]' -and $ForegroundColor -eq 'Green' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^\[2/2\]' -and $ForegroundColor -eq 'DarkYellow' }
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^Summary:' -and $ForegroundColor -eq 'Green' }
        }
        It 'keeps lengthy explanations short on the console and complete in JSON' {
            Mock Write-Host {}
            $message = 'x' * 200
            $step = New-BootstrapStep 'long' 'Long explanation' { param($text) New-StepResult -Message $text } -Context $message
            $result = Start-StepExecution @($step) -LogDirectory $TestDrive
            $result.Steps[0].Message | Should -Be $message
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match ' - x{137}\.\.\.$' }
            (Get-Content "$TestDrive\001-long.json" -Raw | ConvertFrom-Json).Message | Should -Be $message
        }
        It 'clears progress if a JSON log write fails' {
            Mock Write-Host {}
            Mock Write-Progress {}
            Mock Set-Content { throw 'mock log failure' }
            { Start-StepExecution @((New-BootstrapStep 'log' 'Log' { New-StepResult })) -LogDirectory $TestDrive } | Should -Throw '*mock log failure*'
            Should -Invoke Write-Progress -Times 1 -ParameterFilter { $Completed }
        }
        It 'reports an empty run without division by zero' {
            Mock Write-Host {}
            Mock Write-Progress {}
        (Start-StepExecution -Steps @()).ExitCode | Should -Be 0
            Should -Invoke Write-Host -Times 1 -ParameterFilter { "$Object" -match '^Summary: 0 succeeded, 0 skipped, 0 failed, 0 blocked' }
        }
    }

    Describe 'Safe profile, link and migration handling' {
        It 'preserves unrelated profile content and quotes a nondefault root' {
            $root = Join-Path $TestDrive "custom'root"
            $null = New-Item -ItemType Directory -Path "$root\powershell" -Force
            Set-Content "$root\powershell\defaultprofile.ps1" '# test'
            $path = Join-Path $TestDrive 'profile.ps1'
            Set-Content $path '$userContent = 42'
            Set-BootstrapProfile $path $root
            $content = Get-Content $path -Raw
            $content | Should -BeLike '*$userContent = 42*'
            $content | Should -BeLike "*custom''root*"
            @(Get-ChildItem "$path.bootstrap-backup-*").Count | Should -Be 1
            Set-BootstrapProfile $path $root
        (Get-Content $path -Raw) | Should -Be $content
            @(Get-ChildItem "$path.bootstrap-backup-*").Count | Should -Be 1
        }
        It 'refuses unbalanced profile markers and missing loaders' {
            $config = New-TestConfiguration
            $path = Join-Path $TestDrive 'profile.ps1'
            Set-Content $path '# BEGIN system-bootstrap managed profile'
            { Set-BootstrapProfile $path $config.Root } | Should -Throw '*markers*'
            { Set-BootstrapProfile $path "$TestDrive\nonexistent" } | Should -Throw '*loader*'
        }
        It 'replaces only the exact old bootstrap loader so it is not executed twice' {
            $config = New-TestConfiguration
            $path = Join-Path $TestDrive 'profile.ps1'
            Set-Content $path ". `$env:USERPROFILE\Scripts\powershell\defaultprofile.ps1`n`$keep = 'unrelated'"
            Set-BootstrapProfile $path $config.Root
            $content = Get-Content $path -Raw
            [regex]::Matches($content, 'defaultprofile\.ps1').Count | Should -Be 1
            $content | Should -BeLike "*`$keep = 'unrelated'*"
        }
        It 'refuses to replace a real directory or a recursive link by default' {
            $old = Join-Path $TestDrive 'old'
            $target = Join-Path $TestDrive 'target'
            $null = New-Item -ItemType Directory $old, $target
            Set-Content "$old\keep.txt" 'preserve'
            { Set-BootstrapLink $old $target } | Should -Throw '*Refusing to replace*'
            Test-Path "$old\keep.txt" | Should -BeTrue
            { Set-BootstrapLink $old $TestDrive -Replace } | Should -Throw '*recursive*'
        }
        It 'rolls back a backed-up directory if link creation fails' {
            $old = Join-Path $TestDrive 'old'
            $target = Join-Path $TestDrive 'target'
            $null = New-Item -ItemType Directory $old, $target
            Set-Content "$old\keep.txt" 'preserve'
            Mock New-Item { throw 'mock link creation failure' } -ParameterFilter { $ItemType -eq 'SymbolicLink' }
            { Set-BootstrapLink $old $target -LinkType SymbolicLink -Replace } | Should -Throw '*mock link*'
            Get-Content "$old\keep.txt" | Should -Be preserve
        }
        It 'rejects a migration when the target junction points elsewhere' {
            $legacy = Join-Path $TestDrive 'legacy'
            $target = Join-Path $TestDrive 'target'
            $null = New-Item -ItemType Directory $legacy
            Mock Get-Item { [pscustomobject]@{ PSIsContainer = $true; LinkType = 'Junction'; Target = @("$TestDrive\unrelated") } } -ParameterFilter { $LiteralPath -eq $target }
            Mock Move-Item { throw 'must not move' }
            { Move-BootstrapLegacyRoot $legacy $target } | Should -Throw '*verified junction*'
            Should -Invoke Move-Item -Times 0
        }
        It 'rolls back a sibling directory migration when junction creation fails' {
            $legacy = Join-Path $TestDrive 'legacy'
            $target = Join-Path $TestDrive 'target'
            $null = New-Item -ItemType Directory $legacy
            Set-Content "$legacy\keep.txt" 'original'
            Mock Set-BootstrapLink { throw 'mock junction failure' }
            { Move-BootstrapLegacyRoot $legacy $target } | Should -Throw '*mock junction*'
            Get-Content "$legacy\keep.txt" | Should -Be original
            Test-Path $target | Should -BeFalse
        }
    }

    Describe 'Managed package policy' {
        BeforeEach {
            $script:installedScoop = @('aria2', 'git')
            $script:installedWinGet = @()
            $script:calls = @()
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                $script:calls += "$FilePath $($ArgumentList -join ' ')"
                if ($FilePath -eq 'scoop' -and $ArgumentList[0] -eq 'export') {
                    return (@{ apps = @($script:installedScoop | ForEach-Object { @{ Name = $_ } }) } | ConvertTo-Json -Depth 10)
                }
                if ($FilePath -eq 'scoop' -and $ArgumentList[0] -eq 'install') {
                    $script:installedScoop += ($ArgumentList[1] -split '/')[-1]
                }
                if ($FilePath -eq 'scoop' -and $ArgumentList[0] -eq 'status') {
                    return @([pscustomobject]@{Name = 'git' }, [pscustomobject]@{Name = 'unmanaged' }, 'informational output')
                }
                if ($FilePath -eq 'winget' -and $ArgumentList[0] -eq 'install') {
                    $script:installedWinGet += $ArgumentList[2]
                }
            }
            Mock Get-WinGetInstalledId { $script:installedWinGet }
        }
        It 'installs each package once, refreshes inventory and upgrades only managed Scoop apps' {
            $config = New-TestConfiguration @{
                DefaultScoopApps     = @('git', '7zip')
                TESTDOMAINScoopApps  = @('7zip')
                DefaultWinGetApps    = @('Microsoft.PowerToys')
                TESTDOMAINWinGetApps = @('Microsoft.PowerToys')
            }
            Invoke-ManagedPackage $config
            @($script:calls | Where-Object { $_ -eq 'scoop install 7zip' }).Count | Should -Be 1
            $script:calls | Should -Contain 'scoop update git'
            $script:calls | Should -Not -Contain 'scoop update unmanaged'
            @($script:calls | Where-Object { $_ -like 'winget install*' }).Count | Should -Be 1
        ($script:calls | Where-Object { $_ -like 'winget install*' }) | Should -BeLike '*--id Microsoft.PowerToys --exact*--disable-interactivity*'
            Invoke-ManagedPackage $config
            @($script:calls | Where-Object { $_ -like 'winget install*' }).Count | Should -Be 1
        }
        It 'requires explicit opt-in before upgrading unmanaged apps' {
            $config = New-TestConfiguration @{ UpgradeAll = $true }
            Invoke-ManagedPackage $config
            $script:calls | Should -Contain 'scoop update unmanaged'
        }
        It 'uses source <SelectedSource> consistently for exact installs and both inventory queries' -ForEach @(
            @{ SelectedSource = 'winget' }, @{ SelectedSource = $null }
        ) {
            $settings = @{ DefaultWinGetApps = @('Microsoft.PowerToys') }
            if ($null -ne $SelectedSource) {
                $settings.WinGetSource = $SelectedSource
            }
            $config = New-TestConfiguration $settings
            Invoke-ManagedPackage $config
            Should -Invoke Get-WinGetInstalledId -Times 2 -ParameterFilter { $Source -ceq $SelectedSource -or ($null -eq $SelectedSource -and [string]::IsNullOrEmpty($Source)) }
            Should -Invoke Invoke-CheckedCommand -Times 1 -ParameterFilter {
                $FilePath -eq 'winget' -and $ArgumentList[0] -eq 'install' -and
                $ArgumentList[1] -eq '--id' -and $ArgumentList[2] -eq 'Microsoft.PowerToys' -and
                $ArgumentList -contains '--exact' -and
                    (($null -eq $SelectedSource -and $ArgumentList -notcontains '--source') -or
                        ($null -ne $SelectedSource -and $ArgumentList[-2] -eq '--source' -and $ArgumentList[-1] -ceq $SelectedSource))
            }
            Invoke-ManagedPackage $config
            Should -Invoke Get-WinGetInstalledId -Times 3 -ParameterFilter { $Source -ceq $SelectedSource -or ($null -eq $SelectedSource -and [string]::IsNullOrEmpty($Source)) }
            @($script:calls | Where-Object { $_ -like 'winget install*' }).Count | Should -Be 1
        }
        It 'rejects success without observed installation' {
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'export') {
                    '{"apps":[]}'
                }
            }
            { Invoke-ManagedPackage (New-TestConfiguration) } | Should -Throw '*absent from inventory*'
        }
        It 'uses exact bucket membership, not a substring' {
            $config = New-TestConfiguration @{ DefaultScoopBuckets = @(@('java', ''), @('java', '')) }
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'bucket' -and $ArgumentList[1] -eq 'list') {
                    [pscustomobject]@{Name = 'javascript' }
                }
            }
            $steps = @(Get-SystemSetupStep $config "$TestDrive\profile.ps1")
            $outcome = Start-StepExecution @($steps | Where-Object id -eq scoop_configuration)
            $outcome.ExitCode | Should -Be 0
            Should -Invoke Invoke-CheckedCommand -Times 1 -ParameterFilter { $ArgumentList[0] -eq 'bucket' -and $ArgumentList[1] -eq 'add' -and $ArgumentList[2] -eq 'java' }
        }
    }

    Describe 'Source-scoped WinGet export' {
        It 'exports exact installed IDs with source <SelectedSource> or no source option when omitted' -ForEach @(
            @{ SelectedSource = 'winget' }, @{ SelectedSource = $null }
        ) {
            Mock Invoke-CheckedCommand {}
            Mock Get-Content { '{"Sources":[{"Packages":[{"PackageIdentifier":"7zip.7zip"}]}]}' } -ParameterFilter {
                $LiteralPath -like '*bootstrap-winget-*.json'
            }
            Mock Test-Path { $false } -ParameterFilter { $LiteralPath -like '*bootstrap-winget-*.json' }
            $parameters = @{}
            if ($null -ne $SelectedSource) {
                $parameters.Source = $SelectedSource
            }
            @(Get-WinGetInstalledId @parameters) | Should -Be @('7zip.7zip')
            Should -Invoke Invoke-CheckedCommand -Times 1 -ParameterFilter {
                $FilePath -eq 'winget' -and $ArgumentList[0] -eq 'export' -and
                $ArgumentList -contains '--accept-source-agreements' -and $ArgumentList -contains '--disable-interactivity' -and
                    (($null -eq $SelectedSource -and $ArgumentList -notcontains '--source') -or
                        ($null -ne $SelectedSource -and $ArgumentList[-2] -eq '--source' -and $ArgumentList[-1] -ceq $SelectedSource))
            }
        }
    }

    Describe 'Scoop configuration responses' {
        It 'explicitly sets an unset Boolean to <Desired> and is idempotent on the next run' -ForEach @(
            @{ Desired = 'FALSE' }, @{ Desired = 'TRUE' }
        ) {
            $config = New-TestConfiguration @{ ScoopConfiguration = @{ 'aria2-enabled' = $Desired } }
            $script:currentScoopValue = "'aria2-enabled' is not set"
            Mock Write-Host {}
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'config') {
                    if ($ArgumentList.Count -eq 2) {
                        return $script:currentScoopValue
                    }
                    $script:currentScoopValue = $ArgumentList[2]
                }
            }
            $step = @(Get-SystemSetupStep $config "$TestDrive\profile.ps1") | Where-Object id -eq scoop_configuration
            (Start-StepExecution @($step)).ExitCode | Should -Be 0
            $script:currentScoopValue | Should -BeExactly $Desired.ToLowerInvariant()
            (Start-StepExecution @($step)).ExitCode | Should -Be 0
            Should -Invoke Invoke-CheckedCommand -Times 1 -ParameterFilter {
                $FilePath -eq 'scoop' -and $ArgumentList.Count -eq 3 -and
                $ArgumentList[0] -eq 'config' -and $ArgumentList[1] -eq 'aria2-enabled' -and
                $ArgumentList[2] -ceq $Desired.ToLowerInvariant()
            }
        }
        It 'does not rewrite an already-set Boolean matching <Desired>' -ForEach @(
            @{ Desired = 'FALSE' }, @{ Desired = 'TRUE' }
        ) {
            $config = New-TestConfiguration @{ ScoopConfiguration = @{ 'aria2-enabled' = $Desired } }
            $script:currentScoopValue = $Desired
            Mock Write-Host {}
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'config' -and $ArgumentList.Count -eq 2) {
                    return $script:currentScoopValue
                }
            }
            $step = @(Get-SystemSetupStep $config "$TestDrive\profile.ps1") | Where-Object id -eq scoop_configuration
            (Start-StepExecution @($step)).ExitCode | Should -Be 0
            Should -Invoke Invoke-CheckedCommand -Times 0 -ParameterFilter { $ArgumentList[0] -eq 'config' -and $ArgumentList.Count -eq 3 }
        }
        It 'updates a differing Boolean from <Current> to <Desired>' -ForEach @(
            @{ Current = 'TRUE'; Desired = 'FALSE' }, @{ Current = 'FALSE'; Desired = 'TRUE' }
        ) {
            $config = New-TestConfiguration @{ ScoopConfiguration = @{ 'aria2-enabled' = $Desired } }
            $script:currentScoopValue = $Current
            Mock Write-Host {}
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'config' -and $ArgumentList.Count -eq 2) {
                    return $script:currentScoopValue
                }
            }
            $step = @(Get-SystemSetupStep $config "$TestDrive\profile.ps1") | Where-Object id -eq scoop_configuration
            (Start-StepExecution @($step)).ExitCode | Should -Be 0
            Should -Invoke Invoke-CheckedCommand -Times 1 -ParameterFilter {
                $ArgumentList[0] -eq 'config' -and $ArgumentList.Count -eq 3 -and
                $ArgumentList[2] -ceq $Desired.ToLowerInvariant()
            }
        }
        It 'rejects ambiguous or unrelated query output <Response> without writing configuration' -ForEach @(
            @{ Response = "'different-key' is not set" },
            @{ Response = "'aria2-enabled' is not set (using a default)" },
            @{ Response = "'ARIA2-ENABLED' is not set" },
            @{ Response = 'enabled' },
            @{ Response = '' },
            @{ Response = @("'aria2-enabled' is not set", 'extra output') }
        ) {
            $config = New-TestConfiguration @{ ScoopConfiguration = @{ 'aria2-enabled' = 'FALSE' } }
            $script:currentScoopValue = $Response
            Mock Write-Host {}
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'config' -and $ArgumentList.Count -eq 2) {
                    return $script:currentScoopValue
                }
            }
            $step = @(Get-SystemSetupStep $config "$TestDrive\profile.ps1") | Where-Object id -eq scoop_configuration
            $result = Start-StepExecution @($step)
            $result.ExitCode | Should -Be 1
            $result.Steps[0].Message | Should -BeLike '*Invalid Boolean*'
            Should -Invoke Invoke-CheckedCommand -Times 0 -ParameterFilter { $ArgumentList[0] -eq 'config' -and $ArgumentList.Count -eq 3 }
            Should -Invoke Invoke-CheckedCommand -Times 0 -ParameterFilter { $ArgumentList[0] -eq 'update' }
        }
    }

    Describe 'Installer failures and bounded cleanup' {
        It 'uses refreshed large Scoop inventory and status in the actual workflow' {
            $script:exportCount = 0
            $script:statusCount = 0
            $script:orderedCalls = @()
            Mock Write-Host {}
            Mock Get-Command { [pscustomobject]@{ Name = 'scoop' } } -ParameterFilter { $Name -eq 'scoop' }
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                $script:orderedCalls += "$FilePath $($ArgumentList -join ' ')"
                switch ($ArgumentList[0]) {
                    'export' {
                        $script:exportCount++
                        $apps = @(@{ Name = 'git'; Padding = ('x' * 40000) })
                        if ($script:exportCount -gt 1) {
                            $apps += @{ Name = 'gsudo' }
                        }
                        return (@{ apps = $apps } | ConvertTo-Json -Depth 5 -Compress)
                    }
                    'status' {
                        $script:statusCount++
                        if ($script:statusCount -gt 1) {
                            return [pscustomobject]@{ Name = 'gsudo'; 'Latest Version' = 'next'; Padding = ('x' * 40000) }
                        }
                    }
                    'update' { return ('x' * 40000) }
                    'bucket' { return [pscustomobject]@{ Name = 'main' }, [pscustomobject]@{ Name = 'extras' } }
                    'install' { throw 'Refreshed inventory should prevent reinstalling gsudo' }
                }
            }
            $workflow = @(Get-TestBootstrapWorkflow)
            $gsudoIndex = [array]::IndexOf(@($workflow.id), 'check_gsudo')
            $gsudoIndex | Should -BeGreaterThan 0
            $result = Start-StepExecution $workflow[0..$gsudoIndex] -LogDirectory $TestDrive
            $result.ExitCode | Should -Be 0
            $script:exportCount | Should -Be 2
            $script:statusCount | Should -Be 2
            $script:orderedCalls | Should -Contain 'scoop update gsudo'
        }
        It 'installs fresh Git before Scoop update/status in the actual ordered workflow' {
            $script:freshGitInstalled = $false
            $script:orderedCalls = @()
            $env:SYSTEM_STEP_GET_SCOOP_STATUS = '[{"Name":"git","Latest Version":"stale"}]'
            Mock Write-Host {}
            Mock Invoke-WebRequest { [pscustomobject]@{ Content = '$global:LASTEXITCODE = 0' } }
            Mock Get-Command {
                if ($script:orderedCalls -contains 'install scoop') {
                    [pscustomobject]@{ Name = 'scoop' }
                } else {
                    $script:orderedCalls += 'install scoop'
                    $null
                }
            } -ParameterFilter { $Name -eq 'scoop' }
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                $script:orderedCalls += "$FilePath $($ArgumentList -join ' ')"
                if ($FilePath -ne 'scoop') {
                    throw 'Unexpected command in focused bootstrap test'
                }
                switch ($ArgumentList[0]) {
                    'export' {
                        $apps = @()
                        if ($script:freshGitInstalled) {
                            $apps += @{ Name = 'git' }
                        }
                        return (@{ apps = $apps } | ConvertTo-Json -Depth 5)
                    }
                    'install' {
                        $ArgumentList[1] | Should -Be git
                        $script:freshGitInstalled | Should -BeFalse
                        $script:freshGitInstalled = $true
                    }
                    'update' {
                        if (-not $script:freshGitInstalled) {
                            throw 'Scoop uses Git to update itself.'
                        }
                        $ArgumentList.Count | Should -Be 1 -Because 'fresh Git needs no redundant update'
                    }
                    'status' {
                        if (-not $script:freshGitInstalled) {
                            throw 'Scoop status requires Git.'
                        }
                    }
                    default {
                        throw 'Unexpected Scoop action'
                    }
                }
            }
            $workflow = @(Get-TestBootstrapWorkflow)
            $workflow.Count | Should -Be 17
            @($workflow[0..5].id) -join ',' | Should -Be 'install_scoop,get_scoop_configuration,check_git,update_scoop,get_scoop_status,update_git'
            $result = Start-StepExecution $workflow[0..5]
            $result.ExitCode | Should -Be 0
            $result.Steps[2].Status | Should -Be Succeeded
            $result.Steps[5].Status | Should -Be Skipped
            $script:orderedCalls -join ',' | Should -Be 'install scoop,scoop export,scoop install git,scoop update,scoop status --local'
            Should -Invoke Invoke-WebRequest -Times 1
        }
        It 'still upgrades existing managed Git after the refreshed Scoop status' {
            $script:orderedCalls = @()
            Mock Write-Host {}
            Mock Get-Command { [pscustomobject]@{ Name = 'scoop' } } -ParameterFilter { $Name -eq 'scoop' }
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                $script:orderedCalls += "$FilePath $($ArgumentList -join ' ')"
                if ($ArgumentList[0] -eq 'export') {
                    return '{"apps":[{"Name":"git"}]}'
                }
                if ($ArgumentList[0] -eq 'status') {
                    return [pscustomobject]@{ Name = 'git'; 'Latest Version' = 'next' }
                }
                if ($ArgumentList[0] -eq 'install') {
                    throw 'Must not reinstall existing Git'
                }
            }
            $workflow = @(Get-TestBootstrapWorkflow)
            $result = Start-StepExecution $workflow[0..5]
            $result.ExitCode | Should -Be 0
            $result.Steps[2].Status | Should -Be Skipped
            $result.Steps[5].Status | Should -Be Succeeded
            $script:orderedCalls -join ',' | Should -Be 'scoop export,scoop update,scoop status --local,scoop update git'
        }
        It 'returns one outcome after checking both bootstrap buckets' {
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'bucket' -and $ArgumentList[1] -eq 'list') {
                    [pscustomobject]@{ Name = 'main' }
                }
            }
            $result = Start-StepExecution @((Get-TestBootstrapStep add_scoop_buckets))
            $result.ExitCode | Should -Be 0
            $result.Steps.Count | Should -Be 1
            @($result.Steps[0].Details) -join ',' | Should -Be 'main,extras'
            Should -Invoke Invoke-CheckedCommand -Times 1 -ParameterFilter { $ArgumentList[0] -eq 'bucket' -and $ArgumentList[1] -eq 'add' -and $ArgumentList[2] -eq 'extras' }
        }
        It 'does not prompt or dispatch setup for an explicit FALSE' {
            $env:SYSTEM_AUTO_RUN_SETUP = 'FALSE'
            $configuration = New-TestConfiguration
            $NonInteractive = $false
            Mock Read-Host { throw 'must not prompt' }
            Mock Invoke-CheckedCommand { throw 'must not dispatch' }
            $result = Start-StepExecution @((Get-TestBootstrapStep run_setup))
            $result.Steps[0].Status | Should -Be Skipped
            Should -Invoke Read-Host -Times 0
            Should -Invoke Invoke-CheckedCommand -Times 0
        }
        It 'skips absent setup opt-in unattended without prompting' {
            $configuration = New-TestConfiguration
            $NonInteractive = $true
            Mock Read-Host { throw 'must not prompt' }
        (Start-StepExecution @((Get-TestBootstrapStep run_setup))).ExitCode | Should -Be 0
            Should -Invoke Read-Host -Times 0
        }
        It 'records final launcher child failure in the run JSON and releases its lock' {
            $configuration = New-TestConfiguration
            $state = @{ BundlePath = $TestDrive }
            $NonInteractive = $true
            $path = Join-Path $TestDrive 'dispatch.lock'
            $applyLock = Enter-BootstrapLock $path
            Mock Invoke-CheckedCommand {
                $exception = [InvalidOperationException]::new('mock dispatch failure')
                $exception.Data['ExitCode'] = 23
                throw $exception
            }
            try {
                $result = Start-StepExecution @((Get-TestBootstrapStep run_bootstrap 'Get-BootstrapAndRun.ps1')) -LogDirectory $TestDrive
                $result.ExitCode | Should -Be 1
                $result.Steps[0].ExitCode | Should -Be 23
            (Get-Content "$TestDrive\summary.json" -Raw | ConvertFrom-Json).Steps[0].Status | Should -Be Failed
                $next = Enter-BootstrapLock $path
                $next.Dispose()
                Should -Invoke Invoke-CheckedCommand -Times 1 -ParameterFilter { $FilePath -eq 'powershell.exe' -and $ArgumentList -contains '-NonInteractive' -and $ArgumentList -contains '-File' }
            } finally {
                $applyLock.Dispose()
            }
        }
        It 'installs WinGet modules from registered repositories without requiring PSGallery or changing trust' {
            Mock Get-PackageProvider { [pscustomobject]@{Name = 'NuGet' } }
            Mock Get-PSRepository { throw 'PSGallery is not registered' }
            Mock Set-PSRepository { throw 'Repository trust must not change' }
            Mock Get-Command { [pscustomobject]@{Path = 'mock-pwsh' } } -ParameterFilter { $Name -eq 'pwsh.exe' }
            Mock Get-Module { $null } -ParameterFilter { $Name -in @('Microsoft.WinGet.Client', 'Microsoft.WinGet.Configuration') }
            Mock Install-Module {}
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[-1] -like '*Install-Module*') {
                    & ([scriptblock]::Create($ArgumentList[-1]))
                }
            }
            $result = Start-StepExecution @((Get-TestBootstrapStep check_winget))
            $result.ExitCode | Should -Be 0
            Should -Invoke Get-PSRepository -Times 0
            Should -Invoke Set-PSRepository -Times 0
            Should -Invoke Install-Module -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'Microsoft.WinGet.Client' -and -not $Repository
            }
            Should -Invoke Install-Module -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'Microsoft.WinGet.Configuration' -and -not $Repository
            }
        }
        It 'fails each WinGet child invocation instead of reporting success' -ForEach @(
            @{ Failure = 'Microsoft.WinGet.Client' }, @{ Failure = 'Microsoft.WinGet.Configuration' }, @{ Failure = 'Repair-WinGetPackageManager' }
        ) {
            Mock Get-PackageProvider { [pscustomobject]@{Name = 'NuGet' } }
            Mock Get-Command { [pscustomobject]@{Path = 'mock-pwsh' } } -ParameterFilter { $Name -eq 'pwsh.exe' }
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[-1] -like "*$Failure*") {
                    throw 'mock child failure'
                }
            }
        (Start-StepExecution @((Get-TestBootstrapStep check_winget))).ExitCode | Should -Be 1
        }
        It 'fails the required-module step when the installer child fails' {
            Mock Get-Command { [pscustomobject]@{Path = 'mock-pwsh' } } -ParameterFilter { $Name -eq 'pwsh.exe' }
            Mock Invoke-CheckedCommand { throw 'mock module installer failure' }
        (Start-StepExecution @((Get-TestBootstrapStep check_required_modules))).ExitCode | Should -Be 1
        }
        It 'checks DSC failure and recognizes a false skip flag' {
            $configuration = New-TestConfiguration
            $configuration.Flags.SYSTEM_SKIP_WINGET_DSC = $false
            Mock Resolve-Path { [pscustomobject]@{Path = 'mock.dsc.yaml' } }
            Mock Invoke-CheckedCommand { throw 'mock DSC failure' }
        (Start-StepExecution @((Get-TestBootstrapStep configure_dsc))).ExitCode | Should -Be 1
        }
        It 'checks hooks in a no-profile noninteractive child' {
            $path = Join-Path $TestDrive 'hook.ps1'
            Set-Content $path '# customization fixture'
            Mock Invoke-CheckedCommand { throw 'mock hook exit failure' }
            { Invoke-SetupCustomization $path } | Should -Throw '*mock hook*'
            Should -Invoke Invoke-CheckedCommand -Times 1 -ParameterFilter { $FilePath -eq 'pwsh.exe' -and $ArgumentList -contains '-NoProfile' -and $ArgumentList -contains '-NonInteractive' }
        }
        It 'stops and removes a timed-out job' {
            $job = [pscustomobject]@{ State = 'Running' }
            Mock Wait-Job { $null } -RemoveParameterType Job
            Mock Stop-Job {} -RemoveParameterType Job
            Mock Remove-Job {} -RemoveParameterType Job
            Mock Receive-Job {} -RemoveParameterType Job
            { Complete-BootstrapJob $job -TimeoutSeconds 1 } | Should -Throw '*exceeded*'
            Should -Invoke Stop-Job -Times 1
            Should -Invoke Remove-Job -Times 1
            Should -Invoke Receive-Job -Times 0
        }
        It 'observes failed job output and removes completed jobs' {
            $job = [pscustomobject]@{ State = 'Completed' }
            Mock Wait-Job { $job } -RemoveParameterType Job
            Mock Stop-Job {} -RemoveParameterType Job
            Mock Remove-Job {} -RemoveParameterType Job
            Mock Receive-Job { throw 'mock receive failure' } -RemoveParameterType Job
            { Complete-BootstrapJob $job } | Should -Throw '*mock receive*'
            Should -Invoke Remove-Job -Times 1
            Should -Invoke Stop-Job -Times 0
        }
        It 'turns off elevation caching even when administrative commands fail' {
            $config = New-TestConfiguration @{ EnableElevationCache = $true; windowsFeatures = @('TestFeature') }
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -ne 'cache') {
                    throw 'mock admin failure'
                }
            }
            $steps = @(Get-SystemSetupStep $config "$TestDrive\profile.ps1")
        (Start-StepExecution @($steps | Where-Object id -eq administrative_settings)).ExitCode | Should -Be 1
            Should -Invoke Invoke-CheckedCommand -Times 1 -ParameterFilter { $ArgumentList[0] -eq 'cache' -and $ArgumentList[1] -eq 'off' }
        }
    }

    Describe 'Pinned acquisition and immutable caches' {
        BeforeEach {
            $script:sha = 'a' * 40
            $script:content = @{}
            foreach ($file in Get-BootstrapBundleFile) {
                $script:content[$file] = [IO.File]::ReadAllText((Join-Path $repo $file))
            }
        }
        It 'resolves main once and fetches files only at the pinned SHA' {
            Mock Invoke-RestMethod { [pscustomobject]@{commit = [pscustomobject]@{sha = $script:sha } } }
            Mock Invoke-WebRequest { [pscustomobject]@{Content = 'mock content' } }
            $commit = Get-PinnedBootstrapCommit
            foreach ($file in Get-BootstrapBundleFile) {
                $null = Get-PinnedBootstrapFile $commit $file
            }
            Should -Invoke Invoke-RestMethod -Times 1
            Should -Invoke Invoke-WebRequest -Times 7 -ParameterFilter { $Uri -like "*/$script:sha/*" }
        }
        It 'rejects libraries with import-time mutations before evaluating them' {
            { Get-BootstrapLibraryScript 'Set-EnvironmentVariable SYSTEM_SCRIPTS_ROOT C:\wrong' } | Should -Throw '*import-time actions*'
            { Get-BootstrapLibraryScript 'if ($true) { throw "side effect" }' } | Should -Throw '*import-time actions*'
            Get-BootstrapLibraryScript $script:content['CommonLibrary.ps1'] | Should -BeOfType ([scriptblock])
        }
        It 'does not query main when a commit is supplied or fall back on resolution failure' {
            Mock Invoke-RestMethod { throw 'no network fallback' }
            Get-PinnedBootstrapCommit $script:sha | Should -Be $script:sha
            Should -Invoke Invoke-RestMethod -Times 0
            { Get-PinnedBootstrapCommit } | Should -Throw '*no network fallback*'
            { Get-PinnedBootstrapCommit 'main' } | Should -Throw '*full Git commit*'
        }
        It 'publishes a complete bundle and validates each file on cache reuse' {
            $path = Save-BootstrapBundle $TestDrive $script:sha $script:content
            Get-BootstrapCachedBundle $TestDrive $script:sha | Should -Be $path
            $manifest = Get-Content "$path\manifest.json" -Raw | ConvertFrom-Json
            @($manifest.Hashes.PSObject.Properties).Count | Should -Be 7
            Set-Content "$path\CommonLibrary.ps1" '# corrupted'
            { Get-BootstrapCachedBundle $TestDrive $script:sha } | Should -Throw '*integrity failure*'
            { Save-BootstrapBundle $TestDrive $script:sha $script:content } | Should -Throw '*integrity failure*'
        }
        It 'rejects missing or unparseable files without publishing a cache' {
            $script:content.Remove('Start-SystemSetup.ps1')
            { Save-BootstrapBundle $TestDrive $script:sha $script:content } | Should -Throw '*Incomplete*'
            Test-Path "$TestDrive\$script:sha" | Should -BeFalse
            $script:content['Start-SystemSetup.ps1'] = 'function broken {'
            { Save-BootstrapBundle $TestDrive $script:sha $script:content } | Should -Throw '*parse errors*'
        }
        It 'cleans failed staging and never publishes a partial revision' {
            Mock Move-Item { throw 'mock publication failure' } -ParameterFilter { $LiteralPath -like '*\.staging-*' }
            { Save-BootstrapBundle $TestDrive $script:sha $script:content } | Should -Throw '*publication failure*'
            Test-Path "$TestDrive\$script:sha" | Should -BeFalse
            @(Get-ChildItem $TestDrive -Force -Filter '.staging-*').Count | Should -Be 0
        }
    }

    Describe 'Mocked setup workflow' {
        It 'runs the complete managed workflow without provisioning or touching a real profile' {
            $config = New-TestConfiguration
            Mock Set-BootstrapProfile {}
            Mock Set-BootstrapLink {}
            Mock Invoke-CheckedCommand {
                param($FilePath, $ArgumentList)
                if ($ArgumentList[0] -eq 'export') {
                    '{"apps":[{"Name":"aria2"}]}'
                }
            }
            $steps = @(Get-SystemSetupStep $config "$TestDrive\profile.ps1")
            $logs = New-BootstrapLogDirectory -Phase test -Root "$TestDrive\logs"
            $result = Start-StepExecution $steps -LogDirectory $logs
            $result.ExitCode | Should -Be 0
            $result.Steps.Count | Should -Be 13
            Should -Invoke Set-BootstrapProfile -Times 1 -ParameterFilter { $Path -eq "$TestDrive\profile.ps1" -and $ScriptsRoot -eq $config.Root }
            Test-Path "$logs\summary.json" | Should -BeTrue
        }

        Describe 'Real read-only entry-point preflight' {
            BeforeEach {
                $script:preflightPath = $env:PATH
                $commandPath = Join-Path $TestDrive 'commands'
                $null = New-Item -ItemType Directory -Path $commandPath
                foreach ($name in @('scoop', 'winget', 'git')) {
                    Set-Content -LiteralPath (Join-Path $commandPath "$name.cmd") -Value '@exit /b 99'
                }
                $env:PATH = "$commandPath$([IO.Path]::PathSeparator)$env:PATH"
            }
            AfterEach {
                $env:PATH = $script:preflightPath
            }
            It 'preflights <Entry> with <Engine> without changing fixture files' -ForEach @(
                @{Entry = 'Get-BootstrapAndRun.ps1'; Engine = 'pwsh.exe'; Flag = '-Plan' },
                @{Entry = 'Get-BootstrapAndRun.ps1'; Engine = 'powershell.exe'; Flag = '-Preflight' },
                @{Entry = 'Start-SystemBootstrap.ps1'; Engine = 'powershell.exe'; Flag = '-Preflight' },
                @{Entry = 'Start-SystemSetup.ps1'; Engine = 'pwsh.exe'; Flag = '-Preflight' }
            ) {
                $config = New-TestConfiguration
                $before = @(Get-ChildItem $TestDrive -Recurse -File | ForEach-Object { "$($_.FullName):$((Get-FileHash -LiteralPath $_.FullName).Hash)" })
                $output = & $Engine -NoProfile -File (Join-Path $repo $Entry) $Flag -NonInteractive -ConfigurationPath $config.ConfigurationPath -ScriptsRoot $config.Root
                $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
                $plan = $output -join "`n" | ConvertFrom-Json
                $plan.ReadOnly | Should -BeTrue
                $plan.Ready | Should -BeTrue
                $after = @(Get-ChildItem $TestDrive -Recurse -File | ForEach-Object { "$($_.FullName):$((Get-FileHash -LiteralPath $_.FullName).Hash)" })
            ($after -join "`n") | Should -Be ($before -join "`n")
            }
            It 'keeps verbose preflight strictly JSON with <Engine> for <Entry>' -ForEach @(
                @{ Entry = 'Get-BootstrapAndRun.ps1'; Engine = 'powershell.exe' },
                @{ Entry = 'Get-BootstrapAndRun.ps1'; Engine = 'pwsh.exe' },
                @{ Entry = 'Start-SystemBootstrap.ps1'; Engine = 'powershell.exe' },
                @{ Entry = 'Start-SystemSetup.ps1'; Engine = 'pwsh.exe' }
            ) {
                $config = New-TestConfiguration
                $oldLevel = $env:SYSTEM_LOGGING_LEVEL
                try {
                    $env:SYSTEM_LOGGING_LEVEL = 'VERBOSE'
                    $output = & $Engine -NoProfile -File (Join-Path $repo $Entry) -Preflight -Verbose -NonInteractive -ConfigurationPath $config.ConfigurationPath -ScriptsRoot $config.Root
                    $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
                    $text = $output -join "`n"
                    $text.TrimStart().StartsWith('{') | Should -BeTrue
                    $text | Should -Not -Match 'VERBOSE:|===|Summary:'
                    $plan = $text | ConvertFrom-Json
                    $plan.ReadOnly | Should -BeTrue
                    $plan.Ready | Should -BeTrue
                } finally {
                    $env:SYSTEM_LOGGING_LEVEL = $oldLevel
                }
            }
            It 'returns validation exit code 2 for an invalid launcher configuration without provisioning' {
                $path = Join-Path $TestDrive 'invalid.json'
                Set-Content $path '{}'
                $null = & pwsh.exe -NoProfile -File "$repo\Get-BootstrapAndRun.ps1" -Plan -ConfigurationPath $path -ScriptsRoot $TestDrive 2>&1
                $LASTEXITCODE | Should -Be 2
            }
        }
    }
}
