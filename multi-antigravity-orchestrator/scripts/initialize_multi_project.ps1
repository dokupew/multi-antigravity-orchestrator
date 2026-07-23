[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ProjectRoot,

    [string[]]$ModuleRoots = @("src/app")
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$resolvedRoot = [System.IO.Path]::GetFullPath($ProjectRoot)
if (-not (Test-Path -LiteralPath $resolvedRoot -PathType Container)) {
    throw "Project root does not exist: $resolvedRoot"
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$created = [System.Collections.Generic.List[string]]::new()
$preserved = [System.Collections.Generic.List[string]]::new()
$updated = [System.Collections.Generic.List[string]]::new()
$moduleRecords = [System.Collections.Generic.List[object]]::new()
$moduleIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

function Resolve-SafeProjectPath {
    param([string]$RelativePath)

    if ([string]::IsNullOrWhiteSpace($RelativePath) -or [System.IO.Path]::IsPathRooted($RelativePath) -or $RelativePath -like "*..*") {
        throw "Module root must be a safe project-relative path: '$RelativePath'"
    }
    $normalized = $RelativePath.Replace("\", "/").Trim('/')
    if ($normalized -eq "" -or $normalized -eq "." -or $normalized.StartsWith(".codex/")) {
        throw "Invalid module root: '$RelativePath'"
    }
    $absolute = [System.IO.Path]::GetFullPath((Join-Path $resolvedRoot $normalized))
    $rootPrefix = $resolvedRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    if (-not $absolute.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Module root escapes the project: '$RelativePath'"
    }
    return [pscustomobject]@{ Relative = $normalized; Absolute = $absolute }
}

function Write-IfMissing {
    param([string]$Path, [string]$RelativePath, [string]$Content)

    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        $preserved.Add($RelativePath)
        return
    }
    $parent = [System.IO.Path]::GetDirectoryName($Path)
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content.TrimStart() + "`n", $utf8NoBom)
    $created.Add($RelativePath)
}

$projectConstraints = @'
# Project Constraints

## Architecture and layout
- Keep application source in declared source roots, tests under `tests/`, maintained documentation under `docs/`, and generated deliverables under `output/`.
- Keep plans, worker contracts, run logs, handoffs, and signals under `.codex/orchestration/`.

## Shared interfaces
- Record stable cross-module contracts here.

## Quality gates
- Record repository-wide build, test, security, and acceptance commands here.

## Maintenance
- Module `AGENTS.md` files may refine these rules but may not weaken them.
- Keep one-off task instructions in worker contracts, not in persistent constraints.
'@

$moduleConstraints = @'
# Module Constraints

## Responsibility
- Record what this module owns and explicitly does not own.

## Public interface
- Record APIs, file formats, events, or imports relied on by other modules.

## Local conventions
- Record non-obvious implementation and dependency rules.

## Verification
- Record the smallest deterministic checks required after a change.

## Maintenance
- Update this file when a durable invariant changes; do not add one-off task notes.
'@

Write-IfMissing -Path (Join-Path $resolvedRoot "AGENTS.md") -RelativePath "AGENTS.md" -Content $projectConstraints

foreach ($dir in @("tests", "docs", "output", ".codex/orchestration")) {
    $path = Join-Path $resolvedRoot $dir
    if (-not (Test-Path -LiteralPath $path -PathType Container)) {
        New-Item -ItemType Directory -Path $path -Force | Out-Null
        $created.Add($dir + "/")
    } else {
        $preserved.Add($dir + "/")
    }
}

foreach ($moduleRoot in $ModuleRoots) {
    $resolvedModule = Resolve-SafeProjectPath -RelativePath $moduleRoot
    $moduleId = ($resolvedModule.Relative -split '/')[-1].ToLowerInvariant()
    if ($moduleId -notmatch '^[a-z0-9][a-z0-9-]{0,62}$' -or -not $moduleIds.Add($moduleId)) {
        throw "Module roots must resolve to unique slug-compatible final directory names. Invalid or duplicate id: '$moduleId'"
    }
    if (-not (Test-Path -LiteralPath $resolvedModule.Absolute -PathType Container)) {
        New-Item -ItemType Directory -Path $resolvedModule.Absolute -Force | Out-Null
        $created.Add($resolvedModule.Relative + "/")
    }
    $constraintPath = Join-Path $resolvedModule.Absolute "AGENTS.md"
    Write-IfMissing -Path $constraintPath -RelativePath ($resolvedModule.Relative + "/AGENTS.md") -Content $moduleConstraints

    $moduleWriteRoots = @($resolvedModule.Relative + "/")
    if ($resolvedModule.Relative.StartsWith("src/", [System.StringComparison]::OrdinalIgnoreCase)) {
        $moduleTestRoot = "tests/$moduleId"
        $moduleTestPath = Join-Path $resolvedRoot $moduleTestRoot
        if (-not (Test-Path -LiteralPath $moduleTestPath -PathType Container)) {
            New-Item -ItemType Directory -Path $moduleTestPath -Force | Out-Null
            $created.Add($moduleTestRoot + "/")
        }
        $moduleWriteRoots += $moduleTestRoot + "/"
    }
    $moduleRecords.Add([pscustomobject][ordered]@{
        id = $moduleId
        write_roots = $moduleWriteRoots
        constraints = @($resolvedModule.Relative + "/AGENTS.md")
    })
}

$manifestPath = Join-Path $resolvedRoot ".codex/orchestration/PROJECT.json"
$manifestChanged = $false
if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
    try {
        $manifest = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
        throw "Existing project manifest is invalid JSON: $manifestPath"
    }
    foreach ($moduleRecord in $moduleRecords) {
        $existingModule = @($manifest.modules | Where-Object { [string]$_.id -eq [string]$moduleRecord.id })
        if ($existingModule.Count -gt 1) {
            throw "Existing project manifest contains duplicate module id '$($moduleRecord.id)'."
        }
        if ($existingModule.Count -eq 0) {
            $manifest.modules = @($manifest.modules) + $moduleRecord
            $manifestChanged = $true
        } else {
            $existingRoots = @($existingModule[0].write_roots | ForEach-Object { ([string]$_).Replace("\", "/").Trim('/') }) -join "|"
            $newRoots = @($moduleRecord.write_roots | ForEach-Object { ([string]$_).Replace("\", "/").Trim('/') }) -join "|"
            $existingConstraints = @($existingModule[0].constraints | ForEach-Object { ([string]$_).Replace("\", "/").Trim('/') }) -join "|"
            $newConstraints = @($moduleRecord.constraints | ForEach-Object { ([string]$_).Replace("\", "/").Trim('/') }) -join "|"
            if ($existingRoots -ne $newRoots -or $existingConstraints -ne $newConstraints) {
                throw "Existing module '$($moduleRecord.id)' conflicts with requested module roots. Update PROJECT.json explicitly."
            }
        }
    }
    if ($manifestChanged) {
        [System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 8) + "`n", $utf8NoBom)
        $updated.Add(".codex/orchestration/PROJECT.json")
    } else {
        $preserved.Add(".codex/orchestration/PROJECT.json")
    }
} else {
    $manifest = [ordered]@{
        schema_version = 1
        allowed_roots = @("src/", "tests/", "docs/", "output/")
        project_constraints = @("AGENTS.md")
        modules = @($moduleRecords)
    }
    [System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 8) + "`n", $utf8NoBom)
    $created.Add(".codex/orchestration/PROJECT.json")
}

[ordered]@{
    project_root = $resolvedRoot
    created = @($created)
    preserved = @($preserved)
    updated = @($updated)
} | ConvertTo-Json -Depth 4 -Compress
