[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ProjectRoot,

    [Parameter(Mandatory)]
    [ValidatePattern("^[a-z0-9][a-z0-9-]{0,62}$")]
    [string]$TaskSlug,

    [ValidatePattern("^[0-9]{8}T[0-9]{9}Z-[a-f0-9]{8}$")]
    [string]$RunId,

    [string]$PlanPath,

    [ValidateRange(1, 720)]
    [int]$TimeoutMinutes = 60,

    [ValidateRange(1, 300)]
    [int]$HeartbeatSeconds = 20,

    [string]$AntigravityCli = "agy",

    [ValidatePattern("^[A-Za-z0-9_-]{8,128}$")]
    [string]$AntigravityProjectId,

    [string]$FakeAgyPath,

    [double]$TestTimeoutSeconds = 0,

    [switch]$AllowWindowsHostCommands,

    [string]$TestPermissionSettingsPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$resolvedRoot = [System.IO.Path]::GetFullPath($ProjectRoot)
if (-not (Test-Path -LiteralPath $resolvedRoot -PathType Container)) {
    throw "Project root does not exist: $resolvedRoot"
}

if (-not $PlanPath) {
    $canonicalPlanPath = Join-Path $resolvedRoot ".codex/orchestration/$TaskSlug/PLAN.json"
    $legacyPlanPath = Join-Path $resolvedRoot "specs/$TaskSlug/PLAN.json"
    $PlanPath = if (Test-Path -LiteralPath $canonicalPlanPath -PathType Leaf) { $canonicalPlanPath } else { $legacyPlanPath }
} elseif (-not [System.IO.Path]::IsPathRooted($PlanPath)) {
    $PlanPath = Join-Path $resolvedRoot $PlanPath
}

$resolvedPlanPath = [System.IO.Path]::GetFullPath($PlanPath)

# 1. Validate Plan
$validatorScript = Join-Path $PSScriptRoot "validate_multi_plan.ps1"
$plan = & $validatorScript -ProjectRoot $resolvedRoot -PlanPath $resolvedPlanPath -TaskSlug $TaskSlug
$singleWorkerRunner = Join-Path $PSScriptRoot "run_one_antigravity_worker.ps1"
if (-not (Test-Path -LiteralPath $singleWorkerRunner -PathType Leaf)) {
    throw "Single-worker runner is missing."
}

# 2. Resolve CLI Path
$agyPath = if ($FakeAgyPath) { $FakeAgyPath } else { $AntigravityCli }
if (-not [System.IO.Path]::IsPathRooted($agyPath)) {
    $cmd = Get-Command $agyPath -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) {
        $agyPath = $cmd.Source
    }
}

if (-not (Test-Path -LiteralPath $agyPath -PathType Leaf)) {
    throw "Antigravity CLI executable does not exist: $agyPath"
}

# Windows host execution is an explicit, fail-closed fallback for a proven
# AppContainer/escalate_admin incompatibility. It never edits CLI settings.
$isWindowsHost = $env:OS -eq "Windows_NT"
if ($AllowWindowsHostCommands -and -not $isWindowsHost) {
    throw "AllowWindowsHostCommands is supported only on Windows."
}
if ($TestPermissionSettingsPath -and -not $FakeAgyPath) {
    throw "TestPermissionSettingsPath requires FakeAgyPath."
}

