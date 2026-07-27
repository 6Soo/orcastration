[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RunId,
    [switch]$DryRun,
    [string]$Prompt,
    [string]$Repository,
    [ValidateSet('normal', 'high')][string]$Risk = 'normal'
)

$ErrorActionPreference = 'Stop'
$OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
# Orca-managed Windows terminals can inherit both Path and PATH keys. The
# embedded Orca CLI rejects that duplicate case-insensitive environment map.
$normalizedPath = [Environment]::GetEnvironmentVariable('Path', 'Process')
if ($normalizedPath) {
    [Environment]::SetEnvironmentVariable('Path', $null, 'Process')
    [Environment]::SetEnvironmentVariable('PATH', $normalizedPath, 'Process')
}
Import-Module (Join-Path $PSScriptRoot 'Orchestrator.Core.psm1') -Force

function Find-FirstStringProperty([object]$Object, [string[]]$Names) {
    if ($null -eq $Object) { return $null }
    foreach ($name in $Names) {
        $p = $Object.PSObject.Properties[$name]
        if ($p -and $p.Value -is [string] -and $p.Value) { return $p.Value }
    }
    foreach ($p in $Object.PSObject.Properties) {
        if ($p.Value -is [pscustomobject]) {
            $found = Find-FirstStringProperty $p.Value $Names
            if ($found) { return $found }
        }
    }
    return $null
}

function Get-NestedValue([object]$Object, [string[]]$Path) {
    $value = $Object
    foreach ($segment in $Path) {
        if ($null -eq $value) { return $null }
        $property = $value.PSObject.Properties[$segment]
        if (-not $property) { return $null }
        $value = $property.Value
    }
    return $value
}

function Get-TerminalHandle([object]$Response) {
    if ($null -eq $Response) { return $null }
    $paths = @(
        @('result', 'terminal', 'handle'),
        @('result', 'startupTerminal', 'handle'),
        @('result', 'terminalHandle'),
        @('terminal', 'handle'),
        @('startupTerminal', 'handle'),
        @('terminalHandle'),
        @('handle')
    )
    foreach ($path in $paths) {
        $value = Get-NestedValue $Response $path
        if ($value -is [string] -and $value -match '^term_') { return $value }
    }
    return $null
}

function Get-TaskId([object]$Response) {
    foreach ($path in @(@('result', 'task', 'id'), @('task', 'id'), @('result', 'taskId'), @('taskId'))) {
        $value = Get-NestedValue $Response $path
        if ($value) { return [string]$value }
    }
    return $null
}

function Get-DispatchId([object]$Response) {
    foreach ($path in @(@('result', 'dispatch', 'id'), @('dispatch', 'id'), @('result', 'dispatchId'), @('dispatchId'))) {
        $value = Get-NestedValue $Response $path
        if ($value) { return [string]$value }
    }
    return $null
}

function Get-DispatchInjected([object]$Response) {
    foreach ($path in @(@('result', 'injected'), @('result', 'dispatch', 'injected'), @('injected'))) {
        $value = Get-NestedValue $Response $path
        if ($null -ne $value) { return $value }
    }
    return $null
}

function Invoke-OrcaJson([string]$Operation, [string[]]$Arguments) {
    try {
        $orcaCommand = @(Get-Command 'orca' -CommandType Application -ErrorAction Stop)[0]
        if ($null -eq $orcaCommand) { throw 'Orca executable was not resolved.' }
        $capture = Invoke-NativeCapture $orcaCommand.Source $Arguments
        $nativeExitCode = $capture.exitCode
        $text = $capture.stdout
        $stderrText = $capture.stderr
    } catch {
        Add-AuditEvent $RunId 'orca-command-failed' @{ operation = $Operation; error = $_.Exception.Message; occurredAt = Get-UtcNow }
        throw "Orca $Operation executable invocation failed: $($_.Exception.Message)"
    }
    if ($null -ne $nativeExitCode -and [int]$nativeExitCode -ne 0) {
        Add-AuditEvent $RunId 'orca-command-failed' @{
            operation = $Operation
            nativeExitCode = $nativeExitCode
            error = (($text + "`n" + $stderrText).Trim())
            occurredAt = Get-UtcNow
        }
        throw "Orca $Operation failed with native exit code $nativeExitCode`: $text $stderrText"
    }

    try {
        $response = $text | ConvertFrom-Json
    } catch {
        Add-AuditEvent $RunId 'orca-rpc-invalid-json' @{
            operation = $Operation
            nativeExitCode = $nativeExitCode
            error = $_.Exception.Message
            occurredAt = Get-UtcNow
        }
        throw "Orca $Operation returned invalid JSON: $($_.Exception.Message)"
    }

    $okProperty = $response.PSObject.Properties['ok']
    if (-not $okProperty -or $okProperty.Value -ne $true) {
        $rpcErrorCode = Get-NestedValue $response @('error', 'code')
        $rpcErrorMessage = Get-NestedValue $response @('error', 'message')
        if (-not $rpcErrorMessage) { $rpcErrorMessage = Find-FirstStringProperty $response @('message', 'error') }
        if (-not $rpcErrorCode) { $rpcErrorCode = Find-FirstStringProperty $response @('code') }
        Add-AuditEvent $RunId 'orca-rpc-failed' @{
            operation = $Operation
            nativeExitCode = $nativeExitCode
            errorCode = $rpcErrorCode
            errorMessage = $rpcErrorMessage
            error = $rpcErrorMessage
            occurredAt = Get-UtcNow
        }
        $rpcLabel = if ($rpcErrorCode) { "[$rpcErrorCode] " } else { '' }
        throw "Orca $Operation RPC failed: $rpcLabel$rpcErrorMessage"
    }

    return $response
}

