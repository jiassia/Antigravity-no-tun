$ErrorActionPreference='Stop'
$WarningPreference='Continue'
$tempBase=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')+'\'
$testRoot=Join-Path $tempBase ('antigravity-gui-restart-test-'+[guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $testRoot | Out-Null

try {
    # Load only the function under test. The fixture must never start the real GUI.
    $repoRoot=Split-Path $PSScriptRoot -Parent
    $source=Join-Path $repoRoot ('Antigravity'+[char]0x4f18+[char]0x5316+'.ps1')
    $tokens=$null; $errors=$null
    $tree=[Management.Automation.Language.Parser]::ParseFile($source,[ref]$tokens,[ref]$errors)
    if ($errors.Count) { throw ('Launcher source could not be parsed: '+$errors[0].Message) }
    $definition=$tree.Find({param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Start-Gui'},$true)
    if (-not $definition) { throw 'Start-Gui was not found.' }
    Invoke-Expression $definition.Extent.Text

    if ('AgyProxy.DetachedProcess' -as [type]) { throw 'The process stub must be loaded in a fresh PowerShell process.' }
    Add-Type -TypeDefinition @'
namespace AgyProxy {
    public static class DetachedProcess {
        public static int CallCount;
        public static string Executable;
        public static string Arguments;
        public static string WorkingDirectory;
        public static int Start(string executable, string arguments, string workingDirectory) {
            CallCount++;
            Executable = executable;
            Arguments = arguments;
            WorkingDirectory = workingDirectory;
            return 24680;
        }
        public static void Reset() {
            CallCount = 0;
            Executable = null;
            Arguments = null;
            WorkingDirectory = null;
        }
    }
}
'@

    $script:Root=$testRoot
    $script:Gui=Join-Path $testRoot 'Antigravity.exe'
    $script:Proxy='http://127.0.0.1:45321'
    $script:ShortcutId=0
    $fixtureDir=Join-Path $testRoot 'launcher-src'
    New-Item -ItemType Directory -Path $fixtureDir | Out-Null
    [IO.File]::WriteAllText((Join-Path $fixtureDir 'GuiSession.ps1'),@'
function Get-AntigravityGuiProcesses($ExecutablePath) {
    $script:Events+=@('processes')
    if ($script:MockMain) { return $script:MockMain }
}
function Stop-AntigravityGuiForRestart($Process) {
    $script:Events+=@('stop')
    $script:StopCalls++
    $script:StoppedProcess=$Process
    if ($script:StopThrows) { throw 'fixture stop failure details' }
    return $script:CapturedSession
}
function Wait-AntigravityGuiExit($ExecutablePath) {
    $script:Events+=@('wait')
    $script:WaitCalls++
    $script:WaitPath=$ExecutablePath
    return $script:WaitResult
}
function Restore-AntigravityGuiSession($Snapshot, $ExecutablePath) {
    $script:Events+=@('restore')
    $script:RestoreCalls++
    $script:RestoredSnapshot=$Snapshot
    $script:RestorePath=$ExecutablePath
}
'@)
    $priorPath=Join-Path $testRoot 'prior.json'
    $freshPath=Join-Path $testRoot 'fresh.json'
    [IO.File]::WriteAllText($priorPath,'{"marker":"prior","verified":true}')
    [IO.File]::WriteAllText($freshPath,'{"marker":"fresh","verified":true}')
    $priorContents=[IO.File]::ReadAllText($priorPath)

    function Read-State { return $script:TestState }
    function Save-State($State) {
        $script:Events+=@('save')
        # Record values at each persistence point, not a reference to the mutable state.
        $script:SavedStates+=@([pscustomobject]@{
            pendingGuiSession=$State.pendingGuiSession
            guiProcessId=$State.guiProcessId
            guiDetachedOutput=$State.guiDetachedOutput
            guiSessionVersion=$State.guiSessionVersion
        })
    }
    function Reset-Fixture {
        $script:TestState=[pscustomobject]@{
            shortcuts=@([pscustomobject]@{id=0;arguments='--proxy-server="http://old:1" --folder-uri "file:///C:/folder with spaces"'})
            pendingGuiSession=$null
            guiProcessId=12345
            guiDetachedOutput=0
            guiSessionVersion=0
        }
        $script:MockMain=[pscustomobject]@{ProcessId=12345;CommandLine='Antigravity.exe --old';ExecutablePath=$script:Gui}
        $script:CapturedSession=[pscustomobject]@{marker='fresh';verified=$true;backupPath=$freshPath}
        $script:StopThrows=$false; $script:WaitResult=$true
        $script:StopCalls=0; $script:WaitCalls=0; $script:RestoreCalls=0
        $script:StoppedProcess=$null; $script:WaitPath=$null; $script:RestoredSnapshot=$null; $script:RestorePath=$null
        $script:Events=@(); $script:SavedStates=@(); $script:Changes=@()
        [AgyProxy.DetachedProcess]::Reset()
    }
    function Assert-Result($Output,[bool]$Expected,[string]$Case) {
        $results=@($Output | Where-Object { $_ -is [bool] })
        $unexpected=@($Output | Where-Object { $_ -isnot [bool] -and $_ -isnot [Management.Automation.WarningRecord] })
        if ($results.Count -ne 1 -or $results[0] -ne $Expected -or $unexpected.Count) {
            throw ($Case+': Start-Gui did not return exactly one expected Boolean result.')
        }
    }
    function Assert-Wait([string]$Case,[bool]$ExpectStop=$true) {
        if ($script:WaitCalls -ne 1 -or $script:WaitPath -ne $script:Gui) {
            throw ($Case+': restart did not wait on the GUI executable path.')
        }
        if ($ExpectStop -and ($script:StopCalls -ne 1 -or $script:StoppedProcess -ne $script:MockMain -or
            [array]::IndexOf($script:Events,'stop') -ge [array]::IndexOf($script:Events,'wait'))) {
            throw ($Case+': restart did not stop the selected GUI before waiting.')
        }
        if (-not $ExpectStop -and $script:StopCalls -ne 0) {
            throw ($Case+': restart captured another snapshot while recovery was pending.')
        }
    }
    function Assert-NoLaunchOrPidChanges([string]$Case) {
        if ([AgyProxy.DetachedProcess]::CallCount -ne 0 -or $script:RestoreCalls -ne 0 -or
            $script:TestState.guiProcessId -ne 12345 -or $script:TestState.guiDetachedOutput -ne 0 -or
            $script:TestState.guiSessionVersion -ne 0 -or $script:Changes.Count -ne 0) {
            throw ($Case+': deferral launched the GUI, restored a session, or changed launch tracking.')
        }
        foreach ($saved in $script:SavedStates) {
            if ($saved.guiProcessId -ne 12345 -or $saved.guiDetachedOutput -ne 0 -or $saved.guiSessionVersion -ne 0) {
                throw ($Case+': deferral persisted changed launch tracking.')
            }
        }
    }
    function Assert-Launch([string]$Case) {
        if ([AgyProxy.DetachedProcess]::CallCount -ne 1 -or
            [AgyProxy.DetachedProcess]::Executable -ne $script:Gui -or
            [AgyProxy.DetachedProcess]::WorkingDirectory -ne $testRoot -or
            [AgyProxy.DetachedProcess]::Arguments -notlike ('*--proxy-server='+$script:Proxy+'*') -or
            [AgyProxy.DetachedProcess]::Arguments -notlike '*file:///C:/folder with spaces*' -or
            [AgyProxy.DetachedProcess]::Arguments -like '*http://old:1*' -or
            $script:TestState.guiProcessId -ne 24680 -or $script:TestState.guiDetachedOutput -ne 1 -or
            $script:TestState.guiSessionVersion -ne 1 -or
            @($script:SavedStates | Where-Object { $_.guiProcessId -eq 24680 -and $_.guiDetachedOutput -eq 1 -and $_.guiSessionVersion -eq 1 }).Count -eq 0) {
            throw ($Case+': launch arguments or persisted PID tracking were incorrect.')
        }
    }
    function Assert-StopWarning($Output,[string]$Case) {
        $warnings=@($Output | Where-Object { $_ -is [Management.Automation.WarningRecord] })
        if (-not @($warnings | Where-Object { $_.Message -like '*fixture stop failure details*' }).Count) {
            throw ($Case+': the stop failure details were not reported as a warning.')
        }
    }

    # A successful restart restores the newly captured snapshot after the old GUI exits.
    Reset-Fixture
    $output=@(Start-Gui 3>&1)
    Assert-Result $output $true 'restart'
    Assert-Wait 'restart'
    Assert-Launch 'restart'
    if ($script:RestoreCalls -ne 1 -or $script:RestoredSnapshot.marker -ne 'fresh' -or
        $script:RestorePath -ne $script:Gui -or $script:TestState.pendingGuiSession -or
        -not @($script:SavedStates | Where-Object { $_.pendingGuiSession -eq $freshPath }).Count) {
        throw 'Restart did not persist, restore, and clear the captured snapshot.'
    }

    # A previously pending snapshot must be restored before capturing another one.
    Reset-Fixture
    $script:TestState.pendingGuiSession=$priorPath
    $output=@(Start-Gui 3>&1)
    Assert-Result $output $true 'restart with prior snapshot'
    Assert-Wait 'restart with prior snapshot' $false
    Assert-Launch 'restart with prior snapshot'
    if ($script:RestoreCalls -ne 1 -or $script:RestoredSnapshot.marker -ne 'prior' -or
        $script:RestoredSnapshot.backupPath -ne $priorPath -or $script:TestState.pendingGuiSession -or
        @($script:SavedStates | Where-Object { $_.pendingGuiSession -eq $freshPath }).Count -or
        [IO.File]::ReadAllText($priorPath) -cne $priorContents) {
        throw 'Restart replaced or failed to restore the prior pending snapshot.'
    }

    # Deferral must preserve the earlier recovery record and never start a second GUI.
    Reset-Fixture
    $script:TestState.pendingGuiSession=$priorPath
    $script:WaitResult=$false
    $output=@(Start-Gui 3>&1)
    Assert-Result $output $false 'deferred restart'
    Assert-Wait 'deferred restart' $false
    Assert-NoLaunchOrPidChanges 'deferred restart'
    if ($script:TestState.pendingGuiSession -ne $priorPath -or
        @($script:SavedStates | Where-Object { $_.pendingGuiSession -ne $priorPath }).Count -or
        [IO.File]::ReadAllText($priorPath) -cne $priorContents) {
        throw 'Deferral changed the prior pending recovery record.'
    }

    # The first deferral keeps a newly captured recovery record for a later attempt.
    Reset-Fixture
    $script:WaitResult=$false
    $output=@(Start-Gui 3>&1)
    Assert-Result $output $false 'deferred restart with new snapshot'
    Assert-Wait 'deferred restart with new snapshot'
    Assert-NoLaunchOrPidChanges 'deferred restart with new snapshot'
    if ($script:TestState.pendingGuiSession -ne $freshPath -or
        -not @($script:SavedStates | Where-Object { $_.pendingGuiSession -eq $freshPath }).Count) {
        throw 'Deferral did not persist the newly captured snapshot for recovery.'
    }

    # Stop failures warn and still wait; either user decision remains authoritative.
    Reset-Fixture
    $script:StopThrows=$true; $script:WaitResult=$false
    $output=@(Start-Gui 3>&1)
    Assert-Result $output $false 'stop failure with deferral'
    Assert-StopWarning $output 'stop failure with deferral'
    Assert-Wait 'stop failure with deferral'
    Assert-NoLaunchOrPidChanges 'stop failure with deferral'
    if ($script:TestState.pendingGuiSession) {
        throw 'A stop failure followed by deferral recorded a nonexistent snapshot.'
    }

    Reset-Fixture
    $script:StopThrows=$true
    $output=@(Start-Gui 3>&1)
    Assert-Result $output $true 'stop failure followed by exit'
    Assert-StopWarning $output 'stop failure followed by exit'
    Assert-Wait 'stop failure followed by exit'
    Assert-Launch 'stop failure followed by exit'

    # A cold launch does not need the restart prompt or stop operation.
    Reset-Fixture
    $script:MockMain=$null
    $output=@(Start-Gui 3>&1)
    Assert-Result $output $true 'cold launch'
    if ($script:StopCalls -or $script:WaitCalls) { throw 'Cold launch attempted to stop or wait for a GUI.' }
    Assert-Launch 'cold launch'

    Write-Host 'Antigravity GUI restart, deferral, warning, snapshot and cold launch fixtures: passed.'
} finally {
    if (([IO.Path]::GetFullPath($testRoot)).StartsWith($tempBase,[StringComparison]::OrdinalIgnoreCase) -and
        (Test-Path -LiteralPath $testRoot)) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