$terminalExecutionMode = if ($AllowWindowsHostCommands) { "windows-host-explicit" } else { "sandbox" }
if ($AllowWindowsHostCommands) {
    $permissionSettingsPath = if ($TestPermissionSettingsPath) {
        [System.IO.Path]::GetFullPath($TestPermissionSettingsPath)
    } else {
        Join-Path $env:USERPROFILE ".gemini/antigravity-cli/settings.json"
    }
    if (-not (Test-Path -LiteralPath $permissionSettingsPath -PathType Leaf)) {
        throw "Windows Host mode requires an existing Antigravity CLI settings file."
    }
    try {
        $permissionSettings = [System.IO.File]::ReadAllText($permissionSettingsPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
        throw "Windows Host mode could not parse the Antigravity CLI settings file."
    }
    $settingsKeys = @(Get-Member -InputObject $permissionSettings -MemberType NoteProperty | Select-Object -ExpandProperty Name)
    $toolPermission = if ($settingsKeys -contains "toolPermission") { [string]$permissionSettings.toolPermission } else { "" }
    $allowRules = @()
    if ($settingsKeys -contains "permissions") {
        $permissionKeys = @(Get-Member -InputObject $permissionSettings.permissions -MemberType NoteProperty | Select-Object -ExpandProperty Name)
        if ($permissionKeys -contains "allow") {
            $allowRules = @($permissionSettings.permissions.allow | ForEach-Object { [string]$_ })
        }
    }
    $dangerousRules = @($allowRules | Where-Object {
        $_ -in @("command(*)", "command(.*)") -or $_ -match "(?i)^unsandboxed\(" -or $_ -match "(?i)^escalate_admin\("
    })
    $exactCommandRules = @($allowRules | Where-Object { $_ -match "(?i)^command\(" -and $_ -notin @("command(*)", "command(.*)") })
    if ($toolPermission -eq "always-proceed" -or $dangerousRules.Count -gt 0 -or $exactCommandRules.Count -lt 1) {
        throw "Windows Host mode requires narrow command allow rules and rejects wildcard, unsandboxed, admin-escalation, or always-proceed permissions."
    }
    $missingCommandGrants = @()
    foreach ($worker in @($plan.workers)) {
        foreach ($command in @($worker.resolved_verification_commands)) {
            $requiredRule = "command($command)"
            if ($allowRules -cnotcontains $requiredRule) { $missingCommandGrants += "worker=$($worker.id) missing=$requiredRule" }
        }
    }
    if ($missingCommandGrants.Count -gt 0) {
        throw "contract-command-permission-missing: $($missingCommandGrants -join '; ')"
    }
}

# 3. Create Isolated Run Directories
$taskOrchestrationRel = ".codex/orchestration/$TaskSlug"
$taskOrchestrationDir = Join-Path $resolvedRoot $taskOrchestrationRel
$runId = if ([string]::IsNullOrWhiteSpace($RunId)) {
    (Get-Date).ToUniversalTime().ToString("yyyyMMddTHHmmssfffZ") + "-" + [Guid]::NewGuid().ToString("N").Substring(0, 8)
} else {
    $RunId
}
$runRelDir = "$taskOrchestrationRel/runs/$runId"
$runDir = Join-Path $resolvedRoot $runRelDir
$workersBaseDir = Join-Path $runDir "workers"
$preflightLogPath = Join-Path $runDir "antigravity-preflight.log"
$multiSignalPath = Join-Path $runDir "multi-signal.json"
$latestSignalPath = Join-Path $taskOrchestrationDir "latest-signal.json"
$heartbeatPath = Join-Path $runDir "supervisor-heartbeat.json"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

if (Test-Path -LiteralPath $runDir) {
    throw "Run directory already exists; refusing stale handoff reuse: $runDir"
}
New-Item -ItemType Directory -Path $workersBaseDir -Force | Out-Null

# 4. Preflight Models Check
$preflightOutput = @(& $agyPath models 2>&1 | ForEach-Object { $_.ToString().Trim() } | Where-Object { $_ })
$preflightExitCode = $LASTEXITCODE
[System.IO.File]::WriteAllLines($preflightLogPath, $preflightOutput, $utf8NoBom)

if ($preflightExitCode -ne 0) {
    throw "Antigravity CLI preflight failed with exit code $preflightExitCode. See $preflightLogPath"
}

$requestedModels = $plan.workers | Select-Object -ExpandProperty model -Unique
foreach ($m in $requestedModels) {
    if ($preflightOutput -notcontains $m) {
        throw "Requested model '$m' is unavailable in Antigravity CLI models list."
    }
}

# 5. Compute Initial File Hashes
function Get-FileSha256 {
    param([string]$filePath)
    if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) { return $null }
    $bytes = [System.IO.File]::ReadAllBytes($filePath)
    $hasher = [System.Security.Cryptography.SHA256]::Create()
    $hashBytes = $hasher.ComputeHash($bytes)
    return [System.BitConverter]::ToString($hashBytes).Replace("-", "").ToLowerInvariant()
}

function Get-ProductSnapshot {
    $snapshot = @{}
    foreach ($auditRoot in @($plan.resolved_allowed_roots)) {
        $absoluteRoot = Join-Path $resolvedRoot ([string]$auditRoot)
        if (-not (Test-Path -LiteralPath $absoluteRoot -PathType Container)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $absoluteRoot -Recurse -Force -File -ErrorAction SilentlyContinue)) {
            $relative = $file.FullName.Substring($resolvedRoot.Length).TrimStart('\').Replace('\', '/')
            $snapshot[$relative] = Get-FileSha256 -filePath $file.FullName
        }
    }
    return $snapshot
}

function Get-SnapshotChanges {
    param([Parameter(Mandatory)] [hashtable]$Before, [Parameter(Mandatory)] [hashtable]$After)
    $changes = @()
    $paths = @($Before.Keys) + @($After.Keys) | Sort-Object -Unique
    foreach ($path in $paths) {
        if (-not $Before.ContainsKey($path) -or -not $After.ContainsKey($path) -or $Before[$path] -ne $After[$path]) {
            $status = if (-not $Before.ContainsKey($path)) { "added" } elseif (-not $After.ContainsKey($path)) { "deleted" } else { "modified" }
            $changes += [ordered]@{
                path = [string]$path
                status = $status
                before_sha256 = if ($Before.ContainsKey($path)) { $Before[$path] } else { $null }
                after_sha256 = if ($After.ContainsKey($path)) { $After[$path] } else { $null }
            }
        }
    }
    return @($changes | Sort-Object path)
}

$initialHashes = @{}
$initialHashes[$resolvedPlanPath] = Get-FileSha256 -filePath $resolvedPlanPath

$resolvedManifestPath = Join-Path $resolvedRoot ([string]$plan.resolved_project_manifest_path)
$initialHashes[$resolvedManifestPath] = Get-FileSha256 -filePath $resolvedManifestPath

foreach ($w in $plan.workers) {
    $absTaskPath = Join-Path $resolvedRoot $w.task_path
    $initialHashes[$absTaskPath] = Get-FileSha256 -filePath $absTaskPath
}