function Test-AgentReadyOutput([object]$TerminalResponse, [string]$Provider) {
    $terminal = Get-NestedValue $TerminalResponse @('result', 'terminal')
    if ($null -eq $terminal -or [string]$terminal.status -ne 'running') { return $false }
    $tail = (@($terminal.tail) | ForEach-Object { [string]$_ }) -join "`n"
    if (-not $tail) { return $false }

    # Build the prompt glyphs from code points so Windows PowerShell 5 does not
    # depend on the script file's console/code-page rendering.
    $promptPattern = '(?m)^\s*(?:' +
        [regex]::Escape([string][char]0x276F) + '|' +
        [regex]::Escape([string][char]0x203A) + '|>)\s*$'
    $hasPrompt = $tail -match $promptPattern
    if (-not $hasPrompt) { return $false }
    switch ($Provider) {
        'claude' { return $tail -match '(?i)Claude Code' }
        'codex' { return $tail -match '(?i)\bCodex\b' }
        'agy' { return $tail -match '(?i)\b(AGY|Gemini|Antigravity)\b' }
        default { return $true }
    }
}

function Wait-AgentReady([string]$Handle, [object]$Route, [int]$TimeoutMilliseconds = 120000) {
    $waitStartedAt = Get-UtcNow
    $waitResponse = Invoke-OrcaJson 'terminal wait' @(
        'terminal', 'wait', '--terminal', $Handle, '--for', 'tui-idle',
        '--timeout-ms', [string]$TimeoutMilliseconds, '--json'
    )
    $satisfied = Get-NestedValue $waitResponse @('result', 'wait', 'satisfied')
    Add-AuditEvent $RunId 'terminal-wait' @{
        terminal = $Handle
        condition = 'tui-idle'
        satisfied = ($satisfied -eq $true)
        startedAt = $waitStartedAt
        finishedAt = Get-UtcNow
    }
    if ($satisfied -ne $true) {
        throw "Terminal $Handle did not satisfy tui-idle before the readiness timeout."
    }

    # tui-idle may be reported while the child CLI is still on its launcher
    # screen. Require the provider banner and an idle prompt in two consecutive
    # reads before a task can be dispatched.
    $deadline = (Get-Date).AddMilliseconds($TimeoutMilliseconds)
    $stableProbeCount = 0
    $probe = 0
    while ((Get-Date) -lt $deadline) {
        Update-CoordinatorHeartbeat
        $probe++
        $readResponse = Invoke-OrcaJson 'terminal read' @(
            'terminal', 'read', '--terminal', $Handle, '--json'
        )
        $terminal = Get-NestedValue $readResponse @('result', 'terminal')
        $ready = Test-AgentReadyOutput $readResponse ([string]$Route.provider)
        if ($ready) { $stableProbeCount++ } else { $stableProbeCount = 0 }
        Add-AuditEvent $RunId 'agent-ready-probe' @{
            terminal = $Handle
            provider = [string]$Route.provider
            probe = $probe
            ready = $ready
            stableProbeCount = $stableProbeCount
            terminalStatus = if ($terminal) { [string]$terminal.status } else { $null }
            latestCursor = if ($terminal) { [string]$terminal.latestCursor } else { $null }
            checkedAt = Get-UtcNow
        }
        if ($stableProbeCount -ge 2) {
            $readyAt = Get-UtcNow
            Add-AuditEvent $RunId 'agent-ready' @{
                terminal = $Handle
                provider = [string]$Route.provider
                requestedModel = [string]$Route.model
                stableProbeCount = $stableProbeCount
                readyAt = $readyAt
            }
            return $readyAt
        }
        Start-Sleep -Milliseconds 1500
    }
    throw "Terminal $Handle reached tui-idle but the $($Route.provider) agent prompt did not become stably ready."
}

function Set-Phase([string]$Phase, [string]$Status = 'running') {
    Update-RunState $RunId { param($s) $s.phase = $Phase; $s.status = $Status } | Out-Null
    Add-AuditEvent $RunId 'phase' @{ phase = $Phase; status = $Status }
}

