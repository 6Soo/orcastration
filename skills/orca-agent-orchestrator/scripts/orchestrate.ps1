[CmdletBinding()]
param(
    [Parameter(Position = 0)][ValidateSet('start', 'steer', 'status', 'stop', 'reap', 'notify-pending', 'notify-ack', 'config-show', 'config-set', 'config-rollback', 'dry-run')]
    [string]$Command = 'status',
    [string]$Prompt,
    [string]$Repository = (Get-Location).Path,
    [ValidateSet('normal', 'high')][string]$Risk = 'normal',
    [string]$RunId,
    [string]$Role,
    [string]$Model,
    [string]$Effort,
    [string]$Provider
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Orchestrator.Core.psm1') -Force

function Read-StateSafe([string]$Path) {
    try { return Read-JsonFile $Path } catch { return $null }
}

function Get-OrcaRuntimeSnapshot([string]$OrcaPath) {
    # `status` is a local IPC query and returns promptly. Invoke it directly so a
    # previously launched GUI process cannot keep an intermediate wrapper's
    # redirected handles open.
    $result = Invoke-NativeCapture $OrcaPath @('status', '--json')
    $payload = $null
    if ($result.stdout) {
        try { $payload = $result.stdout | ConvertFrom-Json } catch {}
    }
    $runtime = if ($payload -and $payload.result) { Get-JsonProperty $payload.result 'runtime' } else { $null }
    [pscustomobject]@{
        ready = [bool]($runtime -and (Get-JsonProperty $runtime 'reachable' $false) -and ([string](Get-JsonProperty $runtime 'state') -eq 'ready'))
        timedOut = $false
        exitCode = $result.exitCode
        payload = $payload
        stderr = ([string]$result.stderr).Trim()
        stdout = ([string]$result.stdout).Trim()
    }
}

function Ensure-OrcaRuntime([string]$RunId, [int]$ReadyTimeoutSeconds = 60) {
    $orcaCommand = @(Get-Command 'orca' -CommandType Application -ErrorAction Stop)[0]
    $snapshot = Get-OrcaRuntimeSnapshot $orcaCommand.Source
    Add-AuditEvent $RunId 'runtime-preflight' @{
        ready = $snapshot.ready; timedOut = $snapshot.timedOut; exitCode = $snapshot.exitCode
    }
    if ($snapshot.ready) { return $snapshot }

    # Do not redirect this launcher's streams: the desktop child may inherit them
    # and prevent an otherwise exited CLI process from reaching redirected EOF.
    $openArguments = Format-NativeCommandLine @('open', '--json')
    $openProcess = Start-Process -FilePath $orcaCommand.Source -ArgumentList $openArguments -WindowStyle Hidden -PassThru
    $openTimedOut = -not $openProcess.WaitForExit(20000)
    if ($openTimedOut) {
        try { Stop-Process -Id $openProcess.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    $openExitCode = if ($openTimedOut) { $null } else { $openProcess.ExitCode }
    Add-AuditEvent $RunId 'runtime-open-requested' @{
        timedOut = $openTimedOut; exitCode = $openExitCode
    }
    if ($openTimedOut) { throw 'Orca app launch timed out after 20 seconds.' }
    if ($openExitCode -ne 0) { throw "Orca app launch failed with exit code $openExitCode." }

    $deadline = [DateTime]::UtcNow.AddSeconds($ReadyTimeoutSeconds)
    do {
        Start-Sleep -Milliseconds 1000
        $snapshot = Get-OrcaRuntimeSnapshot $orcaCommand.Source
        if ($snapshot.ready) {
            Add-AuditEvent $RunId 'runtime-ready' @{ recovered = $true; exitCode = $snapshot.exitCode }
            return $snapshot
        }
    } while ([DateTime]::UtcNow -lt $deadline)

    $detail = if ($snapshot.stderr) { $snapshot.stderr } elseif ($snapshot.stdout) { $snapshot.stdout } else { 'no status response' }
    throw "Orca app did not become ready within $ReadyTimeoutSeconds seconds: $detail"
}

function Invoke-RunCleanup([object]$State, [string]$Reason, [string]$RunStatus) {
    # Marking a run terminal does not stop anything it started. Without this the worker
    # agents keep editing the repository and can still commit, push a branch and open a
    # pull request under a run that is already failed or stopped.
    $cleanup = [Collections.Generic.List[object]]::new()

    if ($State.supervisorProcessId) {
        $supervisorProcess = Get-Process -Id ([int]$State.supervisorProcessId) -ErrorAction SilentlyContinue
        if ($supervisorProcess -and (Test-ProcessIdentity (Get-JsonProperty $State 'supervisorIdentity') $supervisorProcess)) {
            try {
                Stop-Process -Id $supervisorProcess.Id -Force -ErrorAction Stop
                $cleanup.Add([ordered]@{ target = 'supervisor'; id = $supervisorProcess.Id; outcome = 'interrupted' })
            } catch {
                $cleanup.Add([ordered]@{ target = 'supervisor'; id = $supervisorProcess.Id; outcome = 'error'; error = $_.Exception.Message })
            }
        } elseif ($supervisorProcess) {
            $cleanup.Add([ordered]@{ target = 'supervisor'; id = $supervisorProcess.Id; outcome = 'identity-mismatch-skipped' })
        }
    }

    if ($State.coordinatorProcessId) {
        $process = Get-Process -Id ([int]$State.coordinatorProcessId) -ErrorAction SilentlyContinue
        if ($process -and (Test-CoordinatorProcessIdentity $State $process)) {
            try {
                Stop-Process -Id $process.Id -Force -ErrorAction Stop
                $cleanup.Add([ordered]@{ target = 'coordinator'; id = $process.Id; outcome = 'interrupted' })
            } catch {
                $cleanup.Add([ordered]@{ target = 'coordinator'; id = $process.Id; outcome = 'error'; error = $_.Exception.Message })
            }
        } elseif ($process) {
            $cleanup.Add([ordered]@{ target = 'coordinator'; id = $process.Id; outcome = 'identity-mismatch-skipped' })
        }
    }

    $orcaCommand = @(Get-Command 'orca' -CommandType Application -ErrorAction SilentlyContinue)[0]
    $taskResult = (@{ reason = $Reason; runStatus = $RunStatus } | ConvertTo-Json -Compress)
    foreach ($task in @($State.tasks)) {
        if ($task.terminal) {
            if (-not $orcaCommand) {
                $cleanup.Add([ordered]@{ target = 'terminal'; id = $task.terminal; outcome = 'error'; error = 'orca CLI is unavailable' })
            } else {
                $sent = Invoke-NativeCapture $orcaCommand.Source @('terminal', 'send', '--terminal', [string]$task.terminal, '--interrupt', '--json')
                if ($sent.exitCode -eq 0) {
                    $cleanup.Add([ordered]@{ target = 'terminal'; id = $task.terminal; outcome = 'interrupted' })
                } else {
                    $cleanup.Add([ordered]@{ target = 'terminal'; id = $task.terminal; outcome = 'error'; error = "exit $($sent.exitCode): $($sent.stderr) $($sent.stdout)".Trim() })
                }
            }
        }
        if ($task.taskId) {
            if (-not $orcaCommand) {
                $cleanup.Add([ordered]@{ target = 'task'; id = $task.taskId; outcome = 'error'; error = 'orca CLI is unavailable' })
            } else {
                $updated = Invoke-NativeCapture $orcaCommand.Source @('orchestration', 'task-update', '--id', [string]$task.taskId, '--status', 'failed', '--result', $taskResult, '--json')
                if ($updated.exitCode -eq 0) {
                    $cleanup.Add([ordered]@{ target = 'task'; id = $task.taskId; outcome = 'cancelled-as-failed'; runStatus = $RunStatus })
                } else {
                    $cleanup.Add([ordered]@{ target = 'task'; id = $task.taskId; outcome = 'error'; error = "exit $($updated.exitCode): $($updated.stderr) $($updated.stdout)".Trim() })
                }
            }
        }
    }
    return @($cleanup)
}

function Get-ProcessLiveness([object]$State) {
    # Nothing watched the supervisor after startup: if it died, a later hard-killed
    # coordinator left the run reporting `running` forever.
    $coordinatorAlive = $false
    if ($State.coordinatorProcessId) {
        $process = Get-Process -Id ([int]$State.coordinatorProcessId) -ErrorAction SilentlyContinue
        $coordinatorAlive = [bool]($process -and (Test-CoordinatorProcessIdentity $State $process))
    }
    $supervisorAlive = $false
    if ($State.supervisorProcessId) {
        $process = Get-Process -Id ([int]$State.supervisorProcessId) -ErrorAction SilentlyContinue
        $supervisorAlive = [bool]($process -and (Test-ProcessIdentity (Get-JsonProperty $State 'supervisorIdentity') $process))
    }
    $heartbeatAgeSeconds = $null
    $heartbeat = Get-JsonProperty $State 'supervisorHeartbeatAt'
    if ($heartbeat) {
        try { $heartbeatAgeSeconds = [int]([DateTime]::UtcNow - [DateTimeOffset]::Parse([string]$heartbeat).UtcDateTime).TotalSeconds } catch {}
    }
    [pscustomobject]@{
        coordinatorAlive = $coordinatorAlive
        supervisorAlive = $supervisorAlive
        supervisorHeartbeatAt = $heartbeat
        supervisorHeartbeatAgeSeconds = $heartbeatAgeSeconds
        unsupervised = (-not $supervisorAlive) -and (-not (Test-TerminalRunStatus ([string]$State.status)))
    }
}

switch ($Command) {
    'start' {
        if (-not $Prompt) { throw '-Prompt is required.' }
        Assert-Command 'orca'
        foreach ($name in @('claude', 'agy', 'codex', 'git', 'gh')) {
            if (-not (Get-Command $name -ErrorAction SilentlyContinue)) {
                Write-Warning "Optional route/publish command is currently unavailable: $name"
            }
        }
        $resolvedRepo = (Resolve-Path -LiteralPath $Repository).Path
        $RunId = New-RunId
        $runPath = Get-RunPath $RunId
        New-Item -ItemType Directory -Path $runPath -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $runPath 'reports') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $runPath 'steering') -Force | Out-Null
        $coordinatorIdentity = New-CoordinatorIdentity
        $supervisorIdentity = New-CoordinatorIdentity
        $supervisorIdentity.mode = 'external-liveness-supervisor'
        $state = [ordered]@{
            schemaVersion = 1; runId = $RunId; status = 'queued'; phase = 'queued'
            risk = $Risk; repository = $resolvedRepo; prompt = $Prompt
            requirementsRevision = 1; configRevision = 1
            createdAt = Get-UtcNow; updatedAt = Get-UtcNow
            coordinatorTerminal = $null; coordinatorProcessId = $null; coordinatorMode = 'external-powershell'
            coordinatorIdentity = $coordinatorIdentity
            supervisorProcessId = $null; supervisorIdentity = $supervisorIdentity
            stopRequested = $false
            notificationReportedAt = $null; notificationReportedStatus = $null
            tasks = @(); fallbackHistory = @(); error = $null
        }
        Write-JsonAtomic (Join-Path $runPath 'state.json') $state
        Copy-Item -LiteralPath (Get-ConfigPath) -Destination (Join-Path $runPath 'config.initial.json')
        Add-AuditEvent $RunId 'run-created' @{ risk = $Risk; repository = $resolvedRepo }
        $coordinator = Join-Path $PSScriptRoot 'coordinator.ps1'
        $logPath = Join-Path $runPath 'coordinator.log'
        $errorPath = Join-Path $runPath 'coordinator.error.log'
        $coordinatorArgs = Format-NativeCommandLine @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $coordinator, '-RunId', $RunId)
        try {
            # `orca terminal create` cannot recover when the desktop runtime is down.
            # Start (or reconnect to) the app before launching the coordinator so a
            # transient app restart does not turn every downstream worker into a
            # runtime_unavailable failure.
            Ensure-OrcaRuntime $RunId | Out-Null
            # Keep the coordinator outside Orca-managed terminals. On Windows this
            # prevents nested Orca CLI startup from merging Path and PATH twice.
            $process = Start-Process -FilePath 'powershell.exe' -ArgumentList $coordinatorArgs -WorkingDirectory $resolvedRepo -WindowStyle Hidden -RedirectStandardOutput $logPath -RedirectStandardError $errorPath -PassThru
            Set-CoordinatorProcessIdentity $RunId $process | Out-Null
            if ($process.WaitForExit(250)) {
                $detail = ''
                if (Test-Path -LiteralPath $errorPath) {
                    $detail = (Get-Content -LiteralPath $errorPath -Raw -Encoding UTF8).Trim()
                }
                if (-not $detail) { $detail = "exit code $($process.ExitCode)" }
                throw "Coordinator exited during startup: $detail"
            }
            $supervisorScript = Join-Path $PSScriptRoot 'supervisor.ps1'
            $supervisorLogPath = Join-Path $runPath 'supervisor.log'
            $supervisorErrorPath = Join-Path $runPath 'supervisor.error.log'
            $supervisorArgs = Format-NativeCommandLine @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $supervisorScript, '-RunId', $RunId)
            $supervisorProcess = Start-Process -FilePath 'powershell.exe' -ArgumentList $supervisorArgs -WorkingDirectory $resolvedRepo -WindowStyle Hidden -RedirectStandardOutput $supervisorLogPath -RedirectStandardError $supervisorErrorPath -PassThru
            $supervisorStartTimeUtc = $null
            $supervisorExecutable = $null
            try { $supervisorStartTimeUtc = $supervisorProcess.StartTime.ToUniversalTime().ToString('o') } catch {}
            try { $supervisorExecutable = $supervisorProcess.Path } catch {}
            Update-RunState $RunId {
                param($s)
                $s.supervisorProcessId = $supervisorProcess.Id
                $s.supervisorIdentity.processId = $supervisorProcess.Id
                $s.supervisorIdentity.processStartTimeUtc = $supervisorStartTimeUtc
                $s.supervisorIdentity.executable = $supervisorExecutable
                $s.supervisorIdentity.launchedAt = Get-UtcNow
            } | Out-Null
            if ($supervisorProcess.WaitForExit(250)) {
                $detail = ''
                if (Test-Path -LiteralPath $supervisorErrorPath) {
                    $detail = (Get-Content -LiteralPath $supervisorErrorPath -Raw -Encoding UTF8).Trim()
                }
                if (-not $detail) { $detail = "exit code $($supervisorProcess.ExitCode)" }
                throw "Liveness supervisor exited during startup: $detail"
            }
            [ordered]@{
                runId = $RunId; status = 'queued'; phase = 'queued'; requirementsRevision = 1
                coordinatorMode = 'external-powershell'; coordinatorProcessId = $process.Id
                coordinatorInstanceId = $coordinatorIdentity.instanceId
                supervisorProcessId = $supervisorProcess.Id
                supervisorInstanceId = $supervisorIdentity.instanceId
            } | ConvertTo-Json
        } catch {
            $message = $_.Exception.Message
            if ($process -and -not $process.HasExited) {
                try { Stop-Process -Id $process.Id -Force -ErrorAction Stop } catch {}
            }
            if ($supervisorProcess -and -not $supervisorProcess.HasExited) { try { Stop-Process -Id $supervisorProcess.Id -Force -ErrorAction Stop } catch {} }
            Set-RunTerminalState $RunId 'failed' $message | Out-Null
            Add-AuditEvent $RunId 'coordinator-start-failed' @{ error = $message }
            throw
        }
    }
    'dry-run' {
        if (-not $Prompt) { throw '-Prompt is required.' }
        & (Join-Path $PSScriptRoot 'coordinator.ps1') -RunId 'dry-run' -DryRun -Prompt $Prompt -Repository $Repository -Risk $Risk
    }
    'steer' {
        if (-not $RunId -or -not $Prompt) { throw '-RunId and -Prompt are required.' }
        $state = Update-RunState $RunId {
            param($s)
            if ($s.status -in @('completed', 'failed', 'stopped')) { throw "Run is terminal: $($s.status)" }
            $s.requirementsRevision = [int]$s.requirementsRevision + 1
        }
        $event = [ordered]@{ revision = $state.requirementsRevision; prompt = $Prompt; at = Get-UtcNow }
        Write-JsonAtomic (Join-Path (Get-RunPath $RunId) "steering\$($state.requirementsRevision).json") $event
        Add-AuditEvent $RunId 'steering' $event
        [ordered]@{ runId = $RunId; accepted = $true; requirementsRevision = $state.requirementsRevision } | ConvertTo-Json
    }
    'status' {
        if (-not $RunId) {
            Get-ChildItem -LiteralPath (Get-OrchestratorRoot) -Directory -ErrorAction SilentlyContinue |
                ForEach-Object { Read-StateSafe (Join-Path $_.FullName 'state.json') } |
                Where-Object { $_ } |
                Sort-Object updatedAt -Descending | ConvertTo-Json -Depth 10
        } else {
            # A malformed agent-authored report must never make the run unobservable.
            $summary = $null
            $summaryError = $null
            try { $summary = New-Summary $RunId } catch { $summaryError = $_.Exception.Message }
            $statusState = Read-JsonFile (Join-Path (Get-RunPath $RunId) 'state.json')
            [ordered]@{
                state = $statusState
                liveness = Get-ProcessLiveness $statusState
                summaryPath = $summary; summaryError = $summaryError
            } | ConvertTo-Json -Depth 20
        }
    }
    'reap' {
        $reaped = @()
        $unsupervised = @()
        $reapStartupGraceSeconds = [int](Get-JsonProperty (Get-OrchestratorConfig).policy 'reapStartupGraceSeconds' 120)
        if ($reapStartupGraceSeconds -lt 0) { $reapStartupGraceSeconds = 120 }
        foreach ($dir in @(Get-ChildItem -LiteralPath (Get-OrchestratorRoot) -Directory -ErrorAction SilentlyContinue)) {
            $state = Read-StateSafe (Join-Path $dir.FullName 'state.json')
            if (-not $state -or (Test-TerminalRunStatus ([string]$state.status))) { continue }
            $alive = $false
            if ($state.coordinatorProcessId) { $p = Get-Process -Id ([int]$state.coordinatorProcessId) -ErrorAction SilentlyContinue; $alive = [bool]($p -and (Test-CoordinatorProcessIdentity $state $p)) }
            else {
                # `start` writes queued state before it records the coordinator PID. A reap
                # in that window would fail a run that is launching normally.
                $createdAt = Get-JsonProperty $state 'createdAt'
                if ($createdAt) {
                    try {
                        $age = ([DateTime]::UtcNow - [DateTimeOffset]::Parse([string]$createdAt).UtcDateTime).TotalSeconds
                        if ($age -lt $reapStartupGraceSeconds) { continue }
                    } catch {}
                }
            }
            if (-not $alive) {
                $previousStatus = [string]$state.status
                $previousPhase = [string]$state.phase
                Set-RunTerminalState $state.runId 'failed' 'coordinator process is not alive (reaped)' | Out-Null
                # A dead coordinator does not stop its workers. Interrupt them before
                # reporting the run terminal, or they keep editing the repository.
                $cleanup = Invoke-RunCleanup $state 'run reaped: coordinator process is not alive' 'failed'
                Update-RunState $state.runId {
                    param($s)
                    if ($s.PSObject.Properties['reapCleanup']) { $s.reapCleanup = @($cleanup) }
                    else { $s | Add-Member -NotePropertyName reapCleanup -NotePropertyValue @($cleanup) }
                } | Out-Null
                # Reaping erases the run's last observed phase, so record it as evidence.
                Add-AuditEvent $state.runId 'reaped' @{
                    previousStatus = $previousStatus; previousPhase = $previousPhase
                    coordinatorProcessId = $state.coordinatorProcessId
                    cleanup = @($cleanup)
                }
                $reaped += $state.runId
                continue
            }
            # The coordinator is alive but nothing supervises it if the supervisor died.
            $liveness = Get-ProcessLiveness $state
            if ($liveness.unsupervised) {
                Add-AuditEvent $state.runId 'supervisor-not-alive' @{
                    supervisorProcessId = $state.supervisorProcessId
                    supervisorHeartbeatAt = $liveness.supervisorHeartbeatAt
                    supervisorHeartbeatAgeSeconds = $liveness.supervisorHeartbeatAgeSeconds
                    runStatus = [string]$state.status
                }
                $unsupervised += $state.runId
            }
        }
        [ordered]@{ reaped = @($reaped); count = @($reaped).Count; unsupervised = @($unsupervised) } | ConvertTo-Json
    }
    'notify-pending' {
        $states = if ($RunId) {
            @(Read-StateSafe (Join-Path (Get-RunPath $RunId) 'state.json'))
        } else {
            @(Get-ChildItem -LiteralPath (Get-OrchestratorRoot) -Directory -ErrorAction SilentlyContinue |
                ForEach-Object { Read-StateSafe (Join-Path $_.FullName 'state.json') })
        }
        $pending = @()
        foreach ($candidate in @($states)) {
            if (-not $candidate -or -not (Test-TerminalRunStatus ([string]$candidate.status))) { continue }
            $reportedAt = Get-JsonProperty $candidate 'notificationReportedAt'
            $reportedStatus = [string](Get-JsonProperty $candidate 'notificationReportedStatus')
            if ($reportedAt -and $reportedStatus -eq [string]$candidate.status) { continue }
            $summaryPath = $null
            $summaryError = $null
            try { $summaryPath = New-Summary ([string]$candidate.runId) } catch { $summaryError = $_.Exception.Message }
            $pending += [ordered]@{
                runId = $candidate.runId
                status = $candidate.status
                phase = $candidate.phase
                error = Get-JsonProperty $candidate 'error'
                tasks = @($candidate.tasks)
                fallbackHistory = @($candidate.fallbackHistory)
                summaryPath = $summaryPath
                summaryError = $summaryError
                updatedAt = $candidate.updatedAt
            }
        }
        [ordered]@{ pending = @($pending); count = @($pending).Count } | ConvertTo-Json -Depth 30
    }
    'notify-ack' {
        if (-not $RunId) { throw '-RunId is required.' }
        $state = Update-RunState $RunId {
            param($s)
            if (-not (Test-TerminalRunStatus ([string]$s.status))) {
                throw "Run is not terminal: $($s.status)"
            }
            $now = Get-UtcNow
            if ($s.PSObject.Properties['notificationReportedAt']) { $s.notificationReportedAt = $now }
            else { $s | Add-Member -NotePropertyName notificationReportedAt -NotePropertyValue $now }
            if ($s.PSObject.Properties['notificationReportedStatus']) { $s.notificationReportedStatus = [string]$s.status }
            else { $s | Add-Member -NotePropertyName notificationReportedStatus -NotePropertyValue ([string]$s.status) }
        }
        Add-AuditEvent $RunId 'notification-reported' @{ status = $state.status; reportedAt = $state.notificationReportedAt }
        [ordered]@{
            runId = $RunId; acknowledged = $true
            status = $state.status; reportedAt = $state.notificationReportedAt
        } | ConvertTo-Json
    }
    'stop' {
        if (-not $RunId) { throw '-RunId is required.' }
        $state = Set-RunTerminalState $RunId 'stopped' $null
        # Shared with `reap`: marking a run terminal must also stop what it started.
        # These calls previously used bare `& orca`, whose stderr is unsafe under
        # ErrorActionPreference 'Stop'.
        $cleanup = Invoke-RunCleanup $state 'run stopped by user' 'stopped'
        Update-RunState $RunId {
            param($s)
            if (-not $s.PSObject.Properties['stopCleanup']) {
                $s | Add-Member -NotePropertyName stopCleanup -NotePropertyValue @()
            }
            $s.stopCleanup = @($cleanup)
        } | Out-Null
        Add-AuditEvent $RunId 'stop-requested' @{ cleanup = @($cleanup) }
        (Read-JsonFile (Join-Path (Get-RunPath $RunId) 'state.json')) | ConvertTo-Json -Depth 20
    }
    'config-show' { Get-OrchestratorConfig | ConvertTo-Json -Depth 30 }
    'config-set' {
        if (-not $Role) { throw '-Role is required.' }
        $path = Get-ConfigPath
        $config = Get-OrchestratorConfig
        $route = Get-Route $config $Role
        Copy-Item -LiteralPath $path -Destination "$path.previous" -Force
        if ($Model) { $route.model = $Model }
        if ($Effort) { $route.effort = $Effort }
        if ($Provider) { $route.provider = $Provider }
        Write-JsonAtomic $path $config
        [ordered]@{ changed = $Role; route = $route; applies = 'next-stage' } | ConvertTo-Json -Depth 10
    }
    'config-rollback' {
        $path = Get-ConfigPath
        $previous = "$path.previous"
        if (-not (Test-Path -LiteralPath $previous)) { throw 'No previous configuration exists.' }
        $current = "$path.rollback-current"
        Copy-Item -LiteralPath $path -Destination $current -Force
        Copy-Item -LiteralPath $previous -Destination $path -Force
        Move-Item -LiteralPath $current -Destination $previous -Force
        Get-OrchestratorConfig | ConvertTo-Json -Depth 30
    }
}
