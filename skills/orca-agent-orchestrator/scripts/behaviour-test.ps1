# Behaviour tests for orca-agent-orchestrator.
#
# self-test.ps1 and regression-test.ps1 assert mostly on source TEXT pulled from the AST.
# That style cannot catch defects whose only symptom is runtime behaviour: the
# $LASTEXITCODE shadowing bug satisfied a `-match '\$LASTEXITCODE'` assertion while making
# every Orca call fail, and the declared-but-ignored config keys were asserted as correct
# values that production code never read. These tests execute the code instead.
#
# Run directly, or via self-test.ps1 which invokes it last.

[CmdletBinding()]
param(
    [string]$ScriptsPath
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($ScriptsPath)) {
    $ScriptsPath = Split-Path -Parent $MyInvocation.MyCommand.Path
}
$coordinatorPath = Join-Path $ScriptsPath 'coordinator.ps1'
$modulePath = Join-Path $ScriptsPath 'Orchestrator.Core.psm1'
$supervisorPath = Join-Path $ScriptsPath 'supervisor.ps1'
$orchestratePath = Join-Path $ScriptsPath 'orchestrate.ps1'

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw "BEHAVIOUR ASSERTION FAILED: $Message" }
}

function Get-FunctionText([string]$Path, [string]$Name) {
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    Assert (@($errors).Count -eq 0) "$([IO.Path]::GetFileName($Path)) parses without errors"
    $function = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $Name
    }, $true))[0]
    Assert ($null -ne $function) "function $Name exists"
    return $function.Extent.Text
}

function Get-SourceText([string]$Path) {
    return [IO.File]::ReadAllText($Path, [Text.UTF8Encoding]::new($false))
}

Import-Module $modulePath -Force

# --- Native capture: exit-code visibility and stderr isolation ----------------
# Assigning $LASTEXITCODE inside a function creates a local that shadows the global the
# engine writes, so the code reads back as $null and every call looks like a failure.
# Merging native stderr with 2>&1 while ErrorActionPreference is 'Stop' terminates even
# when the process exits 0.
$ErrorActionPreference = 'Stop'
$success = Invoke-NativeCapture 'cmd.exe' @('/c', 'echo {"ok":true,"result":{"terminal":{"handle":"term_abc"}}}& echo warn 1>&2& exit 0')
Assert ($success.exitCode -eq 0) 'exit code 0 is observed through the global automatic variable'
Assert ($success.stderr -eq 'warn') 'stderr is captured out of band'
Assert ((($success.stdout | ConvertFrom-Json).ok) -eq $true) 'stdout stays parseable JSON despite stderr noise'
Assert ((($success.stdout | ConvertFrom-Json).result.terminal.handle) -eq 'term_abc') 'the nested RPC payload survives capture'

$failure = Invoke-NativeCapture 'cmd.exe' @('/c', 'echo boom 1>&2& exit 9')
Assert ($failure.exitCode -eq 9) 'a non-zero native exit code is detected'
Assert ($failure.stderr -eq 'boom') 'failure stderr is preserved for the audit log'
Assert ($ErrorActionPreference -eq 'Stop') 'ErrorActionPreference is restored after the call'

$nativeCaptureText = Get-FunctionText $modulePath 'Invoke-NativeCapture'
Assert (-not ($nativeCaptureText -match '(?m)^\s*\$LASTEXITCODE\s*=')) 'LASTEXITCODE is never assigned into local scope'
Assert ((Get-FunctionText $coordinatorPath 'Invoke-OrcaJson') -match 'Invoke-NativeCapture') 'Orca calls go through the tested capture primitive'