function Test-StopRequested {
    $state = Read-JsonFile (Join-Path (Get-RunPath $RunId) 'state.json')
    if ($state.stopRequested) { return $true }
    # The supervisor can move a run to needs-user or failed without setting
    # stopRequested. Without this the coordinator keeps creating workers and can
    # publish a pull request while the run is already terminal.
    return (Test-TerminalRunStatus ([string]$state.status))
}

function Update-CoordinatorHeartbeat {
    Update-RunState $RunId {
        param($s)
        if (Test-TerminalRunStatus ([string]$s.status)) { return }
        $now = Get-UtcNow
        if (-not $s.PSObject.Properties['coordinatorHeartbeatAt']) {
            $s | Add-Member -NotePropertyName coordinatorHeartbeatAt -NotePropertyValue $now
        } else {
            $s.coordinatorHeartbeatAt = $now
        }
    } | Out-Null
}

function Get-TaskHeartbeatAt([AllowNull()][object]$Task) {
    if ($null -eq $Task) { return $null }
    foreach ($name in @('lastHeartbeatAt', 'last_heartbeat_at', 'heartbeatAt', 'heartbeat_at')) {
        $property = $Task.PSObject.Properties[$name]
        if ($property -and $property.Value) { return [string]$property.Value }
    }
    return $null
}

function Update-WorkerLifecycleState([object]$Worker, [AllowNull()][string]$AcceptedAt, [AllowNull()][string]$LastHeartbeatAt) {
    Update-RunState $RunId {
        param($state)
        foreach ($taskEntry in @($state.tasks)) {
            if ([string]$taskEntry.dispatchId -ne [string]$Worker.dispatchId) { continue }
            if ($AcceptedAt) { $taskEntry.acceptedAt = $AcceptedAt }
            if ($LastHeartbeatAt) { $taskEntry.lastHeartbeatAt = $LastHeartbeatAt }
            break
        }
    } | Out-Null
}

function Get-LatestRequirements {
    $state = Read-JsonFile (Join-Path (Get-RunPath $RunId) 'state.json')
    $extra = @()
    $steering = Join-Path (Get-RunPath $RunId) 'steering'
    if (Test-Path -LiteralPath $steering) {
        # Sort-Object Name is lexical, so past revision 9 the order becomes 1, 10, 11, 2.
        # Order numerically and ignore any revision newer than the one this state records.
        $revisionNumber = [int]$state.requirementsRevision
        $extra = @(Get-ChildItem -LiteralPath $steering -Filter '*.json' |
            ForEach-Object {
                $parsed = 0
                if ([int]::TryParse([IO.Path]::GetFileNameWithoutExtension($_.Name), [ref]$parsed)) {
                    [pscustomobject]@{ revision = $parsed; path = $_.FullName }
                }
            } |
            Where-Object { $_ -and $_.revision -le $revisionNumber } |
            Sort-Object revision |
            ForEach-Object { (Read-JsonFile $_.path).prompt })
    }
    [ordered]@{
        revision = [int]$state.requirementsRevision
        text = (@($state.prompt) + $extra) -join "`n`nAdditional requirement:`n"
    }
}

function New-WorkerSpec([string]$Role, [object]$Route, [string]$Objective, [int]$Revision, [string]$ReportPath) {
@"
You are the $Role worker for Orca orchestration run $RunId.
Repository: $Repository
Requirements revision: $Revision
Requested model: $($Route.model), effort: $($Route.effort)

Objective:
$Objective

Read the current repository and do only this role's work. Follow all current requirements.
Write a JSON report to:
$ReportPath
The report must satisfy the worker contract in the orca-agent-orchestrator protocol. Include a concise public rationale, observable evidence, objections/responses, issues, tests, actual model, and provider token usage when reliably available. Never invent token counts. AGY should use null and source "unavailable" when usage is absent.

Before completion, re-read the run state and compare requirementsRevision. If it changed, incorporate steering and write the newest revision. When finished, invoke Orca worker_done using the taskId and dispatchId supplied by Orca. Do not merely print a completion claim.
"@
}

