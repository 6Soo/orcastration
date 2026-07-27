$ErrorActionPreference = 'Stop'
$modulePath = Join-Path $PSScriptRoot 'Orchestrator.Core.psm1'
$supervisorPath = Join-Path $PSScriptRoot 'supervisor.ps1'

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw "SUPERVISOR REGRESSION FAILED: $Message" }
}

Import-Module $modulePath -Force

# A native process that never responds must be killed within the configured
# bound instead of blocking the liveness supervisor.
$powershellPath = (Get-Command 'powershell.exe' -ErrorAction Stop).Source
$bounded = Invoke-BoundedCommand $powershellPath @(
    '-NoProfile', '-NonInteractive', '-Command', "Start-Sleep -Seconds 5; Write-Output '{}'"
) 250
Assert ($bounded.timedOut -eq $true) 'hung command is reported as timed out'
Assert ($bounded.durationMilliseconds -lt 4000) 'hung command is terminated within a bounded interval'

# Model-provider fixture: this script behaves like a codex executable that
# never returns. The same bounded runner used by Invoke-SolVerdict must contain
# it without treating timeout as a run-state transition.
$hungCodexFixture = Join-Path $PSScriptRoot 'fixtures\hung-codex.ps1'
$hungCodex = Invoke-BoundedCommand $hungCodexFixture @('exec', '--json', 'fixture prompt') 250
Assert ($hungCodex.timedOut -eq $true) 'hung codex fixture is reported as timed out'
Assert ($hungCodex.exitCode -eq $null) 'hung codex fixture has no fabricated exit code'

# The source ordering is a durable contract: terminal local state is checked
# before Get-Observation can issue task-list or terminal-list RPCs.
$supervisorText = Get-Content -LiteralPath $supervisorPath -Raw -Encoding UTF8
$loopIndex = $supervisorText.LastIndexOf('while ($true)', [StringComparison]::OrdinalIgnoreCase)
$loopText = $supervisorText.Substring($loopIndex)
$terminalIndex = $loopText.IndexOf("state.status -in @('completed'", [StringComparison]::OrdinalIgnoreCase)
$snapshotIndex = $loopText.IndexOf('$observation = Get-Observation', [StringComparison]::OrdinalIgnoreCase)
Assert ($terminalIndex -ge 0) 'terminal preflight exists in supervisor loop'
Assert ($snapshotIndex -gt $terminalIndex) 'terminal preflight precedes all Orca snapshots'
Assert ($supervisorText -match 'verdictTimeoutSeconds') 'Sol verdict uses its configured timeout'
Assert ($supervisorText -match 'Invoke-BoundedCommand \$codexCommand') 'Sol verdict runs through the bounded process helper'
Assert ($supervisorText -match "verdict = 'unavailable'") 'timed-out Sol verdict is recorded as unavailable'
$tokens = $null
$parseErrors = $null
$supervisorAst = [Management.Automation.Language.Parser]::ParseFile(
    $supervisorPath, [ref]$tokens, [ref]$parseErrors
)
Assert (@($parseErrors).Count -eq 0) 'supervisor parses for function-level safety inspection'
$solFunction = @($supervisorAst.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Invoke-SolVerdict'
}, $true))[0]
Assert ($null -ne $solFunction) 'Invoke-SolVerdict exists'
Assert ($solFunction.Extent.Text -notmatch 'Set-RunTerminalState') 'Sol invocation and timeout cannot mutate run state'

# Dynamic contract: remove Orca from PATH and prove a completed run still exits.
$previousAppData = $env:APPDATA
$previousPath = $env:PATH
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('orca-supervisor-regression-' + [guid]::NewGuid().ToString('N'))
try {
    $env:APPDATA = $testRoot
    $env:PATH = ''
    $runId = 'run-terminal-no-cli'
    $runPath = Get-RunPath $runId
    New-Item -ItemType Directory -Path (Join-Path $runPath 'reports') -Force | Out-Null
    Write-JsonAtomic (Join-Path $runPath 'state.json') ([ordered]@{
        schemaVersion = 1
        runId = $runId
        status = 'completed'
        phase = 'completed'
        stopRequested = $false
        updatedAt = Get-UtcNow
        requirementsRevision = 1
        tasks = @()
        coordinatorProcessId = $null
    })
    $started = Get-Date
    & $supervisorPath -RunId $runId
    Assert (((Get-Date) - $started).TotalSeconds -lt 3) 'terminal run exits without waiting for Orca CLI'
    $events = Get-Content -LiteralPath (Join-Path $runPath 'events.jsonl') -Raw -Encoding UTF8
    Assert ($events -match '"snapshotSkipped":true') 'terminal exit records that snapshots were skipped'
} finally {
    $env:APPDATA = $previousAppData
    $env:PATH = $previousPath
    $resolvedRoot = [IO.Path]::GetFullPath($testRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolvedRoot.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedRoot).StartsWith('orca-supervisor-regression-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolvedRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Output 'All supervisor regression tests passed.'