# Helper to verify immutability
function Test-ContractsUnchanged {
    foreach ($path in $initialHashes.Keys) {
        $currentHash = Get-FileSha256 -filePath $path
        if ($currentHash -ne $initialHashes[$path]) {
            return $false
        }
    }
    return $true
}

# Helper for path containment check
function Test-PathIsInsideScope {
    param([string]$filePath, [string[]]$declaredScope)

    if ($declaredScope.Count -eq 0) {
        return $false
    }
    $normFile = $filePath.Replace("\", "/").Trim('/')
    foreach ($scope in $declaredScope) {
        $normScope = ([string]$scope).Replace("\", "/").Trim('/')
        if ($normFile -eq $normScope) {
            return $true
        }
        $scopePrefix = $normScope + "/"
        if ($normFile.StartsWith($scopePrefix)) {
            return $true
        }
    }
    return $false
}

function Stop-ProcessTree {
    param([Parameter(Mandatory)] [int]$ProcessId)

    $taskKill = Get-Command "taskkill.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $taskKill) {
        & $taskKill.Source /PID $ProcessId /T /F 2>$null | Out-Null
    } else {
        Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    }
}

function Get-SafeWorkerDiagnostics {
    param([Parameter(Mandatory)] [object]$WorkerState)

    $codes = @()
    if ([string]$WorkerState.status -eq "timed-out") { return @("worker-timeout") }
    if ([string]$WorkerState.status -eq "skipped-dependency") { return @("dependency-not-successful") }
    if ([string]$WorkerState.status -ne "failed") { return @() }

    $workerDir = Join-Path $workersBaseDir ([string]$WorkerState.id)
    if ($null -ne $WorkerState.exitCode -and [int]$WorkerState.exitCode -ne 0) { $codes += "worker-exit-nonzero" }
    if (-not (Test-Path -LiteralPath (Join-Path $workerDir "result.json") -PathType Leaf)) { $codes += "result-json-missing" }
    if (-not (Test-Path -LiteralPath (Join-Path $workerDir "report.md") -PathType Leaf)) { $codes += "report-md-missing" }
    $stderrPath = Join-Path $workerDir "worker-stderr.log"
    if (Test-Path -LiteralPath $stderrPath -PathType Leaf) {
        $safeTail = @(Get-Content -LiteralPath $stderrPath -Tail 80 -ErrorAction SilentlyContinue) -join "`n"
        if ($safeTail -match '(?i)headless mode cannot prompt|required the ["''](?:write_file|command)["''] permission|permission.*auto-denied') {
            $codes += "external-permission-blocked"
        }
        if ($safeTail -match '(?i)not logged in|authentication.*failed|silent auth.*failed') {
            $codes += "external-auth-blocked"
        }
    }
    if ($codes.Count -eq 0) { $codes += "handoff-invalid" }
    return @($codes | Sort-Object -Unique)
}

# 6. Setup Worker Execution Tracking
$maxConcurrency = [int]$plan.max_concurrency
$workerStateMap = [ordered]@{}

foreach ($w in $plan.workers) {
    $wId = [string]$w.id
    $workerStateMap[$wId] = [ordered]@{
        id = $wId
        config = $w
        status = "pending" # pending, running, success, partial, blocked, skipped-dependency, timed-out, failed
        process = $null
        startTime = $null
        endTime = $null
        durationSeconds = 0
        exitCode = $null
        result = $null
        report = ""
        changedFiles = @()
        checks = @()
        constraintUpdates = @()
        constraintHashesAtStart = @{}
        tokenUsage = [ordered]@{
            input_tokens = $null
            cached_input_tokens = $null
            output_tokens = $null
            reasoning_output_tokens = $null
            total_tokens = $null
            source = "unavailable"
        }
        reportBytes = 0
    }
}

$startTimeOverall = Get-Date
$lastHeartbeat = Get-Date
$actualMaxConcurrency = 0

# Function to write supervisor heartbeat
function Write-SupervisorHeartbeat {
    $hb = [ordered]@{
        timestamp_utc = (Get-Date).ToUniversalTime().ToString("o")
        elapsed_seconds = [int]((Get-Date) - $startTimeOverall).TotalSeconds
        active_workers = @($workerStateMap.Values | Where-Object { $_.status -eq "running" } | ForEach-Object { $_.id })
    }
    [System.IO.File]::WriteAllText($heartbeatPath, ($hb | ConvertTo-Json -Compress), $utf8NoBom)
}

Write-SupervisorHeartbeat
$runProductSnapshotBefore = Get-ProductSnapshot

# 7. Main Supervision Loop
try {
while ($true) {
    $pendingOrRunning = @($workerStateMap.Values | Where-Object { $_.status -in @("pending", "running") })
    if ($pendingOrRunning.Count -eq 0) {
        break
    }

    # Write Heartbeat
    if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge $HeartbeatSeconds) {
        Write-SupervisorHeartbeat
        $lastHeartbeat = Get-Date
    }

    # Check running processes
    $runningWorkers = @($workerStateMap.Values | Where-Object { $_.status -eq "running" })
    $actualMaxConcurrency = [Math]::Max($actualMaxConcurrency, $runningWorkers.Count)

    foreach ($wState in $runningWorkers) {
        $proc = $wState.process
        $wId = $wState.id
        $wConfig = $wState.config

        $elapsedSec = ((Get-Date) - $wState.startTime).TotalSeconds
        $effectiveTimeoutSec = if ($TestTimeoutSeconds -gt 0) { $TestTimeoutSeconds } else { [double]($wConfig.timeout_minutes * 60) }
        $supervisorGraceSeconds = [Math]::Max(30, $HeartbeatSeconds * 2)
        if ($elapsedSec -gt ($effectiveTimeoutSec + $supervisorGraceSeconds)) {
            try { if (-not $proc.HasExited) { Stop-ProcessTree -ProcessId $proc.Id } } catch {}
            $wState.endTime = Get-Date
            $wState.durationSeconds = [int]($wState.endTime - $wState.startTime).TotalSeconds
            $wState.status = "timed-out"
            $wState.exitCode = 124
            continue
        }

        if ($proc.HasExited) {
            $wState.endTime = Get-Date
            $wState.durationSeconds = [int]($wState.endTime - $wState.startTime).TotalSeconds
            $wState.exitCode = $proc.ExitCode

            # Validate Handoff & Immutability
            $contractOk = Test-ContractsUnchanged
            if (-not $contractOk) {
                $wState.status = "failed"
                continue
            }

            if ($wState.exitCode -ne 0) {
                $wState.status = "failed"
                continue
            }

            # Check result.json and report.md
            $wDir = Join-Path $workersBaseDir $wId
            $resPath = Join-Path $wDir "result.json"
            $repPath = Join-Path $wDir "report.md"

            if (-not (Test-Path -LiteralPath $resPath -PathType Leaf)) {
                $wState.status = "failed"
                continue
            }
            $resItem = Get-Item -LiteralPath $resPath
            if ($resItem.Length -gt 12288) {
                $wState.status = "failed"
                continue
            }

            try {
                $resJsonText = [System.IO.File]::ReadAllText($resPath, [System.Text.Encoding]::UTF8)
                $resObj = $resJsonText | ConvertFrom-Json
            } catch {
                $wState.status = "failed"
                continue
            }

            # Verify result.json keys
            $resKeys = Get-Member -InputObject $resObj -MemberType NoteProperty | Select-Object -ExpandProperty Name
            $requiredResKeys = @("status", "changed_files", "checks", "risks", "constraint_candidates", "constraint_updates", "token_usage")
            $resKeysValid = $true
            if ($resKeys.Count -ne $requiredResKeys.Count) { $resKeysValid = $false }
            foreach ($rk in $requiredResKeys) {
                if ($resKeys -notcontains $rk) { $resKeysValid = $false; break }
            }
            if (-not $resKeysValid) {
                $wState.status = "failed"
                continue
            }

            # Normalize status
            $rawStatus = [string]$resObj.status
            $normStatus = switch -Regex ($rawStatus) {
                "^(?i)(success|pass|completed)$" { "success" }
                "^(?i)(partial)$"                 { "partial" }
                "^(?i)(blocked|fail|failed)$"    { "blocked" }
                default                           { $null }
            }
            if (-not $normStatus) {
                $wState.status = "failed"
                continue
            }

            # Validate structured checks against the immutable task contract.
            $checksOk = $resObj.checks -is [Array]
            $validatedChecks = @()
            $seenCheckCommands = @()
            $declaredCommands = @($wConfig.resolved_verification_commands | ForEach-Object { [string]$_ })
            if ($checksOk) {
                foreach ($check in @($resObj.checks)) {
                    $checkKeys = @(Get-Member -InputObject $check -MemberType NoteProperty | Select-Object -ExpandProperty Name)
                    if ($checkKeys.Count -ne 4 -or $checkKeys -notcontains "command" -or $checkKeys -notcontains "exit_code" -or $checkKeys -notcontains "result" -or $checkKeys -notcontains "declared") { $checksOk = $false; break }
                    $checkCommand = [string]$check.command
                    $checkResult = [string]$check.result
                    $checkExitCode = $check.exit_code
                    if ($declaredCommands -cnotcontains $checkCommand -or $seenCheckCommands -ccontains $checkCommand -or $check.declared -isnot [bool] -or -not [bool]$check.declared -or ($checkExitCode -isnot [int] -and $checkExitCode -isnot [long]) -or $checkResult -notin @("passed", "failed", "blocked")) { $checksOk = $false; break }
                    if ($normStatus -eq "success" -and ([long]$checkExitCode -ne 0 -or $checkResult -ne "passed")) { $checksOk = $false; break }
                    $seenCheckCommands += $checkCommand
                    $validatedChecks += [ordered]@{ command = $checkCommand; exit_code = [long]$checkExitCode; result = $checkResult; declared = $true }
                }
            }
            if ($normStatus -eq "success" -and ((@($seenCheckCommands | Sort-Object) -join "`n") -cne (@($declaredCommands | Sort-Object) -join "`n"))) { $checksOk = $false }
            if (-not $checksOk) { $wState.status = "failed"; continue }

            # Validate changed_files inside declared write_scope
            $changedOk = $true
            $reportedChangedFiles = @()
            if (-not ($resObj.changed_files -is [Array])) {
                $changedOk = $false
            } else {
                foreach ($cf in $resObj.changed_files) {
                    $cfStr = [string]$cf
                    if ([System.IO.Path]::IsPathRooted($cfStr) -or $cfStr -like "*..*" -or [string]::IsNullOrWhiteSpace($cfStr)) {
                        $changedOk = $false
                        break
                    }
                    if (-not (Test-PathIsInsideScope -filePath $cfStr -declaredScope $wConfig.write_scope)) {
                        $changedOk = $false
                        break
                    }
                    $reportedChangedFiles += $cfStr
                }
            }

            if ($wConfig.write_scope.Count -eq 0 -and $reportedChangedFiles.Count -gt 0) {
                $changedOk = $false
            }

            if (-not $changedOk) {
                $wState.status = "failed"
                continue
            }

            # Validate declared and actual constraint updates.
            $reportedConstraintUpdates = @()
            $workerConstraintPaths = @($wConfig.resolved_constraint_paths)
                $constraintUpdatesOk = $resObj.constraint_updates -is [Array]
                $reportedConstraintPaths = @()
                if ($constraintUpdatesOk) {
                    foreach ($constraintUpdate in $resObj.constraint_updates) {
                        $updateKeys = @(Get-Member -InputObject $constraintUpdate -MemberType NoteProperty | Select-Object -ExpandProperty Name)
                        if ($updateKeys.Count -ne 3 -or $updateKeys -notcontains "path" -or $updateKeys -notcontains "summary" -or $updateKeys -notcontains "reason") {
                            $constraintUpdatesOk = $false
                            break
                        }
                        $updatePath = ([string]$constraintUpdate.path).Replace("\", "/").Trim('/')
                        $declaredConstraintPaths = @($workerConstraintPaths | ForEach-Object { ([string]$_).Replace("\", "/").Trim('/') })
                        $normalizedChangedFiles = @($reportedChangedFiles | ForEach-Object { ([string]$_).Replace("\", "/").Trim('/') })
                        if (
                            [string]::IsNullOrWhiteSpace($updatePath) -or
                            $declaredConstraintPaths -notcontains $updatePath -or
                            $normalizedChangedFiles -notcontains $updatePath -or
                            -not (Test-PathIsInsideScope -filePath $updatePath -declaredScope $wConfig.write_scope) -or
                            [string]::IsNullOrWhiteSpace([string]$constraintUpdate.summary) -or
                            [string]::IsNullOrWhiteSpace([string]$constraintUpdate.reason)
                        ) {
                            $constraintUpdatesOk = $false
                            break
                        }
                        $reportedConstraintPaths += $updatePath
                        $reportedConstraintUpdates += [ordered]@{
                            path = $updatePath
                            summary = [string]$constraintUpdate.summary
                            reason = [string]$constraintUpdate.reason
                        }
                    }
                }

                $actualConstraintChanges = @()
                foreach ($constraintPath in $workerConstraintPaths) {
                    $normalizedConstraintPath = ([string]$constraintPath).Replace("\", "/").Trim('/')
                    $absoluteConstraintPath = Join-Path $resolvedRoot $normalizedConstraintPath
                    $beforeHash = $wState.constraintHashesAtStart[$normalizedConstraintPath]
                    $afterHash = Get-FileSha256 -filePath $absoluteConstraintPath
                    if ($beforeHash -ne $afterHash) {
                        $actualConstraintChanges += $normalizedConstraintPath
                    }
                }
                $actualConstraintKey = (@($actualConstraintChanges | Sort-Object -Unique) -join "|")
                $reportedConstraintKey = (@($reportedConstraintPaths | Sort-Object -Unique) -join "|")
                if ($actualConstraintKey -ne $reportedConstraintKey) {
                    $constraintUpdatesOk = $false
                }
                if (-not $constraintUpdatesOk) {
                    $wState.status = "failed"
                    continue
                }

            # Validate authoritative or explicitly unavailable token usage.
            $validatedTokenUsage = $wState.tokenUsage
                $tokenUsageOk = $true
                $tokenUsageKeys = @(Get-Member -InputObject $resObj.token_usage -MemberType NoteProperty | Select-Object -ExpandProperty Name)
                $requiredTokenUsageKeys = @("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens", "source")
                if ($tokenUsageKeys.Count -ne $requiredTokenUsageKeys.Count) { $tokenUsageOk = $false }
                foreach ($tokenUsageKey in $requiredTokenUsageKeys) {
                    if ($tokenUsageKeys -notcontains $tokenUsageKey) { $tokenUsageOk = $false }
                }
                $usageSource = [string]$resObj.token_usage.source
                $numericUsageFields = @("input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens")
                if ($usageSource -eq "unavailable") {
                    foreach ($usageField in $numericUsageFields) {
                        if ($null -ne $resObj.token_usage.$usageField) { $tokenUsageOk = $false }
                    }
                } elseif ($usageSource -eq "client") {
                    foreach ($usageField in $numericUsageFields) {
                        $usageValue = $resObj.token_usage.$usageField
                        if ($null -eq $usageValue -or ($usageValue -isnot [int] -and $usageValue -isnot [long]) -or [long]$usageValue -lt 0) {
                            $tokenUsageOk = $false
                        }
                    }
                    if ($tokenUsageOk) {
                        if ([long]$resObj.token_usage.cached_input_tokens -gt [long]$resObj.token_usage.input_tokens) { $tokenUsageOk = $false }
                        if ([long]$resObj.token_usage.reasoning_output_tokens -gt [long]$resObj.token_usage.output_tokens) { $tokenUsageOk = $false }
                        if ([long]$resObj.token_usage.total_tokens -ne ([long]$resObj.token_usage.input_tokens + [long]$resObj.token_usage.output_tokens)) { $tokenUsageOk = $false }
                    }
                } else {
                    $tokenUsageOk = $false
                }
                if (-not $tokenUsageOk) {
                    $wState.status = "failed"
                    continue
                }
                $validatedTokenUsage = [ordered]@{
                    input_tokens = $resObj.token_usage.input_tokens
                    cached_input_tokens = $resObj.token_usage.cached_input_tokens
                    output_tokens = $resObj.token_usage.output_tokens
                    reasoning_output_tokens = $resObj.token_usage.reasoning_output_tokens
                    total_tokens = $resObj.token_usage.total_tokens
                    source = $usageSource
                }

            # Validate report.md
            if (-not (Test-Path -LiteralPath $repPath -PathType Leaf)) {
                $wState.status = "failed"
                continue
            }
            $repItem = Get-Item -LiteralPath $repPath
            if ($repItem.Length -lt 1 -or $repItem.Length -gt 4096) {
                $wState.status = "failed"
                continue
            }

            $repContent = [System.IO.File]::ReadAllText($repPath, [System.Text.Encoding]::UTF8)
            if ([string]::IsNullOrWhiteSpace($repContent)) {
                $wState.status = "failed"
                continue
            }

            $headingsOk = $true
            $requiredHeadings = @("Outcome", "Deliverables", "Checks", "Risks", "Constraint Candidates", "Constraint Updates", "Token Usage")
            foreach ($h in $requiredHeadings) {
                $pattern = "(?im)^#{1,6}\s*" + [System.Text.RegularExpressions.Regex]::Escape($h) + "\s*$"
                if ($repContent -notmatch $pattern) {
                    $headingsOk = $false
                    break
                }
            }

            if (-not $headingsOk) {
                $wState.status = "failed"
                continue
            }

            # All checks passed for this worker
            $wState.status = $normStatus
            $wState.result = $resObj
            $wState.report = $repContent
            $wState.reportBytes = [int64]$repItem.Length
            $wState.changedFiles = $reportedChangedFiles
            $wState.checks = $validatedChecks
            $wState.constraintUpdates = $reportedConstraintUpdates
            $wState.tokenUsage = $validatedTokenUsage
        }
    }

    # Propagate skipped status for dependent workers whose dependencies failed/blocked/skipped
    foreach ($wState in @($workerStateMap.Values | Where-Object { $_.status -eq "pending" })) {
        $wId = $wState.id
        $wConfig = $wState.config

        $depsFailed = $false
        foreach ($dep in $wConfig.depends_on) {
            $depState = $workerStateMap[[string]$dep]
            if ($depState.status -in @("partial", "blocked", "skipped-dependency", "timed-out", "failed")) {
                $depsFailed = $true
                break
            }
        }
        if ($depsFailed) {
            $wState.status = "skipped-dependency"
        }
    }

    # Schedule ready pending workers
    $runningWorkers = @($workerStateMap.Values | Where-Object { $_.status -eq "running" })
    $pendingWorkers = @($workerStateMap.Values | Where-Object { $_.status -eq "pending" })

    foreach ($wState in $pendingWorkers) {
        if ($runningWorkers.Count -ge $maxConcurrency) {
            break
        }

        $wId = $wState.id
        $wConfig = $wState.config

        # Check if all dependencies succeeded
        $allDepsSuccess = $true
        foreach ($dep in $wConfig.depends_on) {
            $depState = $workerStateMap[[string]$dep]
            if ($depState.status -ne "success") {
                $allDepsSuccess = $false
                break
            }
        }

        if ($allDepsSuccess) {
            # Start worker process
            $wDir = Join-Path $workersBaseDir $wId
            New-Item -ItemType Directory -Path $wDir -Force | Out-Null
            $cliLogPath = Join-Path $wDir "antigravity-cli.log"
            $relTaskPath = $wConfig.task_path
            $workerRunRelDir = "$runRelDir/workers/$wId"
            $constraintList = @($wConfig.resolved_constraint_paths | ForEach-Object { [string]$_ }) -join ", "
            $constraintInstruction = "Before editing, read the ordered constraint chain: $constraintList. Later constraints may refine but never weaken earlier constraints. Update a module constraint before or with governed code and report the change."
            $resultFields = "status, changed_files, checks, risks, constraint_candidates, constraint_updates, token_usage"
            $constraintReportInstruction = ", Constraint Updates"
            $tokenUsageInstruction = 'In result.json, token_usage must contain input_tokens, cached_input_tokens, output_tokens, reasoning_output_tokens, total_tokens, and source. Use source "client" only for authoritative client counts; otherwise use null counts and source "unavailable". Never infer counts from logs or file sizes.'
            $changeReportInstruction = 'In result.json, changed_files lists only project-relative files created, modified, or deleted during this run; do not repeat files that already existed unchanged from an earlier run. constraint_updates must be an array whose items have exactly path, summary, and reason. Every constraint update path must also appear in changed_files. Use an empty array when no constraint changed during this run.'
            $checkReportInstruction = 'In result.json, checks must be an array. Each item must have exactly command, exit_code, result, and declared. Copy command exactly from the task contract Verification block, use an integer exit_code, use result passed, failed, or blocked, and set declared to true. Do not report undeclared or duplicate commands. A success result must report every contract verification command with exit_code 0 and result passed.'

            $hostCommandInstruction = if ($AllowWindowsHostCommands) {
                "Windows Host mode is active by explicit user authorization. Do not use terminal commands except the exact verification commands written in the task contract. Preserve every command token and path separator exactly as written because command permissions are exact. Use file tools for inspection and editing. If another command is required, stop and report blocked instead of requesting broader permission."
            } else { "" }

            $prompt = @"
Act as the sole implementation worker for this project.
Read and obey $relTaskPath as the complete task contract.
$constraintInstruction
$hostCommandInstruction
Do not modify the task contract.
Work directly in the current project root. Do not ask Codex for intermediate decisions and do not wait for Codex polling.
Before exiting, write $workerRunRelDir/result.json with exactly these top-level fields: $resultFields. The status value must be exactly one of: success, partial, blocked.
Keep result.json concise and under 12 KiB. Complete the implementation and verification before returning.
$tokenUsageInstruction
$changeReportInstruction
$checkReportInstruction
Unless the task says Codex must inspect the output, perform the applicable visual review yourself. For PDFs, documents, images, slides, and web UI, render or open the output and inspect its appearance; record what you inspected.
Also write $workerRunRelDir/report.md as a concise plain-text handoff under 4 KiB with Markdown headings: Outcome, Deliverables, Checks, Risks, Constraint Candidates$constraintReportInstruction, Token Usage. State "not applicable" where needed and "unavailable" if token usage is not exposed. Do not include credentials, account identifiers, raw authentication logs, or ask Codex to read artifacts when the report can summarize them.
After both handoff files are fully written, exit the CLI process immediately.
"@

            $workerArgs = @(
                "--model", [string]$wConfig.model,
                "--mode", "accept-edits",
                "--print-timeout", "$($wConfig.timeout_minutes)m",
                "--log-file", $cliLogPath,
                "--add-dir", $resolvedRoot,
                "--print", $prompt
            )
            if (-not $AllowWindowsHostCommands) {
                $workerArgs = @("--sandbox") + $workerArgs
            }
            if (-not [string]::IsNullOrWhiteSpace($AntigravityProjectId)) {
                $workerArgs = @("--project", $AntigravityProjectId) + $workerArgs
            }
            $wState.constraintHashesAtStart = @{}
            foreach ($constraintPath in @($wConfig.resolved_constraint_paths)) {
                $normalizedConstraintPath = ([string]$constraintPath).Replace("\", "/").Trim('/')
                $wState.constraintHashesAtStart[$normalizedConstraintPath] = Get-FileSha256 -filePath (Join-Path $resolvedRoot $normalizedConstraintPath)
            }

            $launchSpecPath = Join-Path $wDir "launch-spec.json"
            $launchSpec = [ordered]@{
                schema_version = 1
                project_root = $resolvedRoot
                worker_dir = $wDir
                executable = $agyPath
                arguments = $workerArgs
                timeout_seconds = if ($TestTimeoutSeconds -gt 0) { $TestTimeoutSeconds } else { [double]($wConfig.timeout_minutes * 60) }
                heartbeat_seconds = $HeartbeatSeconds
            }
            [System.IO.File]::WriteAllText($launchSpecPath, ($launchSpec | ConvertTo-Json -Depth 6 -Compress), $utf8NoBom)

            $psExe = (Get-Command powershell.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $psExe
            $psi.WorkingDirectory = $resolvedRoot
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $singleWorkerRunner + '" -LaunchSpecPath "' + $launchSpecPath + '"'
            $proc = [System.Diagnostics.Process]::Start($psi)
            $wState.process = $proc
            $wState.startTime = Get-Date
            $wState.status = "running"
            $runningWorkers += $wState
            $actualMaxConcurrency = [Math]::Max($actualMaxConcurrency, $runningWorkers.Count)
        }
    }

    Start-Sleep -Milliseconds 500
}
} finally {
    foreach ($activeState in @($workerStateMap.Values | Where-Object { $_.status -eq "running" })) {
        try {
            if ($null -ne $activeState.process -and -not $activeState.process.HasExited) {
                Stop-ProcessTree -ProcessId $activeState.process.Id
            }
        } catch {}
    }
}

# 8. Audit product changes and compute terminal summary
$runProductSnapshotAfter = Get-ProductSnapshot
$runProductChanges = @(Get-SnapshotChanges -Before $runProductSnapshotBefore -After $runProductSnapshotAfter)
$reportedProductChanges = @($workerStateMap.Values | ForEach-Object { @($_.changedFiles) } | ForEach-Object { ([string]$_).Replace('\', '/').Trim('/') } | Sort-Object -Unique)
$changeManifestEntries = @()
foreach ($change in $runProductChanges) {
    $changePath = [string]$change.path
    $reporter = @($workerStateMap.Values | Where-Object { @($_.changedFiles | ForEach-Object { ([string]$_).Replace('\', '/').Trim('/') }) -ccontains $changePath } | Select-Object -First 1)
    $isReported = $reportedProductChanges -ccontains $changePath
    $changeManifestEntries += [ordered]@{
        path = $changePath
        status = [string]$change.status
        before_sha256 = $change.before_sha256
        after_sha256 = $change.after_sha256
        worker_id = if ($reporter.Count -gt 0) { [string]$reporter[0].id } else { $null }
        reported = $isReported
        violation = if ($isReported) { $null } else { "unreported-product-change" }
    }
}
$productAuditViolations = @($changeManifestEntries | Where-Object { $null -ne $_.violation } | ForEach-Object { $_.path })
$changeManifestRelPath = "$runRelDir/change-manifest.json"
$changeManifestPath = Join-Path $runDir "change-manifest.json"
$changeManifest = [ordered]@{ schema_version = 1; roots = @($plan.resolved_allowed_roots); changes = $changeManifestEntries }
[System.IO.File]::WriteAllText($changeManifestPath, ($changeManifest | ConvertTo-Json -Depth 8), $utf8NoBom)
$productAudit = [ordered]@{
    roots = @($plan.resolved_allowed_roots)
    changed_file_count = $runProductChanges.Count
    violation_count = $productAuditViolations.Count
    violations = $productAuditViolations
    change_manifest = $changeManifestRelPath
}

$totalElapsedSeconds = [int]((Get-Date) - $startTimeOverall).TotalSeconds

$counts = [ordered]@{
    success = 0
    partial = 0
    blocked = 0
    skipped = 0
    failed = 0
    timed_out = 0
}

$workerSummaries = @()

foreach ($wState in $workerStateMap.Values) {
    $st = $wState.status
    if ($st -eq "skipped-dependency") { $counts.skipped++ }
    elseif ($st -eq "timed-out") { $counts.timed_out++ }
    elseif ($counts.Contains($st)) { $counts[$st]++ }
    else { $counts.failed++ }

    $wSum = [ordered]@{
        id = $wState.id
        role = [string]$wState.config.role
        model = [string]$wState.config.model
        duration_seconds = $wState.durationSeconds
        status = $wState.status
        exit_code = $wState.exitCode
        diagnostics = @(Get-SafeWorkerDiagnostics -WorkerState $wState)
        changed_files = $wState.changedFiles
        checks = $wState.checks
        constraint_updates = $wState.constraintUpdates
        token_usage = $wState.tokenUsage
        report_bytes = $wState.reportBytes
        report = $wState.report
    }
    $workerSummaries += $wSum
}

$aggregateResultStatus = "success"
if ($counts.failed -gt 0 -or $counts.timed_out -gt 0 -or $counts.blocked -gt 0 -or $counts.skipped -gt 0 -or $productAudit.violation_count -gt 0) {
    $aggregateResultStatus = "blocked"
} elseif ($counts.partial -gt 0) {
    $aggregateResultStatus = "partial"
}

$planSha = Get-FileSha256 -filePath $resolvedPlanPath
$projectManifestSha = Get-FileSha256 -filePath (Join-Path $resolvedRoot ([string]$plan.resolved_project_manifest_path))

$aggregateTokenUsage = [ordered]@{
    known_workers = 0
    unknown_workers = 0
    input_tokens = 0
    cached_input_tokens = 0
    output_tokens = 0
    reasoning_output_tokens = 0
    total_tokens = 0
}
foreach ($workerSummary in $workerSummaries) {
    if ([string]$workerSummary.token_usage.source -eq "client") {
        $aggregateTokenUsage.known_workers++
        $aggregateTokenUsage.input_tokens += [long]$workerSummary.token_usage.input_tokens
        $aggregateTokenUsage.cached_input_tokens += [long]$workerSummary.token_usage.cached_input_tokens
        $aggregateTokenUsage.output_tokens += [long]$workerSummary.token_usage.output_tokens
        $aggregateTokenUsage.reasoning_output_tokens += [long]$workerSummary.token_usage.reasoning_output_tokens
        $aggregateTokenUsage.total_tokens += [long]$workerSummary.token_usage.total_tokens
    } else {
        $aggregateTokenUsage.unknown_workers++
    }
}

$finalTerminalObject = [ordered]@{
    schema_version = 3
    event = "multi-antigravity-orchestration-terminal"
    status = $aggregateResultStatus
    transport_status = "completed"
    result_status = $aggregateResultStatus
    task_slug = $TaskSlug
    run_id = $runId
    run_dir = $runRelDir
    plan_sha256 = $planSha
    project_manifest_sha256 = $projectManifestSha
    elapsed_seconds = $totalElapsedSeconds
    terminal_execution_mode = $terminalExecutionMode
    max_concurrency = $maxConcurrency
    actual_max_concurrency = $actualMaxConcurrency
    product_audit = $productAudit
    worker_counts = $counts
    token_usage = $aggregateTokenUsage
    workers = $workerSummaries
}

$finalJson = $finalTerminalObject | ConvertTo-Json -Depth 10 -Compress
[System.IO.File]::WriteAllText($multiSignalPath, $finalJson, $utf8NoBom)
[System.IO.File]::WriteAllText($latestSignalPath, $finalJson, $utf8NoBom)
Write-Output $finalJson