function Start-Worker([string]$Role, [string]$Objective) {
    if (Test-StopRequested) { throw 'Run was stopped.' }
    $config = Get-OrchestratorConfig
    $route = Get-Route $config $Role
    $requirements = Get-LatestRequirements
    $safeRole = $Role.Replace('.', '-')
    $reportPath = Join-Path (Get-RunPath $RunId) ("reports\{0}-{1}-{2}.json" -f (Get-Date -Format 'yyyyMMddHHmmssfff'), $safeRole, $requirements.revision)
    $command = Get-AgentCommand $route
    $terminalJson = Invoke-OrcaJson 'terminal create' @(
        'terminal', 'create', '--worktree', "path:$Repository",
        '--title', "$RunId $safeRole", '--command', $command, '--json'
    )
    $handle = Get-TerminalHandle $terminalJson
    if (-not $handle) {
        $terminalList = Invoke-OrcaJson 'terminal list' @(
            'terminal', 'list', '--worktree', "path:$Repository", '--json'
        )
        $resultTerminals = Get-NestedValue $terminalList @('result', 'terminals')
        $directTerminals = Get-NestedValue $terminalList @('terminals')
        $terminals = if ($resultTerminals) { @($resultTerminals) } elseif ($directTerminals) { @($directTerminals) } else { @() }
        $candidate = @($terminals | Where-Object { $_.title -eq "$RunId $safeRole" } | Sort-Object lastOutputAt -Descending)[0]
        if ($candidate) { $handle = [string]$candidate.handle }
    }
    if (-not $handle) { throw "Could not determine terminal handle for $Role." }
    $terminalCreatedAt = Get-UtcNow
    Add-AuditEvent $RunId 'terminal-created' @{
        role = $Role
        provider = [string]$route.provider
        requestedModel = [string]$route.model
        terminal = $handle
        createdAt = $terminalCreatedAt
    }
    $agentReadyAt = Wait-AgentReady $handle $route
    $spec = New-WorkerSpec $Role $route $Objective $requirements.revision $reportPath
    $taskJson = Invoke-OrcaJson 'orchestration task-create' @(
        'orchestration', 'task-create', '--spec', $spec,
        '--task-title', "$safeRole $RunId",
        '--display-name', "$Role - $($route.model)", '--json'
    )
    $taskId = Get-TaskId $taskJson
    if (-not $taskId) { throw "Could not determine task id for $Role." }
    Add-AuditEvent $RunId 'task-created' @{
        role = $Role
        taskId = $taskId
        terminal = $handle
        requirementsRevision = $requirements.revision
        createdAt = Get-UtcNow
    }
    $dispatchJson = Invoke-OrcaJson 'orchestration dispatch' @(
        'orchestration', 'dispatch', '--task', $taskId,
        '--to', $handle, '--inject', '--json'
    )
    $dispatchId = Get-DispatchId $dispatchJson
    if (-not $dispatchId) { throw "Could not determine dispatch id for $Role." }
    $injected = Get-DispatchInjected $dispatchJson
    $dispatchRecordedAt = Get-UtcNow
    Add-AuditEvent $RunId 'dispatch-recorded' @{
        role = $Role
        taskId = $taskId
        dispatchId = $dispatchId
        terminal = $handle
        injected = ($injected -eq $true)
        recordedAt = $dispatchRecordedAt
    }
    if ($injected -ne $true) {
        throw "Orca recorded dispatch $dispatchId for $Role but did not confirm prompt injection."
    }
    $entry = [ordered]@{
        role = $Role; provider = $route.provider; requestedModel = $route.model; effort = $route.effort
        taskId = $taskId; dispatchId = $dispatchId; terminal = $handle
        requirementsRevision = $requirements.revision; reportPath = $reportPath
        terminalCreatedAt = $terminalCreatedAt; agentReadyAt = $agentReadyAt; dispatchRecordedAt = $dispatchRecordedAt
        startedAt = Get-UtcNow; acceptedAt = $null; lastHeartbeatAt = $null
    }
    Update-RunState $RunId { param($s) $s.tasks += $entry } | Out-Null
    Add-AuditEvent $RunId 'worker-dispatched' $entry
    return $entry
}

function Get-OrcaTask([string]$TaskId) {
    $raw = Invoke-OrcaJson 'orchestration task-list' @(
        'orchestration', 'task-list', '--json'
    )
    $resultTasks = Get-NestedValue $raw @('result', 'tasks')
    $directTasks = Get-NestedValue $raw @('tasks')
    $items = if ($resultTasks) { @($resultTasks) } elseif ($directTasks) { @($directTasks) } elseif ($raw -is [array]) { @($raw) } else { @() }
    @($items | Where-Object { $_.taskId -eq $TaskId -or $_.id -eq $TaskId })[0]
}

