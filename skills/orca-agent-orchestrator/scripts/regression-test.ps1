$ErrorActionPreference = 'Stop'
$scriptRoot = $PSScriptRoot
$skillRoot = Split-Path -Parent $scriptRoot
$coordinatorPath = Join-Path $scriptRoot 'coordinator.ps1'
$modulePath = Join-Path $scriptRoot 'Orchestrator.Core.psm1'

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw "REGRESSION ASSERTION FAILED: $Message" }
}

function Get-FunctionText([string]$Path, [string]$Name) {
    $tokens = $null
    $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile(
        $Path,
        [ref]$tokens,
        [ref]$errors
    )
    Assert (@($errors).Count -eq 0) "$([IO.Path]::GetFileName($Path)) parses without errors"
    $function = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
            $node.Name -eq $Name
    }, $true))[0]
    Assert ($null -ne $function) "function $Name exists"
    return $function.Extent.Text
}

function Assert-Ordered([string]$Text, [string]$Earlier, [string]$Later, [string]$Message) {
    $earlierIndex = $Text.IndexOf($Earlier, [StringComparison]::OrdinalIgnoreCase)
    $laterIndex = $Text.IndexOf($Later, [StringComparison]::OrdinalIgnoreCase)
    Assert ($earlierIndex -ge 0) "$Message (missing earlier marker: $Earlier)"
    Assert ($laterIndex -ge 0) "$Message (missing later marker: $Later)"
    Assert ($earlierIndex -lt $laterIndex) $Message
}

Import-Module $modulePath -Force

# Every Orca RPC must fail closed on a native process failure, malformed JSON, or
# a top-level RPC failure. PowerShell 5 does not promote a native non-zero exit
# code to a terminating error merely because ErrorActionPreference is Stop.
$invokeOrca = Get-FunctionText $coordinatorPath 'Invoke-OrcaJson'
$coordinatorText = Get-Content -LiteralPath $coordinatorPath -Raw -Encoding UTF8
Assert ($invokeOrca -match 'Invoke-NativeCapture') 'Orca calls use the tested native capture primitive'
Assert ($invokeOrca -match '(?i)\bok\b') 'top-level RPC ok field is validated'
Assert ($invokeOrca -match '(?i)ConvertFrom-Json') 'Orca output must parse as JSON'
Assert ($invokeOrca -match '(?i)throw') 'invalid native/RPC results fail closed'
Assert ($invokeOrca -match '\$nativeExitCode') 'native exit code is checked explicitly'
Assert ($invokeOrca -match '\$null\s+-ne\s+\$nativeExitCode') 'a missing PS5 exit code is not itself classified as native failure'
Assert ($invokeOrca -match 'errorCode') 'RPC error codes are preserved in audit evidence'
Assert ($invokeOrca -match 'errorMessage') 'RPC error messages are preserved in audit evidence'
$nativeCapture = Get-FunctionText $modulePath 'Invoke-NativeCapture'
Assert ($nativeCapture -match '\$global:LASTEXITCODE') 'native exit code is read from global scope'
Assert (-not ($nativeCapture -match '(?m)^\s*\$LASTEXITCODE\s*=')) 'native exit code is not locally shadowed'
Assert ($nativeCapture -match "ErrorActionPreference = 'Continue'") 'native stderr is captured under Continue preference'
Assert ($nativeCapture -match 'ErrorRecord') 'native stderr is separated from stdout'

# A 1200-character prompt must not enter the simple path under the 700-character budget.
Assert (([string]('x' * 1200)).Length -gt [int](Get-OrchestratorConfig).policy.simpleMode.maxPromptCharacters) 'long prompt exceeds simple budget'
Assert ($coordinatorText -notmatch '\[string\]\$State\.prompt\.Length') 'prompt length cast applies to the prompt value'

