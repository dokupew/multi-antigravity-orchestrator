[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ProjectRoot,

    [Parameter(Mandatory)]
    [ValidatePattern("^[a-z0-9][a-z0-9-]{0,62}$")]
    [string]$TaskSlug
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-CompactJson {
    param($Value)
    Write-Output ($Value | ConvertTo-Json -Depth 12 -Compress)
}

$resolvedRoot = [System.IO.Path]::GetFullPath($ProjectRoot)
if (-not (Test-Path -LiteralPath $resolvedRoot -PathType Container)) {
    throw "Project root does not exist: $resolvedRoot"
}

$taskRelDir = ".codex/orchestration/$TaskSlug"
$activeRunPath = Join-Path $resolvedRoot "$taskRelDir/active-run.json"
if (-not (Test-Path -LiteralPath $activeRunPath -PathType Leaf)) {
    Write-CompactJson -Value ([ordered]@{
        schema_version = 1
        event = "multi-antigravity-background-status"
        status = "failed"
        task_slug = $TaskSlug
        reason = "no-active-run-record"
    })
    exit 0
}

try {
    $record = Get-Content -LiteralPath $activeRunPath -Raw | ConvertFrom-Json -ErrorAction Stop
} catch {
    Write-CompactJson -Value ([ordered]@{
        schema_version = 1
        event = "multi-antigravity-background-status"
        status = "failed"
        task_slug = $TaskSlug
        reason = "invalid-active-run-record"
    })
    exit 0
}

$runId = [string]$record.run_id
if ([string]$record.task_slug -ne $TaskSlug -or $runId -notmatch '^[0-9]{8}T[0-9]{9}Z-[a-f0-9]{8}$') {
    Write-CompactJson -Value ([ordered]@{
        schema_version = 1
        event = "multi-antigravity-background-status"
        status = "failed"
        task_slug = $TaskSlug
        reason = "invalid-active-run-identity"
    })
    exit 0
}

$signalRelPath = "$taskRelDir/runs/$runId/multi-signal.json"
$signalPath = Join-Path $resolvedRoot $signalRelPath
$startedAt = [DateTimeOffset]::Parse([string]$record.started_at_utc)
$elapsedSeconds = [Math]::Max(0, [int]([DateTimeOffset]::UtcNow - $startedAt).TotalSeconds)

if (Test-Path -LiteralPath $signalPath -PathType Leaf) {
    try {
        $signal = Get-Content -LiteralPath $signalPath -Raw | ConvertFrom-Json -ErrorAction Stop
        Write-CompactJson -Value ([ordered]@{
            schema_version = 1
            event = "multi-antigravity-background-status"
            status = "terminal"
            task_slug = $TaskSlug
            run_id = $runId
            elapsed_seconds = $elapsedSeconds
            signal = $signal
        })
    } catch {
        Write-CompactJson -Value ([ordered]@{
            schema_version = 1
            event = "multi-antigravity-background-status"
            status = "failed"
            task_slug = $TaskSlug
            run_id = $runId
            elapsed_seconds = $elapsedSeconds
            reason = "invalid-terminal-signal"
        })
    }
    exit 0
}

$processAlive = $false
try {
    $process = Get-Process -Id ([int]$record.pid) -ErrorAction Stop
    $processAlive = [Math]::Abs(($process.StartTime.ToUniversalTime() - $startedAt.UtcDateTime).TotalSeconds) -le 10
} catch {}

if ($processAlive) {
    Write-CompactJson -Value ([ordered]@{
        schema_version = 1
        event = "multi-antigravity-background-status"
        status = "running"
        task_slug = $TaskSlug
        run_id = $runId
        pid = [int]$record.pid
        elapsed_seconds = $elapsedSeconds
        signal_path = $signalRelPath
    })
} else {
    Write-CompactJson -Value ([ordered]@{
        schema_version = 1
        event = "multi-antigravity-background-status"
        status = "failed"
        task_slug = $TaskSlug
        run_id = $runId
        elapsed_seconds = $elapsedSeconds
        reason = "supervisor-exited-without-terminal-signal"
        stdout_log = [string]$record.stdout_log
        stderr_log = [string]$record.stderr_log
    })
}
