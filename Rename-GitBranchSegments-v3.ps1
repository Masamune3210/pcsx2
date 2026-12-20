#requires -Version 7.0
<#
.SYNOPSIS
    Batch-rename branches such as note-working/jd22-exact-dns-endpoint-routing
    to note-working/jd22/exact-dns-endpoint-routing.
.DESCRIPTION
    Dry run by default. With -Apply, use a single atomic Git push per batch
    to create replacement branches and remove their originals, guarded by
    exact expected SHAs. Local branches are renamed only if they match the
    source remote commit and are not checked out in any worktree.
    Only direct children of each chosen namespace are considered. Existing
    grouped branches are left alone.

    Never run two copies (including v1/v2) against the same remote at once.
.EXAMPLE
    .\Rename-GitBranchSegments-v3.ps1
.EXAMPLE
    .\Rename-GitBranchSegments-v3.ps1 -Apply
.EXAMPLE
    .\Rename-GitBranchSegments-v3.ps1 -Apply -BatchSize 25 -Limit 100
.EXAMPLE
    .\Rename-GitBranchSegments-v3.ps1 -Apply -Namespaces note-working,note-finished
#>
[CmdletBinding()]
param(
    [string]$Remote = 'origin',
    [string[]]$Namespaces = @('note-working'),
    [ValidateRange(0,1000000)][int]$Limit = 0,
    [ValidateRange(1,100)][int]$BatchSize = 25,
    [switch]$Apply
)

$ErrorActionPreference = 'Stop'

function Invoke-Git {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = @(& git @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "git $($Arguments -join ' ') failed (exit $LASTEXITCODE): $($output -join ' | ')"
    }
    return $output
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git executable not found.'
}
$inside = @(Invoke-Git -Arguments @('rev-parse','--is-inside-work-tree'))
if ($inside.Count -eq 0 -or $inside[0].Trim() -ne 'true') {
    throw 'Run from inside a Git working tree.'
}
$null = @(Invoke-Git -Arguments @('remote','get-url',$Remote))