# Exercise the real PowerShell 5 invocation path with an app-down-shaped Orca
# fixture: native exit 0 plus ok=false must be an RPC failure, never a native
# process failure. A PATH-scoped cmd fixture keeps this deterministic regardless
# of whether the desktop app happens to be running.
Invoke-Expression (Get-FunctionText $coordinatorPath 'Find-FirstStringProperty')
Invoke-Expression (Get-FunctionText $coordinatorPath 'Get-NestedValue')
Invoke-Expression $invokeOrca
$rpcFixtureRoot = Join-Path ([IO.Path]::GetTempPath()) ('orca-rpc-fixture-' + [guid]::NewGuid().ToString('N'))
$previousPath = $env:PATH
$previousAppDataForRpc = $env:APPDATA
$hadRunId = Test-Path Variable:RunId
$previousRunId = if ($hadRunId) { Get-Variable RunId -ValueOnly } else { $null }
try {
    New-Item -ItemType Directory -Path $rpcFixtureRoot -Force | Out-Null
    $fixturePath = Join-Path $rpcFixtureRoot 'orca.cmd'
    @(
        '@echo off'
        'echo {"id":"fixture","ok":false,"error":{"code":"runtime_unavailable","message":"Could not connect to the running Orca app."}}'
        'exit /b 0'
    ) | Set-Content -LiteralPath $fixturePath -Encoding ASCII
    $env:PATH = $rpcFixtureRoot + [IO.Path]::PathSeparator + $previousPath
    $env:APPDATA = Join-Path $rpcFixtureRoot 'appdata'
    $RunId = 'rpc-app-down-fixture'
    New-Item -ItemType Directory -Path (Get-RunPath $RunId) -Force | Out-Null
    $fixtureError = $null
    try {
        Invoke-OrcaJson 'terminal list' @('terminal', 'list', '--json') | Out-Null
    } catch {
        $fixtureError = $_.Exception.Message
    }
    $rpcAuditEvents = @(Get-Content -LiteralPath (Join-Path (Get-RunPath $RunId) 'events.jsonl') -Encoding UTF8 | ForEach-Object {
        $_ | ConvertFrom-Json
    })
    Assert ($fixtureError -match 'runtime_unavailable') "exit 0 + ok=false surfaces the RPC error code (actual: $fixtureError)"
    Assert (@($rpcAuditEvents | Where-Object { $_.type -eq 'orca-rpc-failed' }).Count -eq 1) 'app-down fixture emits one RPC failure event'
    Assert (@($rpcAuditEvents | Where-Object { $_.type -eq 'orca-command-failed' }).Count -eq 0) 'app-down fixture is not misclassified as native failure'
    $rpcEvent = @($rpcAuditEvents | Where-Object { $_.type -eq 'orca-rpc-failed' })[0]
    Assert ($null -eq $rpcEvent.data.nativeExitCode -or [int]$rpcEvent.data.nativeExitCode -eq 0) 'app-down fixture never invents a non-zero native exit code'
    Assert ($rpcEvent.data.errorCode -eq 'runtime_unavailable') 'app-down fixture preserves the RPC error code'
} finally {
    $env:PATH = $previousPath
    $env:APPDATA = $previousAppDataForRpc
    if ($hadRunId) { $RunId = $previousRunId } else { Remove-Variable RunId -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $rpcFixtureRoot) {
        Remove-Item -LiteralPath $rpcFixtureRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# tui-idle alone is insufficient. Claude can expose its startup banner as idle
# before an input prompt exists. Require an affirmative wait result followed by
# provider-aware, stable readiness observations.
$waitReady = Get-FunctionText $coordinatorPath 'Wait-AgentReady'
Assert ($waitReady -match '(?i)satisfied') 'wait.satisfied=false is rejected'
Assert ($waitReady -match 'Test-AgentReadyOutput') 'Claude readiness checks terminal output, not only tui-idle'
Assert ($waitReady -match '(?i)stable|consecutive|readyCount') 'agent readiness requires stable observations'
$readyProbe = Get-FunctionText $coordinatorPath 'Test-AgentReadyOutput'
Assert ($readyProbe -match '(?i)claude') 'readiness detector has an explicit Claude path'
Assert ($readyProbe -match '(?i)banner|welcome|prompt|input') 'Claude startup banner is distinguished from an input-ready prompt'
Assert ($readyProbe -notmatch [char]0xFFFD) 'readiness regex contains no Unicode replacement characters'
Assert ($readyProbe -match '0x276F|\\u276F|\\x\{276F\}') 'Claude prompt glyph is represented with an encoding-stable escape'

# Load only the two pure readiness helpers so banner/prompt fixtures exercise
# actual behavior without starting coordinator.ps1.
Invoke-Expression $readyProbe
$claudeBannerOnly = [pscustomobject]@{
    result = [pscustomobject]@{
        terminal = [pscustomobject]@{
            status = 'running'
            tail = @('Welcome to Claude Code')
        }
    }
}
Assert (-not (Test-AgentReadyOutput $claudeBannerOnly 'claude')) 'Claude startup banner alone is never input-ready'
$claudePromptReady = [pscustomobject]@{
    result = [pscustomobject]@{
        terminal = [pscustomobject]@{
            status = 'running'
            tail = @('Claude Code', [string][char]0x276F)
        }
    }
}
Assert (Test-AgentReadyOutput $claudePromptReady 'claude') 'Claude banner plus prompt glyph is input-ready'

# A dispatch record is not proof of delivery. The injected acknowledgement must
# be true before the lifecycle can advance to worker-dispatched.
$startWorker = Get-FunctionText $coordinatorPath 'Start-Worker'
Assert ($startWorker -match '(?i)injected') 'dispatch result injected=false is rejected'
Assert-Ordered $startWorker 'injected' 'worker-dispatched' 'worker-dispatched is emitted only after injection acknowledgement'
Assert ($startWorker -match 'terminal-created') 'terminal creation is audited separately'
Assert ($startWorker -match 'Wait-AgentReady') 'worker dispatch blocks on stabilized agent readiness'
Assert ($waitReady -match "'agent-ready'") 'agent readiness is audited separately'
Assert ($startWorker -match 'task-created') 'task creation is audited separately'
Assert ($startWorker -match 'dispatch-recorded') 'dispatch recording is audited separately'

# A delivered prompt must still be accepted by the worker. Absence of acceptance
# or later heartbeats must terminate quickly and audibly rather than consuming
# the legacy 180-minute generic wait.
$waitWorker = Get-FunctionText $coordinatorPath 'Wait-Worker'
Assert ($waitWorker -match 'Get-WorkerWatchdogDecision') 'worker wait invokes the lifecycle watchdog'
Assert ($waitWorker -match 'acceptance-timeout') 'missing worker acceptance emits a distinct audit event'
Assert ($waitWorker -match 'heartbeat-stale') 'missing heartbeat emits a distinct audit event'
Assert ($waitWorker -match 'worker-accepted') 'worker acceptance is audited before long-running heartbeat monitoring'
Assert ($waitWorker -match '(?i)heartbeat') 'worker heartbeat state is inspected'
$workerWatchdog = Get-FunctionText $modulePath 'Get-WorkerWatchdogDecision'
Assert ($workerWatchdog -match 'worker-acceptance-timeout') 'watchdog returns a distinct worker acceptance reason'
Assert ($workerWatchdog -match 'worker-heartbeat-timeout') 'watchdog returns a distinct worker heartbeat reason'

$config = Get-OrchestratorConfig
$lifecycle = $config.policy.workerLifecycle
Assert ($null -ne $lifecycle) 'worker lifecycle policy exists'
Assert ([int]$lifecycle.acceptanceTimeoutSeconds -gt 0) 'acceptance timeout is positive'
Assert ([int]$lifecycle.heartbeatTimeoutSeconds -gt [int]$lifecycle.acceptanceTimeoutSeconds) 'heartbeat timeout exceeds acceptance timeout'
Assert ([int]$lifecycle.pollIntervalSeconds -gt 0) 'watchdog polling interval is positive'

# The run-level supervisor is deliberately isolated from the coordinator's
# failure domain. It may ask Sol Low to interpret ambiguous evidence, but a
# single model verdict can never stop an otherwise healthy run.
$supervisorRoute = $config.roles.'supervisor.liveness'
Assert ($null -ne $supervisorRoute) 'supervisor.liveness route exists'
Assert ($supervisorRoute.provider -eq 'codex') 'liveness supervisor uses the Codex provider'
Assert ($supervisorRoute.model -eq 'gpt-5.6-sol') 'liveness supervisor uses gpt-5.6-sol'
Assert ($supervisorRoute.effort -eq 'low') 'liveness supervisor uses low reasoning effort'

$orchestratePath = Join-Path $scriptRoot 'orchestrate.ps1'
$orchestrateText = Get-Content -LiteralPath $orchestratePath -Raw -Encoding UTF8
$supervisorPath = Join-Path $scriptRoot 'supervisor.ps1'
Assert (Test-Path -LiteralPath $supervisorPath) 'run-level supervisor has a dedicated script'
$supervisorText = Get-Content -LiteralPath $supervisorPath -Raw -Encoding UTF8
Assert ($orchestrateText -match '(?i)supervisor\.ps1') 'start command launches the dedicated supervisor'
Assert ($orchestrateText -match '(?i)\$supervisorProcess\s*=\s*Start-Process') 'supervisor is launched as its own external process'
Assert ($orchestrateText -match '(?i)\$process\s*=\s*Start-Process') 'coordinator is launched as a separate external process'
Assert ($orchestrateText -match '(?i)WindowStyle\s+Hidden') 'coordinator and supervisor processes remain hidden'
Assert ($orchestrateText -match '(?i)supervisorProcessId') 'supervisor process identity is persisted separately'
Assert ($supervisorText -match '(?i)deterministic') 'deterministic liveness signals are evaluated before model interpretation'
Assert ($supervisorText -match '(?i)stall') 'supervisor tracks repeated stall observations'
Assert ($supervisorText -match '(?i)completed|failed|stopped|needs-user') 'supervisor recognizes explicit terminal run states'
Assert ($supervisorText -match '(?i)healthy') 'supervisor has an explicit healthy/no-action outcome'
Assert ($supervisorText -match '(?i)single|one.*verdict|verdict.*alone|model.*stop') 'one LLM verdict alone cannot stop a run'
Assert ($supervisorText -match '(?i)supervisor-observation') 'every supervisor observation is audited'
Assert ($supervisorText -match '(?i)supervisor-action') 'supervisor actions are audited separately'
Assert ($supervisorText -match '(?i)usage|inputTokens|outputTokens') 'supervisor model usage is recorded'

# Static ordering guards the most important safety property even when the
# implementation is later refactored: an LLM opinion must be corroborated by
# deterministic repeated-stall or explicit terminal evidence before mutation.
$modelVerdictIndex = $supervisorText.IndexOf('verdict', [StringComparison]::OrdinalIgnoreCase)
$actionIndex = $supervisorText.IndexOf('supervisor-action', [StringComparison]::OrdinalIgnoreCase)
Assert ($modelVerdictIndex -ge 0) 'supervisor model verdict is represented'
Assert ($actionIndex -gt $modelVerdictIndex) 'supervisor action follows verdict corroboration'
Assert ($supervisorText -match '(?i)stallCount|consecutiveStall|repeatedStall') 'repeated stalls require an accumulated count'

# Exercise the policy independently from the polling script. This prevents a
# future prompt or model wording change from converting an opinion into a stop.
$now = [DateTime]::UtcNow
$healthyDespiteBadVerdict = Get-RunLivenessDecision `
    -RunStatus 'running' `
    -CoordinatorAlive $true `
    -ActiveWorkers 1 `
    -LastProgressAt $now.AddSeconds(-10) `
    -Now $now `
    -ConsecutiveStalls 0 `
    -ModelVerdict 'stalled'
Assert ($healthyDespiteBadVerdict.action -eq 'none') 'a healthy run ignores one false-positive LLM stall verdict'

$singleStall = Get-RunLivenessDecision `
    -RunStatus 'running' `
    -CoordinatorAlive $true `
    -ActiveWorkers 1 `
    -LastProgressAt $now.AddMinutes(-10) `
    -Now $now `
    -ConsecutiveStalls 1 `
    -ModelVerdict 'stalled'
Assert ($singleStall.action -eq 'none') 'one ambiguous stall observation cannot mutate the run'

$repeatedCorroboratedStall = Get-RunLivenessDecision `
    -RunStatus 'running' `
    -CoordinatorAlive $true `
    -ActiveWorkers 1 `
    -LastProgressAt $now.AddMinutes(-10) `
    -Now $now `
    -ConsecutiveStalls 2 `
    -ModelVerdict 'stalled'
Assert ($repeatedCorroboratedStall.action -eq 'needs-intervention') 'repeated deterministic stall plus model agreement requests intervention'

$coordinatorDeath = Get-RunLivenessDecision `
    -RunStatus 'running' `
    -CoordinatorAlive $false `
    -ActiveWorkers 0 `
    -LastProgressAt $now.AddMinutes(-10) `
    -Now $now `
    -ConsecutiveStalls 0 `
    -ModelVerdict 'healthy'
Assert ($coordinatorDeath.action -eq 'mark-failed') 'an unambiguous coordinator death is marked failed despite model disagreement'
Assert ($coordinatorDeath.deterministic -eq $true) 'coordinator death decision is identified as deterministic'

$alreadyStopped = Get-RunLivenessDecision `
    -RunStatus 'stopped' `
    -CoordinatorAlive $false `
    -ActiveWorkers 0 `
    -LastProgressAt $now.AddMinutes(-10) `
    -Now $now `
    -ConsecutiveStalls 5 `
    -ModelVerdict 'terminal'
Assert ($alreadyStopped.action -eq 'none') 'supervisor observes but never rewrites a user-stopped run'

# Terminal run states are monotonic. In particular, an exception raised while
# stopping must never rewrite stopped to failed.
$previousAppData = $env:APPDATA
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('orca-orchestrator-regression-' + [guid]::NewGuid().ToString('N'))
try {
    $env:APPDATA = $testRoot
    $runId = 'run-stopped-preservation-test'
    $runPath = Get-RunPath $runId
    New-Item -ItemType Directory -Path $runPath -Force | Out-Null
    Write-JsonAtomic (Join-Path $runPath 'state.json') ([ordered]@{
        schemaVersion = 1
        runId = $runId
        status = 'stopped'
        phase = 'stopped'
        stopRequested = $true
        error = $null
        updatedAt = Get-UtcNow
    })
    Update-RunState $runId {
        param($state)
        $state.status = 'failed'
        $state.phase = 'failed'
    } | Out-Null
    $preserved = Read-JsonFile (Join-Path $runPath 'state.json')
    Assert ($preserved.status -eq 'stopped') 'stopped status survives a later failure mutation'
    Assert ($preserved.phase -eq 'stopped') 'stopped phase survives a later failure mutation'
} finally {
    $env:APPDATA = $previousAppData
    $resolvedTempRoot = [IO.Path]::GetFullPath($testRoot)
    $resolvedSystemTemp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolvedTempRoot.StartsWith($resolvedSystemTemp, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolvedTempRoot).StartsWith('orca-orchestrator-regression-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Output 'All orchestrator regression tests passed.'
