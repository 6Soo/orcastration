Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-OrchestratorRoot {
    $base = if ($env:APPDATA) { $env:APPDATA } else { [Environment]::GetFolderPath('ApplicationData') }
    Join-Path $base 'Orca\orchestration-runs'
}

function Get-RunPath([string]$RunId) {
    Join-Path (Get-OrchestratorRoot) $RunId
}

function Read-JsonFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "File not found: $Path" }
    Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Write-JsonAtomic([string]$Path, [object]$Value) {
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $temp = Join-Path $directory ('.' + [IO.Path]::GetFileName($Path) + '.' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        $Value | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $temp -Encoding UTF8
        # Move-Item -Force is a delete-then-create, not an atomic replace. When anything
        # else briefly holds the destination - antivirus, a sync client, another reader -
        # the delete fails and the create then reports "Cannot create a file when that file
        # already exists", which is exactly what killed a real run. File.Replace is a
        # single operation. The backup argument must be [NullString]::Value: PowerShell
        # converts $null to an empty string, which Replace rejects as an illegal path.
        $lastError = $null
        for ($attempt = 1; $attempt -le 8; $attempt++) {
            try {
                if (Test-Path -LiteralPath $Path) {
                    [IO.File]::Replace($temp, $Path, [NullString]::Value)
                } else {
                    [IO.File]::Move($temp, $Path)
                }
                return
            } catch {
                $lastError = $_
                Start-Sleep -Milliseconds (50 * $attempt)
            }
        }
        throw "Could not write $Path after 8 attempts: $($lastError.Exception.Message)"
    } finally {
        # A failed replace previously abandoned the temp file in the run directory.
        if (Test-Path -LiteralPath $temp) {
            [void](Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue)
        }
    }
}

function Get-UtcNow { [DateTime]::UtcNow.ToString('o') }

function New-RunId {
    'run-{0}-{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), ([guid]::NewGuid().ToString('N').Substring(0, 8))
}

function Get-SkillRoot { Split-Path -Parent $PSScriptRoot }

function Get-ConfigPath { Join-Path (Get-SkillRoot) 'orchestrator.yaml' }

function Get-OrchestratorConfig {
    Read-JsonFile (Get-ConfigPath)
}

function Assert-Command([string]$Name) {
    if (-not (Get-Command $Name -ErrorAction SilentlyContinue)) { throw "Required command is unavailable: $Name" }
}

function Invoke-NativeCapture([string]$FilePath, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $global:LASTEXITCODE = $null
        $captured = @(& $FilePath @Arguments 2>&1)
        $exitCode = $global:LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    [pscustomobject]@{
        exitCode = $exitCode
        stdout = (@($captured | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ }) -join "`n")
        stderr = (@($captured | Where-Object { $_ -is [Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ }) -join "`n").Trim()
    }
}