# --- Bounded command: exit-code fidelity and fail-closed launch --------------
# powershell.exe reports only its own 0/1 success, so the child code must be forwarded.
# A bare `exit $LASTEXITCODE` is not enough: on a failed launch nothing sets it and
# `exit $null` yields 0, which would turn a failure into success.
foreach ($code in 0, 2, 7, 255) {
    $bounded = Invoke-BoundedCommand 'C:\Windows\System32\cmd.exe' @('/c', "exit $code") 30000
    Assert (-not $bounded.timedOut) "a fast command is not reported as timed out (exit $code)"
    Assert ([string]$bounded.exitCode -eq [string]$code) "bounded command reports target exit $code verbatim"
}
$badLaunch = Invoke-BoundedCommand 'C:\Windows\System32\definitely-not-real.exe' @('x') 30000
Assert ($badLaunch.exitCode -ne 0) 'a failed launch never reports success'
Assert (([string]$badLaunch.stderr).Length -gt 0) 'a failed launch surfaces a reason'
$noisy = Invoke-BoundedCommand 'C:\Windows\System32\cmd.exe' @('/c', 'echo {"ok":true}& echo warn 1>&2& exit 0') 30000
Assert ($noisy.exitCode -eq 0) 'stderr noise on a successful bounded command stays success'
Assert ((($noisy.stdout | ConvertFrom-Json).ok) -eq $true) 'bounded stdout stays parseable JSON'