function Wait-Worker([object]$Worker, [int]$TimeoutMinutes = 180) {
    $lifecycle = (Get-OrchestratorConfig).policy.workerLifecycle
    $acceptanceTimeoutSeconds = [int]$lifecycle.acceptanceTimeoutSeconds
    $heartbeatTimeoutSeconds = [int]$lifecycle.heartbeatTimeoutSeconds
    $pollIntervalSeconds = [int]$lifecycle.pollIntervalSeconds
    $noProgressTimeoutSeconds = [int](Get-JsonProperty $lifecycle 'noProgressTimeoutSeconds' 0)
    $acceptedRecorded = $false
    $lastHeartbeatObserved = $null
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ((Get-Date) -lt $deadline) {
        if (Test-StopRequested) { throw 'Run was stopped.' }
        Update-CoordinatorHeartbeat
        $task = Get-OrcaTask $Worker.taskId
        $status = [string]$task.status
        $taskHeartbeatAt = Get-TaskHeartbeatAt $task
        if ($taskHeartbeatAt -and $taskHeartbeatAt -ne $lastHeartbeatObserved) {
            $lastHeartbeatObserved = $taskHeartbeatAt
            Update-WorkerLifecycleState $Worker $null $taskHeartbeatAt
        }
        $watchdog = Get-WorkerWatchdogDecision `
            -Worker $Worker `
            -Task $task `
            -AcceptanceTimeoutSeconds $acceptanceTimeoutSeconds `
            -HeartbeatTimeoutSeconds $heartbeatTimeoutSeconds `
            -NoProgressTimeoutSeconds $noProgressTimeoutSeconds
        if ($watchdog.accepted -and -not $acceptedRecorded) {
            $acceptedRecorded = $true
            $acceptedAt = Get-UtcNow
            Update-WorkerLifecycleState $Worker $acceptedAt $taskHeartbeatAt
            Add-AuditEvent $RunId 'worker-accepted' @{
                role = $Worker.role
                taskId = $Worker.taskId
                dispatchId = $Worker.dispatchId
                terminal = $Worker.terminal
                taskStatus = $status
                lastHeartbeatAt = $taskHeartbeatAt
                acceptedAt = $acceptedAt
            }
        }
        if ($watchdog.expired) {
            $eventType = switch ($watchdog.reason) {
                'worker-heartbeat-timeout'   { 'heartbeat-stale' }
                'worker-no-progress-timeout' { 'no-progress' }
                default                      { 'acceptance-timeout' }
            }
            Add-AuditEvent $RunId $eventType @{
                role = $Worker.role
                taskId = $Worker.taskId
                dispatchId = $Worker.dispatchId
                terminal = $Worker.terminal
                taskStatus = $status
                reason = $watchdog.reason
                detectedAt = Get-UtcNow
            }
            throw "Worker $($Worker.role) lifecycle watchdog expired: $($watchdog.reason)."
        }
        if ($status -in @('completed', 'done', 'failed', 'cancelled')) {
            if (-not (Test-Path -LiteralPath $Worker.reportPath)) {
                throw "Worker $($Worker.role) ended as $status without its required report."
            }
            $report = Read-JsonFile $Worker.reportPath
            $current = Get-LatestRequirements
            # A report that omits requirementsRevision used to read as 0, which is always
            # "older" than the current revision - so Invoke-Role restarted the worker
            # forever. Treat a missing revision as current and let the schema gate catch it.
            $reportRevision = [int](Get-JsonProperty $report 'requirementsRevision' 0)
            if ($reportRevision -gt 0 -and $reportRevision -lt $current.revision) {
                Add-AuditEvent $RunId 'stale-report' @{ role = $Worker.role; report = $Worker.reportPath; reportRevision = $reportRevision; currentRevision = $current.revision }
                return [ordered]@{ stale = $true; report = $report; worker = $Worker }
            }
            if ($reportRevision -eq 0) {
                Add-AuditEvent $RunId 'report-missing-revision' @{ role = $Worker.role; report = $Worker.reportPath; currentRevision = $current.revision }
            }
            # Only completed/done may succeed. A cancelled task previously fell through to
            # the success return whenever its report was not explicitly marked failed.
            if ($status -in @('failed', 'cancelled') -or (Get-JsonProperty $report 'status' '') -eq 'failed') {
                throw "Worker $($Worker.role) ended as $status`: $(Get-JsonProperty $report 'summary' '(no summary)')"
            }
            return [ordered]@{ stale = $false; report = $report; worker = $Worker }
        }
        Start-Sleep -Seconds $pollIntervalSeconds
    }
    throw "Timed out waiting for $($Worker.role)."
}

function Invoke-Role([string]$Role, [string]$Objective) {
    # An unbounded loop here spawns a fresh Orca terminal per stale report, which is how
    # a single malformed report turned into runaway CLI process creation.
    $maxRestarts = [int](Get-JsonProperty (Get-OrchestratorConfig).policy 'maxStaleRestartsPerRole' 5)
    if ($maxRestarts -lt 1) { $maxRestarts = 1 }
    for ($attempt = 1; $attempt -le $maxRestarts; $attempt++) {
        $result = Wait-Worker (Start-Worker $Role $Objective)
        if (-not $result.stale) { return $result }
        Add-AuditEvent $RunId 'worker-restarted-after-steering' @{ role = $Role; attempt = $attempt; maxRestarts = $maxRestarts }
    }
    throw "Role $Role returned only stale reports after $maxRestarts attempts."
}

$script:CriticalSeverities = @((Get-JsonProperty (Get-OrchestratorConfig).policy 'criticalSeverities' @('P0', 'P1')))
if ($script:CriticalSeverities.Count -eq 0) { $script:CriticalSeverities = @('P0', 'P1') }