# This is the authoritative remote state for the initial proposal.
$remoteHeads = [System.Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($line in @(Invoke-Git -Arguments @('ls-remote','--heads','--refs',$Remote))) {
    if ($line -match '^([0-9a-fA-F]{40,64})\s+refs/heads/(.+)$') {
        $remoteHeads[$Matches[2]] = $Matches[1]
    }
}
$localHeads = [System.Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($line in @(Invoke-Git -Arguments @('for-each-ref','--format=%(refname:strip=2)%09%(objectname)','refs/heads'))) {
    if ($line -match '^(.+)\t([0-9a-fA-F]{40,64})$') {
        $localHeads[$Matches[1]] = $Matches[2]
    }
}
$checkedOut = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($line in @(Invoke-Git -Arguments @('worktree','list','--porcelain'))) {
    if ($line -match '^branch refs/heads/(.+)$') {
        $null = $checkedOut.Add($Matches[1])
    }
}

# Check collisions against both local and remote branches. Include
# prefix collisions: refs/heads/foo and refs/heads/foo/bar cannot coexist.
$existingNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($name in $remoteHeads.Keys) { $null = $existingNames.Add($name) }
foreach ($name in $localHeads.Keys) { $null = $existingNames.Add($name) }
function Find-Conflict {
    param([string]$Name, [string]$Original)
    if ($existingNames.Contains($Name) -and $Name -ne $Original) { return $Name }
    $prefix = $Name
    while ($prefix.Contains('/')) {
        $prefix = $prefix.Substring(0,$prefix.LastIndexOf('/'))
        if ($prefix -ne $Original -and $existingNames.Contains($prefix)) { return $prefix }
    }
    foreach ($oldName in $existingNames) {
        if ($oldName -ne $Original -and $oldName.StartsWith("$Name/",[StringComparison]::OrdinalIgnoreCase)) {
            return $oldName
        }
    }
    return $null
}

$changes = [System.Collections.Generic.List[object]]::new()
$skipped = [System.Collections.Generic.List[string]]::new()
foreach ($old in @($remoteHeads.Keys | Sort-Object)) {
    if ($old -notmatch '^(?<namespace>[^/]+)/(?<leaf>[^/]+)$') { continue }
    $namespace = $Matches['namespace']
    $leaf = $Matches['leaf']
    if ($Namespaces -notcontains $namespace) { continue }
    if ($leaf -notmatch '^(?<group>[^-]+)-(?<remainder>.+)$') { continue }
    $new = "$namespace/$($Matches['group'])/$($Matches['remainder'])"
    $sha = $remoteHeads[$old]
    try {
        $null = @(Invoke-Git -Arguments @('check-ref-format',"refs/heads/$new"))
    }
    catch {
        $skipped.Add("$old : invalid target '$new'")
        continue
    }
    $conflict = Find-Conflict -Name $new -Original $old
    if ($null -ne $conflict) {
        $skipped.Add("$old : target '$new' conflicts with '$conflict'")
        continue
    }
    if ($checkedOut.Contains($old)) {
        $skipped.Add("$old : currently checked out in a worktree")
        continue
    }
    $hasLocal = $localHeads.ContainsKey($old)
    if ($hasLocal -and $localHeads[$old] -ne $sha) {
        $skipped.Add("$old : local and remote SHAs differ; preserving local work")
        continue
    }
    $changes.Add([pscustomobject]@{ Old=$old; New=$new; Sha=$sha; Local=$hasLocal })
}

if ($Limit -gt 0 -and $changes.Count -gt $Limit) {
    $selected = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($changes | Select-Object -First $Limit)) { $selected.Add($item) }
    Write-Host "Limit: $Limit out of $($changes.Count) eligible names."
    $changes = $selected
}
Write-Host "Remote: $Remote | Namespaces: $($Namespaces -join ', ') | Batch size: $BatchSize"
Write-Host "Proposed: $($changes.Count) rename(s)"
foreach ($item in $changes) {
    $kind = if ($item.Local) { 'local + remote' } else { 'remote' }
    Write-Host "  $($item.Old) -> $($item.New) [$kind]"
}
if ($skipped.Count -gt 0) {
    Write-Warning "$($skipped.Count) skipped candidate(s):"
    foreach ($msg in $skipped) { Write-Host "  SKIP $msg" }
}
if (-not $Apply) {
    Write-Host "`nDry run only. Add -Apply to execute."
    return
}
if ($changes.Count -eq 0) { Write-Host 'Nothing to rename.'; return }

# A single fetch and push per batch, rather than v2's FOUR network operations
# per branch. Atomic push makes each batch all-or-nothing. Exact leases check
# every old SHA, and require every new target to remain nonexistent.
$total = $changes.Count
$done = 0
$failures = 0
for ($start = 0; $start -lt $total; $start += $BatchSize) {
    $end = [Math]::Min($start + $BatchSize - 1,$total - 1)
    $batch = @($changes[$start..$end])
    Write-Host "`nBatch $([Math]::Floor($start/$BatchSize)+1): $($batch.Count) branch(es)"
    $fetchArgs = [System.Collections.Generic.List[string]]::new()
    $fetchArgs.Add('fetch'); $fetchArgs.Add('--no-tags'); $fetchArgs.Add($Remote)
    foreach ($item in $batch) { $fetchArgs.Add("refs/heads/$($item.Old)") }
    try {
        $null = @(Invoke-Git -Arguments $fetchArgs.ToArray())
    }
    catch {
        Write-Warning "Bulk fetch failed: $_"
        Write-Warning 'No remote references from this batch were changed. Re-run after resolving the problem.'
        $failures += $batch.Count
        continue
    }

    $pushArgs = [System.Collections.Generic.List[string]]::new()
    $pushArgs.Add('push'); $pushArgs.Add('--atomic'); $pushArgs.Add('--porcelain')
    foreach ($item in $batch) {
        $oldRef = "refs/heads/$($item.Old)"
        $newRef = "refs/heads/$($item.New)"
        # Empty expected SHA: new branch must not yet exist.
        $pushArgs.Add("--force-with-lease=${newRef}:")
        # Old branch must still equal the SHA seen during ls-remote.
        $pushArgs.Add("--force-with-lease=${oldRef}:$($item.Sha)")
    }
    $pushArgs.Add($Remote)
    foreach ($item in $batch) {
        $pushArgs.Add("$($item.Sha):refs/heads/$($item.New)")
        $pushArgs.Add(":refs/heads/$($item.Old)")
    }
    try {
        $null = @(Invoke-Git -Arguments $pushArgs.ToArray())
    }
    catch {
        Write-Warning "Atomic rename batch rejected: $_"
        Write-Warning 'The batch was NOT partially applied. Retry with -BatchSize 1 to isolate a blocked branch.'
        $failures += $batch.Count
        continue
    }

    # Only after the remote atomic transaction commits do local branches move.
    # 'git push' normally updates origin/* refs; a single fetch --prune after
    # the loop refreshes the tracking tree for all batches at once.
    foreach ($item in $batch) {
        if ($item.Local) {
            try {
                $localResult = @(Invoke-Git -Arguments @('rev-parse', "refs/heads/$($item.Old)"))
                $currentLocal = $localResult[0].Trim()
                if ($currentLocal -ne $item.Sha) {
                    throw "Local branch moved to $currentLocal; expected $($item.Sha)"
                }
                $null = @(Invoke-Git -Arguments @('branch','-m','--',$item.Old,$item.New))
            }
            catch {
                Write-Warning "Remote rename OK, but could not rename local $($item.Old): $_"
            }
        }
    }
    $done += $batch.Count
    Write-Host "  OK: $($batch.Count) remote rename(s) committed atomically."
}

if ($done -gt 0) {
    Write-Host "`nRefreshing remote tracking refs once ..."
    try {
        $null = @(Invoke-Git -Arguments @('fetch','--no-tags','--prune',$Remote))
    }
    catch {
        Write-Warning "Remote changes succeeded, but tracking-ref refresh failed: $_"
    }
    foreach ($item in $changes) {
        # Only set upstream for a successfully renamed local branch.
        if ($item.Local -and $localHeads.ContainsKey($item.Old)) {
            $localNameExists = @(& git show-ref --verify --quiet "refs/heads/$($item.New)" 2>&1)
            if ($LASTEXITCODE -eq 0) {
                try {
                    $null = @(Invoke-Git -Arguments @('branch',"--set-upstream-to=${Remote}/$($item.New)",$item.New))
                }
                catch { Write-Warning "Couldn't set upstream of $($item.New): $_" }
            }
        }
    }
}
Write-Host "`nDone. Remote renames: $done; failed/skipped during apply: $failures; preflight skips: $($skipped.Count)."
if ($failures -gt 0) { exit 1 }
