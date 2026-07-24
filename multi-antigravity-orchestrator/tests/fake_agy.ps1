param()

Set-StrictMode -Off
$ErrorActionPreference = "Stop"

if ($args.Count -eq 1 -and $args[0] -eq "models") {
    Write-Output "gemini-3.6-flash-high"
    Write-Output "gemini-3.5-pro"
    Write-Output "test-model"
    exit 0
}

# Parse worker prompt from arguments
$prompt = ""
for ($i = 0; $i -lt $args.Count; $i++) {
    if ($args[$i] -eq "--print" -and ($i + 1) -lt $args.Count) {
        $prompt = $args[$i + 1]
        break
    }
}

if (-not $prompt) {
    Write-Error "fake_agy.ps1: Missing --print argument"
    exit 1
}

# Extract worker id, run output directory, and task path from prompt
$wId = ""
$workerOutRelDir = ""
if ($prompt -match "Before exiting, write\s+(\S+)/result\.json") {
    $workerOutRelDir = $Matches[1]
    $wId = ($workerOutRelDir.Replace("\", "/").Trim('/') -split '/')[-1]
}

$taskPath = ""
if ($prompt -match "Read and obey (\S+) as the complete task contract") {
    $taskPath = $Matches[1]
}

if (-not $wId -or -not $workerOutRelDir -or -not $taskPath) {
    Write-Error "fake_agy.ps1: Could not parse worker id, output directory, or task path from prompt"
    exit 1
}

$absTaskPath = [System.IO.Path]::GetFullPath($taskPath)
if (-not (Test-Path -LiteralPath $absTaskPath -PathType Leaf)) {
    Write-Error "fake_agy.ps1: Task contract file not found: $absTaskPath"
    exit 1
}

$taskContent = [System.IO.File]::ReadAllText($absTaskPath, [System.Text.Encoding]::UTF8)
$taskLines = @($taskContent -split "\r?\n")
$verificationCommands = @()
$verificationIndex = [Array]::IndexOf($taskLines, "## Verification")
if ($verificationIndex -ge 0) {
    $sectionEnd = $taskLines.Count
    for ($i = $verificationIndex + 1; $i -lt $taskLines.Count; $i++) { if ($taskLines[$i] -match '^##\s+') { $sectionEnd = $i; break } }
    $opening = -1
    for ($i = $verificationIndex + 1; $i -lt $sectionEnd; $i++) { if ($taskLines[$i].Trim() -ceq '```powershell') { $opening = $i; break } }
    if ($opening -ge 0) {
        $cursor = $opening + 1
        while ($cursor -lt $sectionEnd -and $taskLines[$cursor].Trim() -cne '```') {
            if (-not [string]::IsNullOrWhiteSpace($taskLines[$cursor])) { $verificationCommands += $taskLines[$cursor] }
            $cursor++
        }
    }
}

# Parse fake worker config if present
$cfg = @{
    sleep_ms = 200
    hang = $false
    mutate_contract = $false
    mutate_plan = $false
    mutate_manifest = $false
    exit_code = 0
    status = "success"
    changed_files = @()
    skip_result = $false
    skip_report = $false
    oversized_report = $false
    write_files = @()
    delete_files = @()
    checks = $null
    constraint_updates = @()
    token_usage = $null
    require_sandbox = $false
    forbid_sandbox = $false
}

if ($taskContent -match "(?s)<!-- FAKE_WORKER_CONFIG\s*(\{.*?\})\s*-->") {
    try {
        $parsedCfg = $Matches[1] | ConvertFrom-Json
        $pProps = Get-Member -InputObject $parsedCfg -MemberType NoteProperty | Select-Object -ExpandProperty Name
        foreach ($prop in $pProps) {
            $cfg[$prop] = $parsedCfg.$prop
        }
    } catch {
        Write-Error "fake_agy.ps1: Invalid JSON in FAKE_WORKER_CONFIG"
        exit 1
    }
}

$hasSandboxArgument = @($args | Where-Object { $_ -eq "--sandbox" }).Count -gt 0
if ($cfg.require_sandbox -and -not $hasSandboxArgument) {
    Write-Error "fake_agy.ps1: Expected --sandbox."
    exit 21
}
if ($cfg.forbid_sandbox -and $hasSandboxArgument) {
    Write-Error "fake_agy.ps1: Did not expect --sandbox."
    exit 22
}

if ($cfg.hang) {
    Start-Sleep -Seconds 300
    exit 0
}

if ($cfg.sleep_ms -gt 0) {
    Start-Sleep -Milliseconds $cfg.sleep_ms
}

# Perform any file writes requested by test
if ($cfg.write_files) {
    foreach ($wf in $cfg.write_files) {
        $relPath = [string]$wf.path
        $absPath = [System.IO.Path]::GetFullPath($relPath)
        $parentDir = [System.IO.Path]::GetDirectoryName($absPath)
        if ($parentDir -and -not (Test-Path -LiteralPath $parentDir -PathType Container)) {
            New-Item -ItemType Directory -Path $parentDir -Force | Out-Null
        }
        $cnt = if ($wf.content) { [string]$wf.content } else { "test output" }
        [System.IO.File]::WriteAllText($absPath, $cnt, [System.Text.Encoding]::UTF8)
    }
}
if ($cfg.delete_files) {
    foreach ($deletePath in @($cfg.delete_files)) {
        $absoluteDeletePath = [System.IO.Path]::GetFullPath([string]$deletePath)
        if (Test-Path -LiteralPath $absoluteDeletePath -PathType Leaf) { Remove-Item -LiteralPath $absoluteDeletePath -Force }
    }
}

# Perform contract or plan mutation if requested
if ($cfg.mutate_contract) {
    [System.IO.File]::AppendAllText($absTaskPath, "`n<!-- mutated -->", [System.Text.Encoding]::UTF8)
}

if ($cfg.mutate_plan) {
    $planPath = Join-Path (Split-Path (Split-Path $absTaskPath -Parent) -Parent) "PLAN.json"
    if (Test-Path -LiteralPath $planPath -PathType Leaf) {
        [System.IO.File]::AppendAllText($planPath, " ", [System.Text.Encoding]::UTF8)
    }
}

if ($cfg.mutate_manifest) {
    $manifestPath = Join-Path (Get-Location) ".codex/orchestration/PROJECT.json"
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        [System.IO.File]::AppendAllText($manifestPath, " ", [System.Text.Encoding]::UTF8)
    }
}

if ($cfg.exit_code -ne 0) {
    exit $cfg.exit_code
}

# Prepare worker output directory
$outDir = [System.IO.Path]::GetFullPath($workerOutRelDir)
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
$resultPath = Join-Path $outDir "result.json"
$reportPath = Join-Path $outDir "report.md"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Write result.json
if (-not $cfg.skip_result) {
    $reportedChecks = if ($null -ne $cfg.checks) {
        @($cfg.checks)
    } else {
        @($verificationCommands | ForEach-Object { [ordered]@{ command = [string]$_; exit_code = 0; result = "passed"; declared = $true } })
    }
    $resObj = [ordered]@{
        status = $cfg.status
        changed_files = @($cfg.changed_files)
        checks = @($reportedChecks)
        risks = @()
        constraint_candidates = @()
    }
    if ($prompt -match "constraint_candidates, constraint_updates") {
        $resObj.constraint_updates = @($cfg.constraint_updates)
    }
    if ($prompt -match "constraint_updates, token_usage") {
        $resObj.token_usage = if ($null -ne $cfg.token_usage) {
            $cfg.token_usage
        } else {
            [ordered]@{
                input_tokens = $null
                cached_input_tokens = $null
                output_tokens = $null
                reasoning_output_tokens = $null
                total_tokens = $null
                source = "unavailable"
            }
        }
    }
    $resJson = $resObj | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($resultPath, $resJson, $utf8NoBom)
}

# Write report.md
if (-not $cfg.skip_report) {
    $repText = @"
# Outcome
Completed successfully.

# Deliverables
- Output file created.

# Checks
- All tests passed.

# Risks
None.

# Constraint Candidates
None.

$(if ($prompt -match "Constraint Updates") { "# Constraint Updates`n$(@($cfg.constraint_updates).Count) update(s) reported.`n" } else { "" })
# Token Usage
unavailable
"@
    if ($cfg.oversized_report) {
        $repText += "`n" + ("X" * 4200)
    }
    [System.IO.File]::WriteAllText($reportPath, $repText, $utf8NoBom)
}

exit 0