function Get-UnresolvedCritical([object[]]$Results) {
    @($Results | ForEach-Object { @($_.report.issues) } | Where-Object {
        $_ -and $_.severity -in $script:CriticalSeverities -and -not $_.resolved
    })
}

function Invoke-ImplementationUnit([string]$Objective, [int]$Cycle) {
    try {
        $result = Invoke-Role 'implementation.primary' "$Objective`nImplementation/review cycle: $Cycle."
        if ($result.report.status -eq 'quota-exhausted') { throw [InvalidOperationException]::new('AGY_QUOTA_EXHAUSTED') }
        return $result
    } catch {
        $reason = $_.Exception.Message
        if ($reason -notmatch 'AGY_QUOTA_EXHAUSTED|quota') { throw }
        Add-AuditEvent $RunId 'fallback' @{ from = 'implementation.primary'; to = 'implementation.quotaFallback'; reason = $reason }
        Update-RunState $RunId { param($s) $s.fallbackHistory += [ordered]@{ from = 'implementation.primary'; to = 'implementation.quotaFallback'; reason = $reason } } | Out-Null
        try {
            return Invoke-Role 'implementation.quotaFallback' "$Objective`nAct as the AGY quota fallback. Cycle $Cycle."
        } catch {
            $terraReason = $_.Exception.Message
            Add-AuditEvent $RunId 'fallback' @{ from = 'implementation.quotaFallback'; to = 'implementation.lastFallback'; reason = $terraReason }
            Update-RunState $RunId { param($s) $s.fallbackHistory += [ordered]@{ from = 'implementation.quotaFallback'; to = 'implementation.lastFallback'; reason = $terraReason } } | Out-Null
            return Invoke-Role 'implementation.lastFallback' "$Objective`nAct as the final implementation fallback. Cycle $Cycle."
        }
    }
}

function Invoke-DryRun {
    $config = Get-OrchestratorConfig
    $roles = [Collections.Generic.List[string]]::new()
    $roles.Add('design.primary')
    if ($Risk -eq 'high') {
        $roles.Add('design.validator'); $roles.Add('design.rebuttal'); $roles.Add('design.validator')
        $roles.Add('[conditional P0/P1: design.rebuttal + design.validator]')
    }
    $roles.Add('implementation.primary')
    $roles.Add('review.claude + review.codex')
    $roles.Add('arbiter.primary')
    $roles.Add('[approved: implementation publisher]')
    [ordered]@{
        dryRun = $true; prompt = $Prompt; repository = (Resolve-Path -LiteralPath $Repository).Path; risk = $Risk
        concurrency = $config.concurrency; stages = $roles
        routes = $config.roles
    } | ConvertTo-Json -Depth 30
}

function Test-PublishAllowed {
    $value = Get-JsonProperty (Get-OrchestratorConfig).policy 'publishAfterApproval' $true
    return [bool]$value
}

function Test-SimpleWork([object]$State) {
    $policy = (Get-OrchestratorConfig).policy.simpleMode
    if (-not $policy.enabled -or $State.risk -eq 'high') { return $false }
    if (([string]$State.prompt).Length -gt [int]$policy.maxPromptCharacters) { return $false }
    $promptText = ([string]$State.prompt).ToLowerInvariant()
    foreach ($keyword in @($policy.complexKeywords)) {
        if ($promptText.Contains(([string]$keyword).ToLowerInvariant())) { return $false }
    }
    return $true
}

if ($DryRun) { Invoke-DryRun; exit 0 }

