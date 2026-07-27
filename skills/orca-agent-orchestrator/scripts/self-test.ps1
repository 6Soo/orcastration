$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$entry = Join-Path $PSScriptRoot 'orchestrate.ps1'
$module = Join-Path $PSScriptRoot 'Orchestrator.Core.psm1'
$skillText = Get-Content -LiteralPath (Join-Path $root 'SKILL.md') -Raw -Encoding UTF8

function Assert($Condition, [string]$Message) {
    if (-not $Condition) { throw "ASSERTION FAILED: $Message" }
}

Import-Module $module -Force
$config = Get-OrchestratorConfig
Assert ($config.roles.'implementation.primary'.model -eq 'gemini-3.6-flash-high') 'AGY primary route'
Assert ($config.roles.'implementation.quotaFallback'.model -eq 'gpt-5.6-terra') 'Terra quota fallback'
Assert ($config.roles.'implementation.quotaFallback'.effort -eq 'low') 'Terra Light effort'
Assert ($config.roles.'arbiter.fallback'.effort -eq 'high') 'Sol High arbiter fallback'
Assert ($config.policy.maxHighRiskDesignPasses -eq 2) 'two high-risk passes'
Assert ($config.concurrency.implementation -eq 3) 'implementation concurrency'
Assert ($config.concurrency.designAndReview -eq 4) 'design/review concurrency'
Assert ($config.policy.simpleMode.singleWorker -eq $true) 'simple single-worker mode'
Assert ($skillText -match '## Activation notice') 'skill activation notice section is declared'
Assert ($skillText -match 'Agent Orchestration') 'skill activation notice names Agent Orchestration'
Assert ($skillText -match 'first user-facing commentary message') 'activation notice precedes skill tool use'

$orchestrateText = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'orchestrate.ps1') -Raw -Encoding UTF8
Assert ($orchestrateText -match 'external-powershell') 'external coordinator mode'
Assert ($orchestrateText -match 'Start-Process') 'external coordinator process'
Assert ($orchestrateText -match 'Ensure-OrcaRuntime') 'Orca runtime preflight'
Assert ($orchestrateText -match "'open', '--json'") 'Orca runtime automatic recovery'
Assert ($orchestrateText -match "'notify-pending'") 'pending terminal notification command'
Assert ($orchestrateText -match "'notify-ack'") 'notification acknowledgement command'
Assert ($skillText -match 'heartbeat automation') 'task heartbeat notification policy'
$coordinatorText = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'coordinator.ps1') -Raw -Encoding UTF8
Assert ($coordinatorText -match "Get-NestedValue") 'nested RPC parser'
Assert ($coordinatorText -match "'result', 'task', 'id'") 'task id comes from nested RPC result'
Assert ($coordinatorText -match "'result', 'dispatch', 'id'") 'dispatch id comes from nested RPC result'
Assert (-not ($coordinatorText -match '\(parallel\|architecture')) 'no source-encoded regex keyword list'

$dry = & $entry dry-run -Prompt 'test prompt' -Repository (Get-Location).Path -Risk high | ConvertFrom-Json
Assert ($dry.dryRun -eq $true) 'dry run marker'
Assert (@($dry.stages).Count -ge 7) 'high-risk DAG stages'
Assert ($dry.routes.'design.rebuttal'.model -eq 'fable') 'Fable design rebuttal'

$schema = Get-Content -LiteralPath (Join-Path $root 'references\report.schema.json') -Raw -Encoding UTF8 | ConvertFrom-Json
Assert ($schema.properties.status.enum -contains 'quota-exhausted') 'quota report status'

& (Join-Path $PSScriptRoot 'regression-test.ps1')
& (Join-Path $PSScriptRoot 'supervisor-regression-test.ps1')
# Static assertions cannot catch defects whose only symptom is runtime behaviour, so the
# behaviour suite executes the code paths instead.
& (Join-Path $PSScriptRoot 'behaviour-test.ps1') -ScriptsPath $PSScriptRoot

Write-Output 'All orchestrator self-tests passed.'