# --- Windows argument quoting -------------------------------------------------
# Start-Process -ArgumentList joins array elements without adding the quoting Windows
# needs, so an install path containing a space truncates the -File value at the space and
# the coordinator can never start.
Assert ((Format-NativeArgument 'plain') -eq 'plain') 'an argument without spaces is left alone'
Assert ((Format-NativeArgument 'two words') -eq '"two words"') 'an argument with a space is quoted'
Assert ((Format-NativeArgument 'C:\path with space\') -eq '"C:\path with space\\"') 'a trailing backslash is doubled inside quotes'
$commandLine = Format-NativeCommandLine @('-File', 'C:\a b\c.ps1', '-RunId', 'r1')
Assert ($commandLine -eq '-File "C:\a b\c.ps1" -RunId r1') 'a command line quotes only what needs quoting'
$orchestrateText = Get-SourceText $orchestratePath
Assert ((([regex]::Matches($orchestrateText, 'Format-NativeCommandLine')).Count) -ge 2) 'both the coordinator and supervisor launches are quoted'

# --- Prompt classification ---------------------------------------------------
# [string]$State.prompt.Length casts the Int32 length, which makes PowerShell compare
# lexicographically: "1200" -gt "700" is $false, so long prompts were routed to
# single-worker simple mode and skipped adversarial review entirely.
$longPrompt = 'x' * 1200
Assert ((([string]$longPrompt).Length -gt 700)) 'a 1200 character prompt exceeds the simple-mode budget'
$simpleWorkText = Get-FunctionText $coordinatorPath 'Test-SimpleWork'
Assert ($simpleWorkText -match '\(\[string\]\$State\.prompt\)\.Length') 'prompt length is measured on the string'
Assert (-not ($simpleWorkText -match '\[string\]\$State\.prompt\.Length')) 'the Int32 length is never cast to string before comparison'

# --- Configuration is honoured, not merely declared --------------------------
$config = Get-OrchestratorConfig
$livenessPolicy = $config.policy.livenessSupervisor
Assert ($null -ne $livenessPolicy) 'livenessSupervisor policy block exists'
foreach ($key in @('pollIntervalSeconds', 'requiredConsecutiveStalls', 'stallGraceSeconds', 'coordinatorStateStaleSeconds')) {
    Assert ($livenessPolicy.PSObject.Properties[$key]) "livenessSupervisor.$key is present"
    Assert ([int]$livenessPolicy.$key -gt 0) "livenessSupervisor.$key is a positive integer"
}
$workerPolicy = $config.policy.workerLifecycle
Assert ($workerPolicy.PSObject.Properties['noProgressTimeoutSeconds']) 'workerLifecycle.noProgressTimeoutSeconds is present'
Assert ([int]$workerPolicy.noProgressTimeoutSeconds -gt [int]$workerPolicy.heartbeatTimeoutSeconds) 'the no-progress ceiling exceeds the heartbeat budget'

Invoke-Expression (Get-FunctionText $supervisorPath 'Get-LivenessPolicy')
$missingBlock = Get-LivenessPolicy ('{"policy":{}}' | ConvertFrom-Json)
Assert ($missingBlock.pollIntervalSeconds -gt 0) 'a missing policy block never yields a zero poll interval'
Assert ($missingBlock.requiredConsecutiveStalls -ge 2) 'a missing policy block never allows a single-observation stop'
$zeroedBlock = Get-LivenessPolicy ('{"policy":{"livenessSupervisor":{"pollIntervalSeconds":0,"requiredConsecutiveStalls":0}}}' | ConvertFrom-Json)
Assert ($zeroedBlock.pollIntervalSeconds -gt 0) 'an explicit zero poll interval is replaced by a safe default'
Assert ($zeroedBlock.requiredConsecutiveStalls -ge 2) 'an explicit zero stall requirement is replaced by a safe default'

# Values asserted by self-test.ps1 must actually reach a decision point, otherwise the
# suite certifies configuration that production code ignores.
$coordinatorText = Get-SourceText $coordinatorPath
Assert ($coordinatorText -match "concurrency 'implementation'") 'implementation concurrency is read from config'
Assert (-not ($coordinatorText -match '\$offset \+= 3')) 'the implementation batch width is not hardcoded'
Assert ($coordinatorText -match 'maxHighRiskDesignPasses') 'high-risk design passes are read from config'
Assert (-not ($coordinatorText -match '\$pass -le 2')) 'the design pass count is not hardcoded'
Assert ($coordinatorText -match 'CriticalSeverities') 'the severity gate is read from config'
Assert (-not ($coordinatorText -match "severity -in @\('P0', 'P1'\)")) 'the severity list is not hardcoded'
Assert ($coordinatorText -match 'NoProgressTimeoutSeconds \$noProgressTimeoutSeconds') 'Wait-Worker forwards the no-progress ceiling'

# --- Worker watchdog ---------------------------------------------------------
# Orca does not always expose a task heartbeat. Absence of one is not evidence of a dead
# worker, so it must not reuse the short heartbeat budget - otherwise every healthy agent
# is killed a few minutes in.
$now = Get-Date
function New-TestWorker([int]$AgeMinutes, [switch]$Accepted, [int]$HeartbeatAgeMinutes = -1) {
    $worker = [ordered]@{ startedAt = $now.AddMinutes(-$AgeMinutes).ToUniversalTime().ToString('o') }
    if ($Accepted) { $worker.acceptedAt = $now.AddMinutes(-($AgeMinutes - 1)).ToUniversalTime().ToString('o') }
    if ($HeartbeatAgeMinutes -ge 0) { $worker.lastHeartbeatAt = $now.AddMinutes(-$HeartbeatAgeMinutes).ToUniversalTime().ToString('o') }
    [pscustomobject]$worker
}
$runningTask = [pscustomobject]@{ status = 'running' }

$disabled = Get-WorkerWatchdogDecision -Worker (New-TestWorker 45 -Accepted) -Task $runningTask -AcceptanceTimeoutSeconds 60 -HeartbeatTimeoutSeconds 180 -NoProgressTimeoutSeconds 0 -Now $now
Assert (-not $disabled.expired) 'a 45-minute worker without heartbeats is not expired when no-progress is disabled'
$withinCeiling = Get-WorkerWatchdogDecision -Worker (New-TestWorker 45 -Accepted) -Task $runningTask -AcceptanceTimeoutSeconds 60 -HeartbeatTimeoutSeconds 180 -NoProgressTimeoutSeconds 5400 -Now $now
Assert (-not $withinCeiling.expired) 'a 45-minute worker is still inside a 90-minute no-progress ceiling'
$beyondCeiling = Get-WorkerWatchdogDecision -Worker (New-TestWorker 120 -Accepted) -Task $runningTask -AcceptanceTimeoutSeconds 60 -HeartbeatTimeoutSeconds 180 -NoProgressTimeoutSeconds 5400 -Now $now
Assert ($beyondCeiling.expired -and $beyondCeiling.reason -eq 'worker-no-progress-timeout') 'a 2-hour worker exceeds the no-progress ceiling'
$neverAccepted = Get-WorkerWatchdogDecision -Worker (New-TestWorker 5) -Task ([pscustomobject]@{ status = 'queued' }) -AcceptanceTimeoutSeconds 60 -HeartbeatTimeoutSeconds 180 -NoProgressTimeoutSeconds 5400 -Now $now
Assert ($neverAccepted.expired -and $neverAccepted.reason -eq 'worker-acceptance-timeout') 'a never-accepted worker still expires on acceptance'
$confirmedWorker = New-TestWorker 5
$confirmedWorker | Add-Member -NotePropertyName dispatchId -NotePropertyValue 'ctx-confirmed'
$confirmedWorker | Add-Member -NotePropertyName terminal -NotePropertyValue 'term-confirmed'
$confirmedDispatch = Get-WorkerWatchdogDecision -Worker $confirmedWorker -Task ([pscustomobject]@{ status = 'dispatched'; dispatch_id = 'ctx-confirmed'; assignee_handle = 'term-confirmed' }) -AcceptanceTimeoutSeconds 60 -HeartbeatTimeoutSeconds 180 -NoProgressTimeoutSeconds 5400 -Now $now
Assert ($confirmedDispatch.accepted -and -not $confirmedDispatch.expired) 'matching Orca dispatch and assignee is worker acceptance'
$wrongDispatch = Get-WorkerWatchdogDecision -Worker $confirmedWorker -Task ([pscustomobject]@{ status = 'dispatched'; dispatch_id = 'ctx-other'; assignee_handle = 'term-confirmed' }) -AcceptanceTimeoutSeconds 60 -HeartbeatTimeoutSeconds 180 -NoProgressTimeoutSeconds 5400 -Now $now
Assert ($wrongDispatch.expired -and $wrongDispatch.reason -eq 'worker-acceptance-timeout') 'unrelated dispatched task is not worker acceptance'
$staleHeartbeat = Get-WorkerWatchdogDecision -Worker (New-TestWorker 45 -Accepted -HeartbeatAgeMinutes 10) -Task ([pscustomobject]@{ status = 'running'; lastHeartbeatAt = $now.AddMinutes(-10).ToUniversalTime().ToString('o') }) -AcceptanceTimeoutSeconds 60 -HeartbeatTimeoutSeconds 180 -NoProgressTimeoutSeconds 5400 -Now $now
Assert ($staleHeartbeat.expired -and $staleHeartbeat.reason -eq 'worker-heartbeat-timeout') 'a stale heartbeat still expires on the heartbeat budget'

# The watchdog call inside Get-RunLivenessDecision used positional binding, so inserting
# an [int] parameter in fifth place pushed a [datetime] into it.
$healthyState = [pscustomobject]@{
    status = 'running'; phase = 'implementing'; stopRequested = $false
    updatedAt = $now.ToUniversalTime().ToString('o')
    coordinatorHeartbeatAt = $now.ToUniversalTime().ToString('o')
    tasks = @([pscustomobject]@{
        taskId = 't1'; terminal = 'term_1'
        startedAt = $now.AddMinutes(-45).ToUniversalTime().ToString('o')
        acceptedAt = $now.AddMinutes(-44).ToUniversalTime().ToString('o')
    })
}
$liveness = Get-RunLivenessDecision -State $healthyState -CoordinatorAlive $true `
    -TaskById @{ 't1' = $runningTask } `
    -TerminalByHandle @{ 'term_1' = [pscustomobject]@{ handle = 'term_1' } } `
    -NoProgressTimeoutSeconds 5400 -Now $now
Assert ($liveness.action -eq 'none') 'a healthy 45-minute worker produces no supervisor action'

# --- Coordinator lifecycle guards -------------------------------------------
# The supervisor can move a run to needs-user or failed without setting stopRequested.
# Without consulting terminal status the coordinator keeps creating workers and can open a
# pull request under an already-terminal run.
Assert ((Get-FunctionText $coordinatorPath 'Test-StopRequested') -match 'Test-TerminalRunStatus') 'a terminal run status stops the coordinator'
# Sort-Object Name is lexical, so past revision 9 steering applied as 1, 10, 11, 2.
Assert (-not ($coordinatorText -match "Filter '\*\.json' \| Sort-Object Name")) 'steering no longer sorts lexically'
Assert ($coordinatorText -match 'Sort-Object revision') 'steering sorts by numeric revision'
# Only completed/done may succeed; a cancelled task used to fall through to success.
Assert ($coordinatorText -match "status -in @\('failed', 'cancelled'\)") 'a cancelled task is treated as a failure'
# A report omitting requirementsRevision read as 0, which is always older than the current
# revision, so Invoke-Role restarted the worker forever - one Orca terminal per attempt.
Assert ($coordinatorText -match 'reportRevision -gt 0 -and \$reportRevision -lt') 'a missing report revision is not perpetual staleness'
Assert ($coordinatorText -match 'maxStaleRestartsPerRole') 'the stale-restart loop has a configured budget'
Assert (-not ((Get-FunctionText $coordinatorPath 'Invoke-Role') -match 'while \(\$true\)')) 'Invoke-Role does not loop forever'

# --- Reporting survives agent-authored files --------------------------------
# Worker reports are written by LLM agents, so any field may be absent. Under StrictMode a
# bare property read throws, which would take down New-Summary and with it
# `orchestrate.ps1 status`.
$previousAppData = $env:APPDATA
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('orca-behaviour-' + [guid]::NewGuid().ToString('N'))
try {
    $env:APPDATA = $testRoot
    function New-ReportCase([string]$Id, [object]$Report, [bool]$WithFallback) {
        $runPath = Get-RunPath $Id
        New-Item -ItemType Directory -Path (Join-Path $runPath 'reports') -Force | Out-Null
        $state = [ordered]@{ schemaVersion = 1; runId = $Id; status = 'failed'; phase = 'failed'; requirementsRevision = 1; updatedAt = (Get-UtcNow) }
        if ($WithFallback) { $state.fallbackHistory = @() }
        Write-JsonAtomic (Join-Path $runPath 'state.json') $state
        if ($Report) { Write-JsonAtomic (Join-Path $runPath 'reports\r1.json') $Report }
    }
    $partialCases = @(
        @{ id = 'b-full';    desc = 'a complete report';        rep = [ordered]@{ schemaVersion = 1; role = 'design.primary'; actualModel = 'opus'; status = 'success'; summary = 'ok'; requirementsRevision = 1; usage = [ordered]@{ inputTokens = 100; outputTokens = 50; source = 'provider-json' } }; fb = $true }
        @{ id = 'b-nousage'; desc = 'a report without usage';   rep = [ordered]@{ schemaVersion = 1; role = 'design.primary'; actualModel = 'opus'; status = 'success'; summary = 'partial'; requirementsRevision = 1 }; fb = $true }
        @{ id = 'b-norev';   desc = 'a report without revision'; rep = [ordered]@{ schemaVersion = 1; role = 'x'; actualModel = 'opus'; status = 'success'; summary = 's'; usage = [ordered]@{ inputTokens = 1; outputTokens = 1; source = 'p' } }; fb = $true }
        @{ id = 'b-nofb';    desc = 'state without fallback';   rep = [ordered]@{ schemaVersion = 1; role = 'x'; actualModel = 'opus'; status = 'success'; summary = 's'; requirementsRevision = 1; usage = [ordered]@{ inputTokens = 1; outputTokens = 1; source = 'p' } }; fb = $false }
        @{ id = 'b-nosum';   desc = 'a report without summary'; rep = [ordered]@{ schemaVersion = 1; role = 'x'; actualModel = 'opus'; status = 'success'; requirementsRevision = 1; usage = [ordered]@{ inputTokens = 1; outputTokens = 1; source = 'p' } }; fb = $true }
        @{ id = 'b-bare';    desc = 'a nearly empty report';    rep = [ordered]@{ schemaVersion = 1 }; fb = $true }
    )
    foreach ($case in $partialCases) {
        New-ReportCase $case.id $case.rep $case.fb
        $summaryPath = New-Summary $case.id
        Assert (Test-Path -LiteralPath $summaryPath) "New-Summary survives $($case.desc)"
    }

    # A malformed agent-authored report must never make the run unobservable.
    $brokenRun = Get-RunPath 'b-broken'
    New-Item -ItemType Directory -Path (Join-Path $brokenRun 'reports') -Force | Out-Null
    Write-JsonAtomic (Join-Path $brokenRun 'state.json') ([ordered]@{ schemaVersion = 1; runId = 'b-broken'; status = 'failed'; phase = 'failed'; requirementsRevision = 1; fallbackHistory = @(); updatedAt = (Get-UtcNow) })
    Set-Content -LiteralPath (Join-Path $brokenRun 'reports\broken.json') -Value '{ not json' -Encoding UTF8
    $statusResult = & $orchestratePath status -RunId 'b-broken' | ConvertFrom-Json
    Assert ($statusResult.state.status -eq 'failed') 'status still reports run state despite a malformed report'

    # `start` writes queued state before it records the coordinator PID; a reap inside that
    # window must not fail a run that is launching normally.
    foreach ($case in @(
        @{ id = 'b-young'; ageSeconds = 5;    expected = 'queued' },
        @{ id = 'b-old';   ageSeconds = 3600; expected = 'failed' }
    )) {
        $runPath = Get-RunPath $case.id
        New-Item -ItemType Directory -Path $runPath -Force | Out-Null
        Write-JsonAtomic (Join-Path $runPath 'state.json') ([ordered]@{
            schemaVersion = 1; runId = $case.id; status = 'queued'; phase = 'queued'
            stopRequested = $false; coordinatorProcessId = $null; error = $null
            createdAt = ([DateTime]::UtcNow.AddSeconds(-$case.ageSeconds).ToString('o'))
            tasks = @(); fallbackHistory = @(); requirementsRevision = 1; updatedAt = (Get-UtcNow)
        })
    }
    & $orchestratePath reap | Out-Null
    Assert ((Read-JsonFile (Join-Path (Get-RunPath 'b-young') 'state.json')).status -eq 'queued') 'reap leaves a run that is still starting up'
    Assert ((Read-JsonFile (Join-Path (Get-RunPath 'b-old') 'state.json')).status -eq 'failed') 'reap fails a long-dead PID-less run'

    # Set-RunTerminalState is the failure-reporting path; it must not fail on a state file
    # that lacks the keys it writes.
    $minimalRun = Get-RunPath 'b-minimal'
    New-Item -ItemType Directory -Path $minimalRun -Force | Out-Null
    Write-JsonAtomic (Join-Path $minimalRun 'state.json') ([ordered]@{ runId = 'b-minimal'; status = 'running'; phase = 'designing'; updatedAt = (Get-UtcNow) })
    Set-RunTerminalState 'b-minimal' 'failed' 'boom' | Out-Null
    $afterTerminal = Read-JsonFile (Join-Path $minimalRun 'state.json')
    Assert ($afterTerminal.status -eq 'failed') 'a state file without an error key can still be marked failed'
    Assert ($afterTerminal.error -eq 'boom') 'the error message is recorded'
} finally {
    $env:APPDATA = $previousAppData
    $resolvedTempRoot = [IO.Path]::GetFullPath($testRoot)
    if ([IO.Path]::GetFileName($resolvedTempRoot).StartsWith('orca-behaviour-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# --- Atomic state writes -----------------------------------------------------
# Move-Item -Force is a delete-then-create, not an atomic replace. When anything briefly
# held the destination it reported "Cannot create a file when that file already exists"
# and abandoned the temp file in the run directory. A real run died exactly this way.
$moduleText = Get-SourceText $modulePath
# Anchored on the old statement's tail: -match is case-insensitive, so a bare
# "Move-Item -LiteralPath $temp" also matches inside "Remove-Item -LiteralPath $temp".
Assert (-not ($moduleText -match 'Move-Item -LiteralPath \$temp -Destination')) 'state writes no longer use Move-Item'
Assert ($moduleText -match '\[IO\.File\]::Replace') 'state writes use a single atomic replace'
Assert ($moduleText -match '\[NullString\]::Value') 'the Replace backup argument is [NullString]::Value, since $null is rejected'

$writeDir = Join-Path ([IO.Path]::GetTempPath()) ('orca-wja-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $writeDir -Force | Out-Null
try {
    $writeTarget = Join-Path $writeDir 'state.json'
    Write-JsonAtomic $writeTarget ([ordered]@{ first = $true })
    Write-JsonAtomic $writeTarget ([ordered]@{ second = $true })
    Assert ($null -ne (Read-JsonFile $writeTarget).PSObject.Properties['second']) 'replacing an existing state file works'

    $handle = [IO.File]::Open($writeTarget, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    $blocked = $null
    try { Write-JsonAtomic $writeTarget ([ordered]@{ third = $true }) } catch { $blocked = $_.Exception.Message }
    $handle.Close()
    $handle.Dispose()
    Assert ($null -ne $blocked) 'a locked destination surfaces an error instead of silently losing state'
    Assert ($blocked -notmatch 'already exists') 'the error names the real cause rather than "already exists"'
    Assert (@(Get-ChildItem $writeDir -Force -Filter '*.tmp').Count -eq 0) 'a failed write leaves no temp file behind'

    Write-JsonAtomic $writeTarget ([ordered]@{ fourth = $true })
    Assert ($null -ne (Read-JsonFile $writeTarget).PSObject.Properties['fourth']) 'writes resume once the lock is released'
} finally {
    if ([IO.Path]::GetFileName($writeDir).StartsWith('orca-wja-', [StringComparison]::Ordinal)) {
        [IO.Directory]::Delete($writeDir, $true)
    }
}

# --- Source encoding ---------------------------------------------------------
# PowerShell 5.1 decodes a BOM-less .ps1 with the machine's ANSI code page (cp949 here).
# That once corrupted hardcoded Korean keywords into an invalid regex and killed a run
# with "Quantifier {x,y} following nothing". A BOM makes every file decode as UTF-8
# regardless of the code page, so non-ASCII text is safe to use again.
foreach ($sourceFile in @(Get-ChildItem $ScriptsPath -Recurse -File | Where-Object { $_.Extension -in '.ps1', '.psm1' })) {
    $bytes = [IO.File]::ReadAllBytes($sourceFile.FullName)
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    Assert $hasBom "$($sourceFile.Name) starts with a UTF-8 BOM"
}
$configBytes = [IO.File]::ReadAllBytes((Get-ConfigPath))
Assert ($configBytes.Length -ge 3 -and $configBytes[0] -eq 0xEF -and $configBytes[1] -eq 0xBB -and $configBytes[2] -eq 0xBF) 'the configuration file starts with a UTF-8 BOM'
# Built from code points so this assertion cannot itself be corrupted by a bad decode.
$expectedUnavailable = -join ([char]0xBBF8, [char]0xC81C, [char]0xACF5)
Assert ((Get-OrchestratorConfig).reporting.agyUnavailableLabel -eq $expectedUnavailable) 'the non-ASCII config label round-trips exactly'
$complexKeywords = @((Get-OrchestratorConfig).policy.simpleMode.complexKeywords)
$expectedParallel = -join ([char]0xBCD1, [char]0xB82C)
Assert ($complexKeywords -contains $expectedParallel) 'non-ASCII complex keywords round-trip exactly'

Write-Output 'All orchestrator behaviour tests passed.'
# Invoke-NativeCapture and Invoke-BoundedCommand deliberately leave the observed exit code
# in $global:LASTEXITCODE. Reset it so a passing run does not report failure.
$global:LASTEXITCODE = 0
