[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$RunId
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Orchestrator.Core.psm1') -Force

function Get-RpcItems([object]$Rpc, [string]$CollectionName) {
    if ($null -eq $Rpc) { return @() }
    if ($Rpc.PSObject.Properties['result']) {
        $result = $Rpc.result
        if ($result -and $result.PSObject.Properties[$CollectionName]) { return @($result.$CollectionName) }
        if ($result -is [array]) { return @($result) }
    }
    if ($Rpc.PSObject.Properties[$CollectionName]) { return @($Rpc.$CollectionName) }
    if ($Rpc -is [array]) { return @($Rpc) }
    return @()
}

function Get-LivenessPolicy([object]$Config) {
    $defaults = [ordered]@{ pollIntervalSeconds = 15; snapshotTimeoutSeconds = 10; verdictTimeoutSeconds = 120; requiredConsecutiveStalls = 2; stallGraceSeconds = 30; coordinatorStateStaleSeconds = 300 }
    $policy = $null
    if ($Config.policy.PSObject.Properties['livenessSupervisor']) { $policy = $Config.policy.livenessSupervisor }
    $resolved = [ordered]@{}
    foreach ($key in $defaults.Keys) {
        $value = 0
        if ($policy -and $policy.PSObject.Properties[$key]) { $value = [int]$policy.$key }
        if ($value -le 0) { $value = $defaults[$key] }
        $resolved[$key] = $value
    }
    [pscustomobject]$resolved
}

function Invoke-OrcaRead([string[]]$Arguments, [string]$CollectionName, [int]$TimeoutMilliseconds) {
    try {
        $command = @(Get-Command 'orca' -CommandType Application -ErrorAction Stop)[0]
        $result = Invoke-BoundedCommand $command.Source $Arguments $TimeoutMilliseconds
        if ($result.timedOut) {
            return [pscustomobject]@{
                available = $false; items = @()
                error = "orca $($Arguments -join ' ') timed out after $TimeoutMilliseconds ms"
                timedOut = $true; durationMilliseconds = $result.durationMilliseconds
            }
        }
        if ($result.exitCode -ne 0) {
            throw "orca $($Arguments -join ' ') exited with code $($result.exitCode): $($result.stderr)"
        }
        $rpc = $result.stdout | ConvertFrom-Json
        [pscustomobject]@{
            available = $true; items = @(Get-RpcItems $rpc $CollectionName); error = $null
            timedOut = $false; durationMilliseconds = $result.durationMilliseconds
        }
    } catch {
        [pscustomobject]@{
            available = $false; items = @(); error = $_.Exception.Message
            timedOut = $false; durationMilliseconds = $null
        }
    }
}

function Get-Lookup([object[]]$Items, [string[]]$Names) {
    $lookup = @{}
    foreach ($item in @($Items)) {
        foreach ($name in $Names) {
            $property = $item.PSObject.Properties[$name]
            if ($property -and $property.Value) {
                $lookup[[string]$property.Value] = $item
                break
            }
        }
    }
    $lookup
}

function Get-CoordinatorAlive([object]$State) {
    if (-not $State.coordinatorProcessId) { return $false }
    $process = Get-Process -Id ([int]$State.coordinatorProcessId) -ErrorAction SilentlyContinue
    return [bool]($process -and (Test-CoordinatorProcessIdentity $State $process))
}

function Get-Observation([object]$State, [int]$PreviousStallCount, [AllowNull()][string]$StallFirstObservedAt) {
    $config = Get-OrchestratorConfig
    $workerPolicy = $config.policy.workerLifecycle
    $supervisorPolicy = Get-LivenessPolicy $config
    $snapshotTimeoutMilliseconds = [int]$supervisorPolicy.snapshotTimeoutSeconds * 1000
    $taskSnapshot = Invoke-OrcaRead @('orchestration', 'task-list', '--json') 'tasks' $snapshotTimeoutMilliseconds
    $terminalSnapshot = Invoke-OrcaRead @('terminal', 'list', '--json') 'terminals' $snapshotTimeoutMilliseconds
    $taskLookup = Get-Lookup $taskSnapshot.items @('taskId', 'id')
    $terminalLookup = Get-Lookup $terminalSnapshot.items @('handle', 'terminal')
    $coordinatorAlive = Get-CoordinatorAlive $State
    $decision = Get-RunLivenessDecision `
        -State $State `
        -CoordinatorAlive $coordinatorAlive `
        -TaskById $taskLookup `
        -TerminalByHandle $terminalLookup `
        -PreviousStallCount $PreviousStallCount `
        -AcceptanceTimeoutSeconds ([int]$workerPolicy.acceptanceTimeoutSeconds) `
        -HeartbeatTimeoutSeconds ([int]$workerPolicy.heartbeatTimeoutSeconds) `
        -RequiredConsecutiveStalls ([int]$supervisorPolicy.requiredConsecutiveStalls) `
        -StallGraceSeconds ([int]$supervisorPolicy.stallGraceSeconds) `
        -CoordinatorStateStaleSeconds ([int]$supervisorPolicy.coordinatorStateStaleSeconds) `
        -NoProgressTimeoutSeconds ([int]$workerPolicy.noProgressTimeoutSeconds) `
        -StallFirstObservedAt $StallFirstObservedAt `
        -TaskSnapshotAvailable ([bool]$taskSnapshot.available) `
        -TerminalSnapshotAvailable ([bool]$terminalSnapshot.available)

    [pscustomobject]@{
        at = Get-UtcNow
        runStatus = [string]$State.status
        runPhase = [string]$State.phase
        stopRequested = [bool]$State.stopRequested
        coordinatorProcessId = $State.coordinatorProcessId
        coordinatorAlive = $coordinatorAlive
        coordinatorHeartbeatAt = if ($State.PSObject.Properties['coordinatorHeartbeatAt']) { $State.coordinatorHeartbeatAt } else { $null }
        stateUpdatedAt = $State.updatedAt
        taskSnapshotAvailable = [bool]$taskSnapshot.available
        taskSnapshotError = $taskSnapshot.error
        taskSnapshotTimedOut = [bool]$taskSnapshot.timedOut
        taskSnapshotDurationMilliseconds = $taskSnapshot.durationMilliseconds
        taskCount = @($taskSnapshot.items).Count
        terminalSnapshotAvailable = [bool]$terminalSnapshot.available
        terminalSnapshotError = $terminalSnapshot.error
        terminalSnapshotTimedOut = [bool]$terminalSnapshot.timedOut
        terminalSnapshotDurationMilliseconds = $terminalSnapshot.durationMilliseconds
        terminalCount = @($terminalSnapshot.items).Count
        decision = $decision
    }
}

function Get-UsageValue([object]$Usage, [string[]]$Names) {
    if ($null -eq $Usage) { return $null }
    foreach ($name in $Names) {
        $property = $Usage.PSObject.Properties[$name]
        if ($property -and $null -ne $property.Value) { return [int64]$property.Value }
    }
    return $null
}

function Invoke-SolVerdict([object]$Observation) {
    $config = Get-OrchestratorConfig
    $route = Get-Route $config 'supervisor.liveness'
    $timeoutMilliseconds = (Get-LivenessPolicy $config).verdictTimeoutSeconds * 1000
    $prompt = @"
You are a liveness supervisor, not a quality reviewer. Review only the deterministic
Orca run signals below. Return exactly one JSON object:
{"verdict":"healthy|stalled|stopped|failed|needs-intervention","reason":"brief public rationale","evidence":["observable signal"],"confidence":0.0}
Do not recommend stopping a healthy run. A repeated deterministic stall may justify
needs-intervention, but your verdict alone never authorizes termination.

Signals:
$($Observation | ConvertTo-Json -Depth 20 -Compress)
"@
    $codexCommand = @(Get-Command 'codex' -CommandType Application -ErrorAction Stop)[0]
    $bounded = Invoke-BoundedCommand $codexCommand.Source @(
        'exec',
        '--model', [string]$route.model,
        '-c', "model_reasoning_effort=$($route.effort)",
        '--dangerously-bypass-approvals-and-sandbox',
        '--json',
        $prompt
    ) $timeoutMilliseconds
    if ($bounded.timedOut) {
        throw "Sol liveness verdict timed out after $timeoutMilliseconds ms"
    }
    if ($bounded.exitCode -ne 0) {
        throw "Sol liveness supervisor exited with code $($bounded.exitCode): $($bounded.stderr)"
    }
    $records = [Collections.Generic.List[object]]::new()
    $rawLines = @($bounded.stdout -split "\r?\n" | Where-Object { $_ })
    $agentText = $null
    $usage = $null
    foreach ($line in $rawLines) {
        try {
            $record = ([string]$line) | ConvertFrom-Json
            $records.Add($record)
            if ($record.type -eq 'item.completed' -and $record.item.type -eq 'agent_message') {
                $agentText = [string]$record.item.text
            } elseif ($record.type -eq 'agent_message' -and $record.PSObject.Properties['text']) {
                $agentText = [string]$record.text
            }
            if ($record.PSObject.Properties['usage']) { $usage = $record.usage }
        } catch {}
    }
    if (-not $agentText) { throw 'Sol liveness supervisor returned no agent message.' }
    $match = [regex]::Match($agentText, '\{[\s\S]*\}')
    if (-not $match.Success) { throw 'Sol liveness supervisor returned no JSON verdict.' }
    $verdict = $match.Value | ConvertFrom-Json
    if ([string]$verdict.verdict -notin @('healthy', 'stalled', 'stopped', 'failed', 'needs-intervention')) {
        throw "Invalid Sol liveness verdict: $($verdict.verdict)"
    }
    [pscustomobject]@{
        verdict = $verdict
        usage = [pscustomobject]@{
            inputTokens = Get-UsageValue $usage @('input_tokens', 'inputTokens')
            outputTokens = Get-UsageValue $usage @('output_tokens', 'outputTokens')
            cacheReadTokens = Get-UsageValue $usage @('cached_input_tokens', 'cache_read_input_tokens', 'cacheReadTokens')
            cacheWriteTokens = Get-UsageValue $usage @('cache_write_input_tokens', 'cacheWriteTokens')
            source = if ($usage) { 'codex-jsonl' } else { 'unavailable' }
        }
        raw = @($rawLines | ForEach-Object { [string]$_ })
    }
}

function Write-SupervisorReport(
    [object]$SolResult,
    [object]$Observation,
    [string]$Status = 'success',
    [AllowNull()][string]$ErrorMessage
) {
    $config = Get-OrchestratorConfig
    $route = Get-Route $config 'supervisor.liveness'
    $runPath = Get-RunPath $RunId
    $stamp = Get-Date -Format 'yyyyMMddHHmmssfff'
    $path = Join-Path $runPath "reports\supervisor-$stamp.json"
    $report = [ordered]@{
        schemaVersion = 1
        runId = $RunId
        taskId = $null
        dispatchId = $null
        requirementsRevision = (Read-JsonFile (Join-Path $runPath 'state.json')).requirementsRevision
        provider = $route.provider
        requestedModel = $route.model
        actualModel = $route.model
        role = 'supervisor.liveness'
        status = $Status
        summary = if ($SolResult) {
            "Liveness verdict: $($SolResult.verdict.verdict) - $($SolResult.verdict.reason)"
        } else {
            "Liveness verdict invocation failed: $ErrorMessage"
        }
        rationale = if ($SolResult) {
            [ordered]@{
                conclusion = $SolResult.verdict.reason
                evidence = @($SolResult.verdict.evidence)
                alternatives = @()
                objections = @('An LLM verdict alone cannot stop a run.')
                responses = @('Any action is gated by repeated deterministic signals.')
                decision = [string]$SolResult.verdict.verdict
                confidence = $SolResult.verdict.confidence
            }
        } else {
            [ordered]@{ conclusion = 'Verdict unavailable'; evidence = @(); alternatives = @(); objections = @(); responses = @(); decision = 'no-action'; confidence = 0 }
        }
        issues = @()
        tests = @()
        workItems = @()
        usage = if ($SolResult) { $SolResult.usage } else {
            [ordered]@{ inputTokens = $null; outputTokens = $null; cacheReadTokens = $null; cacheWriteTokens = $null; source = 'unavailable' }
        }
        artifacts = @()
        observation = $Observation
        error = $ErrorMessage
    }
    Write-JsonAtomic $path $report
    return $path
}

$runPath = Get-RunPath $RunId
$stallCount = 0
$stallFirstObservedAt = $null
$lastSignature = ''
try {
    while ($true) {
        $state = Read-JsonFile (Join-Path $runPath 'state.json')
        # Terminal state is local, authoritative, and must be checked before any
        # Orca RPC. This lets the isolated supervisor exit even if the CLI/runtime
        # is unavailable or hung.
        if ($state.stopRequested -or [string]$state.status -in @('completed', 'failed', 'stopped', 'needs-user')) {
            Add-AuditEvent $RunId 'supervisor-observation' @{
                at = Get-UtcNow
                runStatus = [string]$state.status
                stopRequested = [bool]$state.stopRequested
                decision = @{
                    action = 'none'; reason = "run-terminal:$($state.status)"
                    deterministic = $true; stallCount = 0
                }
                snapshotSkipped = $true
            }
            break
        }
        $observation = Get-Observation $state $stallCount $stallFirstObservedAt
        $decision = $observation.decision
        $stallCount = [int]$decision.stallCount
        $stallFirstObservedAt = Get-JsonProperty $decision 'stallFirstObservedAt'
        $signature = "$($decision.action)|$($decision.reason)|$stallCount|taskAvailable=$($observation.taskSnapshotAvailable)|terminalAvailable=$($observation.terminalSnapshotAvailable)"
        if ($signature -ne $lastSignature) {
            Add-AuditEvent $RunId 'supervisor-observation' $observation
            $lastSignature = $signature
        }

        if ($decision.reason -like 'run-terminal:*' -or $decision.reason -eq 'run-stopped-by-user') { break }
        if ($decision.action -eq 'mark-failed') {
            Set-RunTerminalState $RunId 'failed' $decision.reason | Out-Null
            Add-AuditEvent $RunId 'supervisor-action' @{
                action = 'mark-failed'; reason = $decision.reason; deterministic = $true
            }
            break
        }
        if ($decision.action -eq 'needs-intervention') {
            $solResult = $null
            try {
                $solResult = Invoke-SolVerdict $observation
                $reportPath = Write-SupervisorReport $solResult $observation
                Add-AuditEvent $RunId 'supervisor-verdict' @{
                    verdict = $solResult.verdict.verdict
                    reason = $solResult.verdict.reason
                    reportPath = $reportPath
                    usage = $solResult.usage
                }
            } catch {
                $verdictError = $_.Exception.Message
                $reportPath = Write-SupervisorReport $null $observation 'failed' $verdictError
                Add-AuditEvent $RunId 'supervisor-verdict' @{
                    verdict = 'unavailable'
                    status = 'failed'
                    reason = $verdictError
                    error = $verdictError
                    reportPath = $reportPath
                    usage = @{
                        inputTokens = $null; outputTokens = $null
                        cacheReadTokens = $null; cacheWriteTokens = $null
                        source = 'unavailable'
                    }
                }
            }

            # Re-read deterministic state after the model call. The model can agree
            # with a stall but cannot create or preserve the action by itself.
            $freshState = Read-JsonFile (Join-Path $runPath 'state.json')
            $freshObservation = Get-Observation $freshState $stallCount $stallFirstObservedAt
            $stillStalled = $freshObservation.decision.action -eq 'needs-intervention'
            $solAgrees = $solResult -and ([string]$solResult.verdict.verdict -in @('stalled', 'failed', 'needs-intervention'))
            if ($stillStalled -and $solAgrees) {
                Set-RunTerminalState $RunId 'needs-user' $null | Out-Null
                Add-AuditEvent $RunId 'supervisor-action' @{
                    action = 'needs-intervention'
                    reason = $freshObservation.decision.reason
                    deterministic = $true
                    solVerdict = $solResult.verdict.verdict
                }
                break
            }
            if (-not $stillStalled) { $stallCount = 0; $stallFirstObservedAt = $null }
        }
        # Record a heartbeat so a dead or wedged supervisor is detectable from outside.
        Update-RunState $RunId {
            param($s)
            if (Test-TerminalRunStatus ([string]$s.status)) { return }
            $beatAt = Get-UtcNow
            if ($s.PSObject.Properties['supervisorHeartbeatAt']) { $s.supervisorHeartbeatAt = $beatAt }
            else { $s | Add-Member -NotePropertyName supervisorHeartbeatAt -NotePropertyValue $beatAt }
        } | Out-Null
        $config = Get-OrchestratorConfig
        Start-Sleep -Seconds ((Get-LivenessPolicy $config).pollIntervalSeconds)
    }
} catch {
    $supervisorError = $_.Exception.Message
    Add-AuditEvent $RunId 'supervisor-action' @{ action = 'supervisor-failed'; reason = $supervisorError; deterministic = $true }
    Update-RunState $RunId {
        param($state)
        if (-not $state.PSObject.Properties['supervisorError']) {
            $state | Add-Member -NotePropertyName supervisorError -NotePropertyValue $supervisorError
        } else {
            $state.supervisorError = $supervisorError
        }
    } | Out-Null
    throw
}