function Format-NativeArgument([AllowNull()][string]$Value) {
    # Start-Process -ArgumentList joins array elements without adding the quoting
    # Windows needs, so a path containing a space is silently truncated at the space.
    # Build one correctly escaped command line per CommandLineToArgvW rules instead.
    if ([string]::IsNullOrEmpty($Value)) { return '""' }
    if ($Value -notmatch '[ \t"]') { return $Value }
    $builder = [Text.StringBuilder]::new()
    [void]$builder.Append('"')
    $backslashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') { $backslashes++; continue }
        if ($character -eq '"') {
            [void]$builder.Append('\', ($backslashes * 2) + 1)
            [void]$builder.Append('"')
        } else {
            if ($backslashes -gt 0) { [void]$builder.Append('\', $backslashes) }
            [void]$builder.Append($character)
        }
        $backslashes = 0
    }
    if ($backslashes -gt 0) { [void]$builder.Append('\', $backslashes * 2) }
    [void]$builder.Append('"')
    return $builder.ToString()
}

function Format-NativeCommandLine([string[]]$Arguments) {
    return (@($Arguments) | ForEach-Object { Format-NativeArgument ([string]$_) }) -join ' '
}

function Invoke-BoundedCommand(
    [string]$CommandPath,
    [string[]]$Arguments,
    [int]$TimeoutMilliseconds = 10000
) {
    if ($TimeoutMilliseconds -le 0) { throw 'TimeoutMilliseconds must be positive.' }
    $quote = {
        param([string]$value)
        return "'" + $value.Replace("'", "''") + "'"
    }
    $parts = [Collections.Generic.List[string]]::new()
    $parts.Add('& ' + (& $quote $CommandPath))
    foreach ($argument in @($Arguments)) { $parts.Add((& $quote ([string]$argument))) }
    # powershell.exe reports only its own 0/1 success, so the child exit code has to be
    # forwarded explicitly, otherwise target codes 2/7/42/255 all arrive as 1. A bare
    # `exit $LASTEXITCODE` is not enough: when the launch itself fails nothing sets
    # $LASTEXITCODE and `exit $null` yields 0, turning a failure into success.
    $invocation = $parts -join ' '
    $wrapper = @"
`$ErrorActionPreference = 'Stop'
try { `$OutputEncoding = New-Object Text.UTF8Encoding `$false } catch {}
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding `$false } catch {}
`$global:LASTEXITCODE = `$null
try {
    $invocation
    `$succeeded = `$?
    `$nativeCode = `$global:LASTEXITCODE
    if (`$null -ne `$nativeCode) { exit [int]`$nativeCode }
    if (`$succeeded) { exit 0 }
    exit 1
} catch {
    [Console]::Error.WriteLine(`$_.Exception.Message)
    exit 1
}
"@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wrapper))

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = 'powershell.exe'
    $startInfo.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encoded"
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    # Pin the redirected stream encodings instead of inheriting the ANSI code page,
    # so UTF-8 JSON from Orca/Codex cannot be decoded as cp949.
    $startInfo.StandardOutputEncoding = New-Object Text.UTF8Encoding $false
    $startInfo.StandardErrorEncoding = New-Object Text.UTF8Encoding $false
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    $startedAt = Get-Date
    try {
        if (-not $process.Start()) { throw "Failed to start bounded command: $CommandPath" }
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutMilliseconds)) {
            try { $process.Kill() } catch {}
            try { $process.WaitForExit(2000) | Out-Null } catch {}
            return [pscustomobject]@{
                timedOut = $true; exitCode = $null
                stdout = if ($stdoutTask.IsCompleted) { $stdoutTask.Result } else { '' }
                stderr = if ($stderrTask.IsCompleted) { $stderrTask.Result } else { '' }
                durationMilliseconds = [int]((Get-Date) - $startedAt).TotalMilliseconds
            }
        }
        # Required by .NET before all asynchronous stream events are guaranteed
        # to have drained after process exit.
        $process.WaitForExit()
        return [pscustomobject]@{
            timedOut = $false; exitCode = $process.ExitCode
            stdout = $stdoutTask.Result; stderr = $stderrTask.Result
            durationMilliseconds = [int]((Get-Date) - $startedAt).TotalMilliseconds
        }
    } finally {
        $process.Dispose()
    }
}

function Get-AgentCommand([object]$Route) {
    switch ($Route.provider) {
        'claude' { "claude --model $($Route.model) --effort $($Route.effort) --dangerously-skip-permissions" }
        'agy' { "agy --model $($Route.model) --mode accept-edits --dangerously-skip-permissions" }
        'codex' { "codex --model $($Route.model) -c model_reasoning_effort=`"$($Route.effort)`" --dangerously-bypass-approvals-and-sandbox" }
        default { throw "Unsupported provider: $($Route.provider)" }
    }
}

function Get-Route([object]$Config, [string]$Role) {
    $property = $Config.roles.PSObject.Properties[$Role]
    if (-not $property) { throw "Unknown role: $Role" }
    $property.Value
}

function Add-AuditEvent([string]$RunId, [string]$Type, [object]$Data) {
    $path = Join-Path (Get-RunPath $RunId) 'events.jsonl'
    $event = [ordered]@{ at = Get-UtcNow; type = $Type; data = $Data }
    $mutex = [Threading.Mutex]::new($false, "Local\OrcaOrchestratorEvents-$RunId")
    try {
        if (-not $mutex.WaitOne(15000)) { throw "Timed out acquiring audit lock: $RunId" }
        ($event | ConvertTo-Json -Depth 20 -Compress) | Add-Content -LiteralPath $path -Encoding UTF8
    } finally {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
}

function Test-TerminalRunStatus([string]$Status) {
    return $Status -in @('completed', 'needs-user', 'failed', 'stopped')
}

function Update-RunState([string]$RunId, [scriptblock]$Mutation) {
    $path = Join-Path (Get-RunPath $RunId) 'state.json'
    $mutex = [Threading.Mutex]::new($false, "Local\OrcaOrchestrator-$RunId")
    try {
        if (-not $mutex.WaitOne(15000)) { throw "Timed out acquiring run lock: $RunId" }
        $state = Read-JsonFile $path
        $originalStatus = [string]$state.status
        $originalPhase = [string]$state.phase
        $originalError = if ($state.PSObject.Properties['error']) { $state.error } else { $null }
        $originalStopRequested = if ($state.PSObject.Properties['stopRequested']) { [bool]$state.stopRequested } else { $false }
        & $Mutation $state
        # A terminal run is immutable. In particular, a coordinator exception that
        # races with a user stop must never rewrite stopped as failed or running.
        if ((Test-TerminalRunStatus $originalStatus) -and ([string]$state.status -ne $originalStatus)) {
            $state.status = $originalStatus
            $state.phase = $originalPhase
            if ($state.PSObject.Properties['error']) {
                $state.error = $originalError
            } else {
                $state | Add-Member -NotePropertyName error -NotePropertyValue $originalError
            }
            if ($state.PSObject.Properties['stopRequested']) {
                $state.stopRequested = $originalStopRequested
            } else {
                $state | Add-Member -NotePropertyName stopRequested -NotePropertyValue $originalStopRequested
            }
        }
        $state.updatedAt = Get-UtcNow
        Write-JsonAtomic $path $state
        $state
    } finally {
        try { $mutex.ReleaseMutex() } catch {}
        $mutex.Dispose()
    }
}

function Set-RunTerminalState(
    [string]$RunId,
    [ValidateSet('completed', 'needs-user', 'failed', 'stopped')][string]$Status,
    [AllowNull()][string]$ErrorMessage
) {
    Update-RunState $RunId {
        param($state)
        if (Test-TerminalRunStatus ([string]$state.status)) { return }
        $state.status = $Status
        $state.phase = $Status
        if ($Status -eq 'stopped') { $state.stopRequested = $true }
        if ($Status -eq 'failed') {
            if ($state.PSObject.Properties['error']) { $state.error = $ErrorMessage }
            else { $state | Add-Member -NotePropertyName error -NotePropertyValue $ErrorMessage }
        }
    }
}

function New-CoordinatorIdentity {
    [ordered]@{
        instanceId = [guid]::NewGuid().ToString('N')
        mode = 'external-powershell'
        processId = $null
        processStartTimeUtc = $null
        executable = $null
        launchedAt = $null
        terminalHandle = $null
    }
}

function Set-CoordinatorProcessIdentity([string]$RunId, [Diagnostics.Process]$Process) {
    $startTimeUtc = $null
    $executable = $null
    try { $startTimeUtc = $Process.StartTime.ToUniversalTime().ToString('o') } catch {}
    try { $executable = $Process.Path } catch {}
    Update-RunState $RunId {
        param($state)
        $state.coordinatorProcessId = $Process.Id
        if (-not $state.PSObject.Properties['coordinatorIdentity']) {
            $state | Add-Member -NotePropertyName coordinatorIdentity -NotePropertyValue ([pscustomobject](New-CoordinatorIdentity))
        }
        $state.coordinatorIdentity.processId = $Process.Id
        $state.coordinatorIdentity.processStartTimeUtc = $startTimeUtc
        $state.coordinatorIdentity.executable = $executable
        $state.coordinatorIdentity.launchedAt = Get-UtcNow
    }
}

function Test-CoordinatorProcessIdentity([object]$State, [Diagnostics.Process]$Process) {
    if ($null -eq $Process) { return $false }
    if (-not $State.PSObject.Properties['coordinatorIdentity']) {
        # Legacy runs have only a PID. Preserve compatibility, but new runs always
        # carry a process start time to protect against PID reuse.
        return ([int]$State.coordinatorProcessId -eq $Process.Id)
    }
    return Test-ProcessIdentity $State.coordinatorIdentity $Process
}

function Test-ProcessIdentity([object]$Identity, [Diagnostics.Process]$Process) {
    if ($null -eq $Process -or $null -eq $Identity) { return $false }
    $identity = $Identity
    if ([int]$identity.processId -ne $Process.Id) { return $false }
    if (-not $identity.processStartTimeUtc) { return $true }
    try {
        $actual = $Process.StartTime.ToUniversalTime()
        $expected = [DateTimeOffset]::Parse([string]$identity.processStartTimeUtc).UtcDateTime
        return ([Math]::Abs(($actual - $expected).TotalSeconds) -lt 1)
    } catch {
        return $false
    }
}

function Get-WorkerWatchdogDecision(
    [object]$Worker,
    [AllowNull()][object]$Task,
    [int]$AcceptanceTimeoutSeconds = 60,
    [int]$HeartbeatTimeoutSeconds = 180,
    [datetime]$Now = (Get-Date),
    [int]$NoProgressTimeoutSeconds = 0
) {
    $status = if ($null -eq $Task) { '' } else { [string]$Task.status }
    if ($status -in @('completed', 'done', 'failed', 'cancelled')) {
        return [pscustomobject]@{ expired = $false; reason = $null; status = $status; accepted = $true }
    }

    $nowUtc = $Now.ToUniversalTime()
    $started = [DateTimeOffset]::Parse([string]$Worker.startedAt).UtcDateTime
    $heartbeatValue = if ($Worker.PSObject.Properties['lastHeartbeatAt'] -and $Worker.lastHeartbeatAt) {
        [string]$Worker.lastHeartbeatAt
    } else {
        $null
    }
    if ($null -ne $Task) {
        foreach ($name in @('lastHeartbeatAt', 'last_heartbeat_at', 'heartbeatAt', 'heartbeat_at')) {
            $property = $Task.PSObject.Properties[$name]
            if ($property -and $property.Value) { $heartbeatValue = [string]$property.Value; break }
        }
    }
    # Orca keeps an actively injected worker in `dispatched` until worker_done.
    # Treat that state as accepted only when both runtime-issued identifiers match
    # the worker we launched; status text alone is not sufficient evidence.
    $taskDispatchId = if ($null -ne $Task) {
        [string](Get-JsonProperty $Task 'dispatch_id' (Get-JsonProperty $Task 'dispatchId' ''))
    } else { '' }
    $taskAssignee = if ($null -ne $Task) {
        [string](Get-JsonProperty $Task 'assignee_handle' (Get-JsonProperty $Task 'assigneeHandle' ''))
    } else { '' }
    $dispatchConfirmed = (
        $status -eq 'dispatched' -and
        $taskDispatchId -and $taskDispatchId -eq [string]$Worker.dispatchId -and
        $taskAssignee -and $taskAssignee -eq [string]$Worker.terminal
    )
    $accepted = (
        ($Worker.PSObject.Properties['acceptedAt'] -and [bool]$Worker.acceptedAt) -or
        ($status -notin @('', 'ready', 'queued', 'dispatched')) -or
        $dispatchConfirmed -or
        [bool]$heartbeatValue
    )
    if (-not $accepted -and (($nowUtc - $started).TotalSeconds -ge $AcceptanceTimeoutSeconds)) {
        return [pscustomobject]@{
            expired = $true; reason = 'worker-acceptance-timeout'; status = $status; accepted = $false
        }
    }
    if ($heartbeatValue) {
        $heartbeat = [DateTimeOffset]::Parse($heartbeatValue).UtcDateTime
        if (($nowUtc - $heartbeat).TotalSeconds -ge $HeartbeatTimeoutSeconds) {
            return [pscustomobject]@{
                expired = $true; reason = 'worker-heartbeat-timeout'; status = $status; accepted = $true
            }
        }
    } elseif ($accepted -and $NoProgressTimeoutSeconds -gt 0 -and (($nowUtc - $started).TotalSeconds -ge $NoProgressTimeoutSeconds)) {
        return [pscustomobject]@{
            expired = $true; reason = 'worker-no-progress-timeout'; status = $status; accepted = $true
        }
    }
    [pscustomobject]@{ expired = $false; reason = $null; status = $status; accepted = $accepted }
}

function Get-RunLivenessDecision(
    [AllowNull()][object]$State,
    [bool]$CoordinatorAlive = $true,
    [hashtable]$TaskById = @{},
    [hashtable]$TerminalByHandle = @{},
    [int]$PreviousStallCount = 0,
    [int]$AcceptanceTimeoutSeconds = 60,
    [int]$HeartbeatTimeoutSeconds = 180,
    [int]$RequiredConsecutiveStalls = 2,
    [int]$StallGraceSeconds = 30,
    [int]$CoordinatorStateStaleSeconds = 300,
    [bool]$TaskSnapshotAvailable = $true,
    [bool]$TerminalSnapshotAvailable = $true,
    [AllowNull()][string]$RunStatus,
    [int]$ActiveWorkers = 0,
    [AllowNull()][Nullable[datetime]]$LastProgressAt,
    [int]$ConsecutiveStalls = 0,
    [AllowNull()][string]$ModelVerdict,
    [datetime]$Now = (Get-Date),
    [int]$NoProgressTimeoutSeconds = 0,
    [AllowNull()][string]$StallFirstObservedAt
) {
    # Pure compact policy surface used by regression tests and callers that
    # already reduced the runtime state to deterministic signals.
    if ($null -eq $State) {
        if ($RunStatus -in @('completed', 'needs-user', 'failed', 'stopped')) {
            return [pscustomobject]@{ action = 'none'; reason = "run-terminal:$RunStatus"; deterministic = $true; stallCount = 0 }
        }
        if (-not $CoordinatorAlive) {
            return [pscustomobject]@{ action = 'mark-failed'; reason = 'coordinator-process-not-alive'; deterministic = $true; stallCount = $ConsecutiveStalls }
        }
        $progressAge = if ($null -ne $LastProgressAt) {
            ($Now.ToUniversalTime() - ([datetime]$LastProgressAt).ToUniversalTime()).TotalSeconds
        } else {
            0
        }
        if ($progressAge -lt $CoordinatorStateStaleSeconds) {
            return [pscustomobject]@{ action = 'none'; reason = 'recent-progress'; deterministic = $true; stallCount = 0 }
        }
        # Two independent deterministic observations plus model agreement are
        # required. The model verdict by itself never changes the run.
        if ($ConsecutiveStalls -ge 2 -and $ModelVerdict -in @('stalled', 'failed', 'needs-intervention')) {
            return [pscustomobject]@{ action = 'needs-intervention'; reason = 'repeated-corroborated-stall'; deterministic = $true; stallCount = $ConsecutiveStalls }
        }
        return [pscustomobject]@{ action = 'none'; reason = 'unconfirmed-stall'; deterministic = $true; stallCount = $ConsecutiveStalls }
    }
    if ($State.stopRequested -or [string]$State.status -eq 'stopped') {
        return [pscustomobject]@{
            action = 'none'; reason = 'run-stopped-by-user'; deterministic = $true; stallCount = 0
        }
    }
    if (Test-TerminalRunStatus ([string]$State.status)) {
        return [pscustomobject]@{
            action = 'none'; reason = "run-terminal:$($State.status)"; deterministic = $true; stallCount = 0
        }
    }
    if (-not $CoordinatorAlive) {
        return [pscustomobject]@{
            action = 'mark-failed'; reason = 'coordinator-process-not-alive'; deterministic = $true
            stallCount = $PreviousStallCount + 1
        }
    }

    $reasons = [Collections.Generic.List[string]]::new()
    $oldestCandidateSeconds = 0.0
    $coordinatorTimestamp = if ($State.PSObject.Properties['coordinatorHeartbeatAt'] -and $State.coordinatorHeartbeatAt) {
        [string]$State.coordinatorHeartbeatAt
    } else {
        [string]$State.updatedAt
    }
    try {
        $coordinatorAge = ($Now.ToUniversalTime() - [DateTimeOffset]::Parse($coordinatorTimestamp).UtcDateTime).TotalSeconds
        if (@($State.tasks).Count -eq 0 -and $coordinatorAge -ge $CoordinatorStateStaleSeconds) {
            $reasons.Add('coordinator-state-stale-without-workers')
            $oldestCandidateSeconds = $coordinatorAge
        }
    } catch {}
    foreach ($worker in @($State.tasks)) {
        $task = $null
        if ($TaskSnapshotAvailable -and $worker.taskId -and $TaskById.ContainsKey([string]$worker.taskId)) {
            $task = $TaskById[[string]$worker.taskId]
        }
        if ($TaskSnapshotAvailable) {
            $watchdog = Get-WorkerWatchdogDecision -Worker $worker -Task $task -AcceptanceTimeoutSeconds $AcceptanceTimeoutSeconds -HeartbeatTimeoutSeconds $HeartbeatTimeoutSeconds -NoProgressTimeoutSeconds $NoProgressTimeoutSeconds -Now $Now
            if ($watchdog.expired) {
                $reasons.Add("$($watchdog.reason):$($worker.taskId)")
                try {
                $age = ($Now.ToUniversalTime() - [DateTimeOffset]::Parse([string]$worker.startedAt).UtcDateTime).TotalSeconds
                    if ($age -gt $oldestCandidateSeconds) { $oldestCandidateSeconds = $age }
                } catch {}
            }
        }
        if ($TerminalSnapshotAvailable -and $worker.terminal -and -not $TerminalByHandle.ContainsKey([string]$worker.terminal)) {
            $reasons.Add("worker-terminal-missing:$($worker.terminal)")
        }
    }
    if ($reasons.Count -eq 0) {
        return [pscustomobject]@{
            action = 'none'; reason = 'no-deterministic-stall-signal'; deterministic = $true; stallCount = 0
            stallFirstObservedAt = $null
        }
    }

    # Grace must run from when the stall was FIRST observed, not from the worker's age.
    # Measuring worker age gave a 45-minute-old healthy worker no grace at all: two stale
    # snapshots 15 seconds apart were enough to request intervention.
    $stallCount = $PreviousStallCount + 1
    $firstObserved = $StallFirstObservedAt
    if (-not $firstObserved) { $firstObserved = $Now.ToUniversalTime().ToString('o') }
    $stallAgeSeconds = 0.0
    try {
        $stallAgeSeconds = ($Now.ToUniversalTime() - [DateTimeOffset]::Parse([string]$firstObserved).UtcDateTime).TotalSeconds
    } catch { $firstObserved = $Now.ToUniversalTime().ToString('o') }
    $pastGrace = $stallAgeSeconds -ge $StallGraceSeconds
    $action = if ($stallCount -ge $RequiredConsecutiveStalls -and $pastGrace) { 'needs-intervention' } else { 'none' }
    [pscustomobject]@{
        action = $action
        reason = ($reasons -join ';')
        deterministic = $true
        stallCount = $stallCount
        stallFirstObservedAt = $firstObserved
        stallAgeSeconds = [int]$stallAgeSeconds
        oldestCandidateSeconds = [int]$oldestCandidateSeconds
    }
}

function Get-JsonProperty([AllowNull()][object]$Object, [string]$Name, [AllowNull()][object]$Default = $null) {
    # Worker reports are authored by LLM agents, so any field may be absent. Under
    # Set-StrictMode a bare property read throws, which would take down New-Summary -
    # the one artifact the user actually reads - and with it `orchestrate.ps1 status`.
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if (-not $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function Format-TokenCount($Value) {
    if ($null -eq $Value) { return (Get-OrchestratorConfig).reporting.agyUnavailableLabel }
    $number = [double]$Value
    if ($number -ge 1000000) { return ('{0:0.0}m' -f ($number / 1000000)) }
    if ($number -ge 1000) { return ('{0:0.0}k' -f ($number / 1000)) }
    return [string][int64]$number
}

function New-Summary([string]$RunId) {
    $runPath = Get-RunPath $RunId
    $state = Read-JsonFile (Join-Path $runPath 'state.json')
    $reports = @()
    $reportDir = Join-Path $runPath 'reports'
    if (Test-Path -LiteralPath $reportDir) {
        $reports = @(Get-ChildItem -LiteralPath $reportDir -Filter '*.json' | ForEach-Object {
            try { Read-JsonFile $_.FullName } catch { $null }
        } | Where-Object { $_ })
    }
    $known = 0L
    $missing = $false
    $reporting = (Get-OrchestratorConfig).reporting
    $labels = $reporting.labels
    $lines = [Collections.Generic.List[string]]::new()
    $lines.Add("# $($labels.title): $RunId")
    $lines.Add('')
    $stateRevision = [int](Get-JsonProperty $state 'requirementsRevision' 1)
    $lines.Add("- $($labels.status): $(Get-JsonProperty $state 'status' 'unknown')")
    $lines.Add("- $($labels.phase): $(Get-JsonProperty $state 'phase' 'unknown')")
    $lines.Add("- $($labels.requirementsRevision): $stateRevision")
    $lines.Add('')
    $lines.Add("| $($labels.model) | $($labels.role) | $($labels.work) | $($labels.result) | $($labels.tokens) |")
    $lines.Add('|---|---|---|---|---:|')
    foreach ($report in $reports) {
        $usage = Get-JsonProperty $report 'usage'
        $inputTokens = Get-JsonProperty $usage 'inputTokens'
        $outputTokens = Get-JsonProperty $usage 'outputTokens'
        if ($null -eq $inputTokens -or $null -eq $outputTokens) {
            $tokens = $reporting.agyUnavailableLabel
            $missing = $true
        } else {
            $total = [int64]$inputTokens + [int64]$outputTokens
            $known += $total
            $tokens = Format-TokenCount $total
        }
        $reportRevision = [int](Get-JsonProperty $report 'requirementsRevision' 0)
        $suffix = if ($reportRevision -gt 0 -and $reportRevision -lt $stateRevision) { ' (stale)' } else { '' }
        $summary = ([string](Get-JsonProperty $report 'summary' '')).Replace('|', '\|').Replace("`r", ' ').Replace("`n", ' ')
        $actualModel = Get-JsonProperty $report 'actualModel' 'unknown'
        $role = Get-JsonProperty $report 'role' 'unknown'
        $reportStatus = Get-JsonProperty $report 'status' 'unknown'
        $lines.Add("| $actualModel | $role | $summary | $reportStatus$suffix | $tokens |")
    }
    $lines.Add('')
    $label = if ($missing) { $labels.knownTokens } else { $labels.totalTokens }
    $lines.Add("- ${label}: $(Format-TokenCount $known)")
    $fallbackHistory = @(Get-JsonProperty $state 'fallbackHistory' @())
    if ($fallbackHistory.Count -gt 0) {
        $lines.Add("- $($labels.fallback): " + (($fallbackHistory | ForEach-Object { "$($_.from) -> $($_.to) ($($_.reason))" }) -join '; '))
    }
    $summaryPath = Join-Path $runPath 'summary.md'
    $lines | Set-Content -LiteralPath $summaryPath -Encoding UTF8
    $summaryPath
}

Export-ModuleMember -Function *