try {
    Assert-Command 'orca'
    $state = Read-JsonFile (Join-Path (Get-RunPath $RunId) 'state.json')
    $Repository = $state.repository
    $Risk = $state.risk
    Update-CoordinatorHeartbeat

    if (Test-SimpleWork $state) {
        Set-Phase 'simple'
        $simple = Invoke-Role 'simple.primary' "Handle this small, self-contained task end-to-end. Make the minimal change, run focused tests, and write the structured report: $($state.prompt)"
        if ($simple.report.status -ne 'success') { throw "Simple Opus task failed: $($simple.report.summary)" }
        if (-not (Test-PublishAllowed)) {
            Set-Phase 'completed' 'completed'
            Add-AuditEvent $RunId 'publish-skipped' @{ mode = 'simple'; reason = 'policy.publishAfterApproval is false' }
            New-Summary $RunId | Out-Null
            exit 0
        }
        Set-Phase 'publishing'
        $published = Invoke-Role 'simple.primary' 'Run the final focused tests, then commit this run changes, push a codex/ branch, and create a non-draft pull request. Report the commit and PR URL.'
        Set-Phase 'completed' 'completed'
        Add-AuditEvent $RunId 'completed' @{ mode = 'simple'; publishReport = $published.worker.reportPath }
        New-Summary $RunId | Out-Null
        exit 0
    }

    Set-Phase 'designing'
    $design = Invoke-Role 'design.primary' "Create an implementable architecture and acceptance criteria for:`n$((Get-LatestRequirements).text)"

    if ($Risk -eq 'high') {
        Set-Phase 'design-review'
        $designResults = @()
        $maxDesignPasses = [int](Get-JsonProperty (Get-OrchestratorConfig).policy 'maxHighRiskDesignPasses' 2)
        if ($maxDesignPasses -lt 1) { $maxDesignPasses = 1 }
        for ($pass = 1; $pass -le $maxDesignPasses; $pass++) {
            $validation = Invoke-Role 'design.validator' "Independently validate the current design. Focus on P0/P1 risks. Pass $pass."
            try {
                $rebuttal = Invoke-Role 'design.rebuttal' "Rebut the validator with evidence and revise the design where warranted. Pass $pass."
                if ($rebuttal.report.actualModel -ne 'fable') { throw "Fable unavailable; actual model was $($rebuttal.report.actualModel)." }
            } catch {
                Add-AuditEvent $RunId 'fallback' @{ from = 'design.rebuttal'; to = 'design.primary'; reason = $_.Exception.Message }
                Update-RunState $RunId { param($s) $s.fallbackHistory += [ordered]@{ from = 'design.rebuttal'; to = 'design.primary'; reason = 'Fable unavailable' } } | Out-Null
                $rebuttal = Invoke-Role 'design.primary' "Substitute for unavailable Fable: rebut the validator and revise the design. Pass $pass."
            }
            $revalidation = Invoke-Role 'design.validator' "As a fresh Sol High reviewer, revalidate the revised design. Pass $pass."
            $designResults = @($validation, $rebuttal, $revalidation)
            if ((Get-UnresolvedCritical $designResults).Count -eq 0) { break }
        }
        if ((Get-UnresolvedCritical $designResults).Count -gt 0) {
            Set-Phase 'needs-user' 'needs-user'
            Add-AuditEvent $RunId 'decision-required' @{ reason = 'P0/P1 design issues remain after two passes' }
            New-Summary $RunId | Out-Null
            exit 2
        }
    }

    $approved = $false
    for ($cycle = 1; $cycle -le (Get-OrchestratorConfig).policy.maxImplementationReviewCycles; $cycle++) {
        Set-Phase 'implementing'
        $workItemsProperty = $design.report.PSObject.Properties['workItems']
        $workItems = if ($workItemsProperty) { @($workItemsProperty.Value) } else { @() }
        if ($workItems.Count -eq 0) {
            $workItems = @([pscustomobject]@{ id = 'implementation'; objective = 'Implement the approved design, run proportionate tests, and preserve unrelated user changes.'; dependencies = @() })
        }
        $implementationResults = @()
        # concurrency.implementation is declared in orchestrator.yaml; honour it
        # instead of hardcoding the batch width.
        $implementationConcurrency = [int](Get-JsonProperty (Get-OrchestratorConfig).concurrency 'implementation' 3)
        if ($implementationConcurrency -lt 1) { $implementationConcurrency = 1 }
        # Fixed-width batching ignored declared dependencies, so an item could start
        # against a repository state its prerequisite had not produced yet. Release only
        # dependency-ready items, capped by the configured concurrency.
        $pending = [Collections.Generic.List[object]]::new()
        foreach ($item in $workItems) { $pending.Add($item) }
        $declaredIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($item in $workItems) {
            $id = [string](Get-JsonProperty $item 'id' '')
            if ($id) { [void]$declaredIds.Add($id) }
        }
        $satisfiedIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        while ($pending.Count -gt 0) {
            $ready = @($pending | Where-Object {
                $blocking = @(@(Get-JsonProperty $_ 'dependencies' @()) | Where-Object {
                    # A dependency on an id no work item declares is external to this set;
                    # blocking on it forever would deadlock the run.
                    $declaredIds.Contains([string]$_) -and -not $satisfiedIds.Contains([string]$_)
                })
                $blocking.Count -eq 0
            })
            if ($ready.Count -eq 0) {
                Add-AuditEvent $RunId 'workitem-dependency-unsatisfiable' @{
                    cycle = $cycle
                    remaining = @($pending | ForEach-Object { [string](Get-JsonProperty $_ 'id' '') })
                }
                # Break the cycle deterministically instead of hanging the run.
                $ready = @($pending[0])
            }
            $batch = @($ready | Select-Object -First $implementationConcurrency)
            $workers = @()
            foreach ($item in $batch) {
                $objective = "Work item $($item.id): $($item.objective). Respect declared dependencies and do not overwrite unrelated concurrent work. Cycle $cycle."
                $config = Get-OrchestratorConfig
                $route = Get-Route $config 'implementation.primary'
                $workers += [ordered]@{ item = $item; worker = Start-Worker 'implementation.primary' $objective; route = $route; objective = $objective }
            }
            foreach ($pending in $workers) {
                try {
                    $result = Wait-Worker $pending.worker
                    if ($result.stale) { $result = Invoke-ImplementationUnit $pending.objective $cycle }
                    if ($result.report.status -eq 'quota-exhausted') { throw [InvalidOperationException]::new('AGY_QUOTA_EXHAUSTED') }
                } catch {
                    if ($_.Exception.Message -notmatch 'AGY_QUOTA_EXHAUSTED|quota') { throw }
                    $result = Invoke-ImplementationUnit $pending.objective $cycle
                }
                $implementationResults += $result
            }
            foreach ($item in $batch) {
                $id = [string](Get-JsonProperty $item 'id' '')
                if ($id) { [void]$satisfiedIds.Add($id) }
                [void]$pending.Remove($item)
            }
        }
        $implementation = @($implementationResults)[-1]

        Set-Phase 'result-review'
        $claudeWorker = Start-Worker 'review.claude' "Independently review the implementation and test evidence. Cycle $cycle."
        $codexWorker = Start-Worker 'review.codex' "Independently review the implementation and test evidence. Cycle $cycle."
        $claudeReview = Wait-Worker $claudeWorker
        $codexReview = Wait-Worker $codexWorker
        if ($claudeReview.stale -or $codexReview.stale) { continue }
        $exchange = "Exchange and read these independent reports: $($claudeWorker.reportPath) and $($codexWorker.reportPath). Rebut the strongest contrary findings with repository evidence, then revalidate the result. Cycle $cycle."
        $claudeRevalidationWorker = Start-Worker 'review.claude' $exchange
        $codexRevalidationWorker = Start-Worker 'review.codex' $exchange
        $claudeRevalidation = Wait-Worker $claudeRevalidationWorker
        $codexRevalidation = Wait-Worker $codexRevalidationWorker
        if ($claudeRevalidation.stale -or $codexRevalidation.stale) { continue }
        $critical = Get-UnresolvedCritical @($claudeRevalidation, $codexRevalidation)
        if ($critical.Count -gt 0) {
            Add-AuditEvent $RunId 'review-rejected' @{ cycle = $cycle; criticalCount = $critical.Count }
            continue
        }

        Set-Phase 'arbitration'
        try {
            $arbiter = Invoke-Role 'arbiter.primary' 'Render the final verdict from implementation and both review records.'
            if ($arbiter.report.actualModel -ne 'fable') { throw "Fable unavailable; actual model was $($arbiter.report.actualModel)." }
        } catch {
            Add-AuditEvent $RunId 'fallback' @{ from = 'arbiter.primary'; to = 'arbiter.fallback'; reason = $_.Exception.Message }
            Update-RunState $RunId { param($s) $s.fallbackHistory += [ordered]@{ from = 'arbiter.primary'; to = 'arbiter.fallback'; reason = $_.Exception.Message } } | Out-Null
            $arbiter = Invoke-Role 'arbiter.fallback' 'Render a fresh final verdict from implementation and both review records.'
        }
        $approved = $arbiter.report.status -eq 'success' -and (Get-UnresolvedCritical @($arbiter)).Count -eq 0
        if ($approved) { break }
    }

    if (-not $approved) { throw 'No approval after the maximum implementation/review cycles.' }

    # policy.publishAfterApproval was declared but never read, so a run configured not to
    # publish still pushed a branch and opened a pull request.
    if (-not (Test-PublishAllowed)) {
        Set-Phase 'completed' 'completed'
        Add-AuditEvent $RunId 'publish-skipped' @{ reason = 'policy.publishAfterApproval is false' }
        New-Summary $RunId | Out-Null
        exit 0
    }
    Set-Phase 'publishing'
    $publisherRole = $implementation.worker.role
    $publish = Invoke-Role $publisherRole 'Re-run required tests, then commit only this run changes, push a codex/ branch, and create a non-draft pull request. Report commit, branch, and PR URL.'
    Set-Phase 'completed' 'completed'
    Add-AuditEvent $RunId 'completed' @{ publishReport = $publish.worker.reportPath }
    New-Summary $RunId | Out-Null
} catch {
    $failureMessage = $_.Exception.Message
    try {
        $currentState = Read-JsonFile (Join-Path (Get-RunPath $RunId) 'state.json')
        if ($currentState.stopRequested -or $currentState.status -eq 'stopped') {
            Add-AuditEvent $RunId 'coordinator-stopped' @{ reason = $failureMessage }
        } else {
            Update-RunState $RunId { param($s) $s.status = 'failed'; $s.phase = 'failed'; $s.error = $failureMessage } | Out-Null
            Add-AuditEvent $RunId 'failed' @{ error = $failureMessage }
        }
        New-Summary $RunId | Out-Null
    } catch {}
    throw
}
