#Requires -Version 7.0
<#
.SYNOPSIS
    Interactively create local tracking branches from origin or delete local branches.
.DESCRIPTION
    Run from anywhere inside a Git working tree. Prompts for Pull (fetch origin and
    create missing local tracking branches) or Wipe (force-delete local branches),
    then optionally filters to a slash-separated branch prefix such as note-working.

    Pull never switches branches or advances existing local branches.
    Wipe never removes remote branches. If the current branch is selected for
    deletion, the script detaches HEAD at its current commit first.
#>

$ErrorActionPreference = 'Stop'
# Some expected Git status checks return exit code 1; handle native exit codes explicitly.
$PSNativeCommandUseErrorActionPreference = $false

$repoRoot = git rev-parse --show-toplevel 2>$null
if ($LASTEXITCODE -ne 0 -or -not $repoRoot) {
    Write-Host 'Error: Run this script with a Git working tree as the current directory.' -ForegroundColor Red
    exit 1
}

Write-Host "Repository: $repoRoot"
Write-Host '  Pull = fetch origin and create missing local tracking branches (no merges/pulls).'
Write-Host '  Wipe = force-delete local branch references (never remote branches).'
Write-Host ''

while ($true) {
    $choice = (Read-Host 'Choose [P]ull, [W]ipe, or [Q]uit').Trim().ToLowerInvariant()
    if ($choice -in @('p', 'pull', 'w', 'wipe', 'q', 'quit')) { break }
    Write-Host 'Enter P, W, or Q.' -ForegroundColor Yellow
}
if ($choice -in @('q', 'quit')) { exit 0 }

$rawFolder = (Read-Host 'Branch folder/prefix (e.g. note-working or archive/note-finished; Enter = ALL)').Trim()
$folder = $rawFolder.Replace('\', '/').Trim('/')

# Accept origin/note-working as a convenience, but always match branch names.
if ($folder.StartsWith('origin/', [StringComparison]::Ordinal)) {
    $folder = $folder.Substring('origin/'.Length)
}
if ($rawFolder -and -not $folder) {
    Write-Host 'Invalid folder filter; cancelling to avoid accidentally selecting ALL branches.' -ForegroundColor Red
    exit 1
}

function Test-BranchInFolder([string] $branchName) {
    if (-not $folder) { return $true }
    return $branchName.StartsWith("$folder/", [StringComparison]::Ordinal)
}

$scope = if ($folder) { "$folder/*" } else { 'ALL branches' }

if ($choice -in @('p', 'pull')) {
    git remote get-url origin >$null 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Error: This repository has no remote named 'origin'." -ForegroundColor Red
        exit 1
    }

    Write-Host "`nFetching origin..." -ForegroundColor Cyan
    git fetch --prune origin '+refs/heads/*:refs/remotes/origin/*'
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'Fetch failed. No local branches were created.' -ForegroundColor Red
        exit 1
    }

    $branches = @(git for-each-ref '--format=%(refname:strip=3)' refs/remotes/origin |
        Where-Object { $_ -and $_ -ne 'HEAD' -and (Test-BranchInFolder $_) })

    Write-Host "`nRemote branches in scope ($scope): $($branches.Count)"
    $created = 0
    $skipped = 0
    $failed = 0

    foreach ($branch in $branches) {
        git show-ref --verify --quiet "refs/heads/$branch"
        if ($LASTEXITCODE -eq 0) {
            $skipped++
            continue
        }

        git branch --track $branch "origin/$branch"
        if ($LASTEXITCODE -eq 0) { $created++ }
        else { $failed++; Write-Warning "Failed to create local branch: $branch" }
    }

    Write-Host "`nDone. Created: $created | Already local: $skipped | Failed: $failed" -ForegroundColor Cyan
    Write-Host 'Existing local branches were not updated or checked out.'
    if ($failed) { exit 1 }
    exit 0
}

$branches = @(git for-each-ref '--format=%(refname:short)' refs/heads |
    Where-Object { $_ -and (Test-BranchInFolder $_) })

Write-Host "`nLocal branches selected for deletion ($scope): $($branches.Count)"
if ($branches.Count -eq 0) {
    Write-Host 'Nothing to delete.'
    exit 0
}

$branches | ForEach-Object { Write-Host "  $_" }
Write-Warning 'Wipe uses git branch -D, including for branches with unmerged commits.'
Write-Warning 'Remote branches are untouched. Uncommitted work is not intentionally discarded.'
if ((Read-Host 'Type DELETE to confirm') -cne 'DELETE') {
    Write-Host 'Cancelled. No branches were deleted.'
    exit 0
}

$current = git branch --show-current
if ($LASTEXITCODE -ne 0) {
    Write-Host 'Could not determine the current branch; cancelling.' -ForegroundColor Red
    exit 1
}

if ($current -and ($branches -ccontains $current)) {
    Write-Host "Detaching HEAD so the current branch '$current' can be deleted..." -ForegroundColor Yellow
    git switch --detach HEAD
    if ($LASTEXITCODE -ne 0) {
        Write-Host 'Could not detach HEAD; cancelling deletion.' -ForegroundColor Red
        exit 1
    }
}

$deleted = 0
$failed = 0
foreach ($branch in $branches) {
    git branch -D -- $branch
    if ($LASTEXITCODE -eq 0) { $deleted++ }
    else {
        $failed++
        Write-Warning "Failed to delete local branch: $branch (possibly in use by another worktree)."
    }
}

Write-Host "`nDone. Deleted: $deleted | Failed: $failed" -ForegroundColor Cyan
if ($failed) { exit 1 }
