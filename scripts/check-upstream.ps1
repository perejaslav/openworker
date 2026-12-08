[CmdletBinding()]
param(
    [string]$Upstream = 'upstream',
    [string]$Branch = 'main'
)

$ErrorActionPreference = 'Stop'

function Invoke-Git([string[]]$GitArgs) {
    $output = & git @GitArgs 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "git $($GitArgs -join ' ') failed: $($output -join [Environment]::NewLine)"
    }
    return $output
}

$root = (Invoke-Git @('rev-parse', '--show-toplevel') | Select-Object -First 1).Trim()
Set-Location $root
$current = (Invoke-Git @('branch', '--show-current') | Select-Object -First 1).Trim()
if (-not $current) { throw 'HEAD is detached; check out a branch first.' }

Write-Host "Fetching $Upstream/$Branch ..."
Invoke-Git @('fetch', $Upstream, "refs/heads/$Branch`:refs/remotes/$Upstream/$Branch", '--prune') | Out-Null

$upstreamRef = "$Upstream/$Branch"
$counts = ((Invoke-Git @('rev-list', '--left-right', '--count', "$upstreamRef...HEAD") | Select-Object -First 1).Trim() -split '\s+')
$behind = [int]$counts[0]
$ahead = [int]$counts[1]
$base = (Invoke-Git @('merge-base', $upstreamRef, 'HEAD') | Select-Object -First 1).Trim()

Write-Host ''
Write-Host "Current branch : $current"
Write-Host "Upstream       : $upstreamRef"
Write-Host "Merge base     : $base"
Write-Host "Behind upstream: $behind commit(s)"
Write-Host "Ahead upstream : $ahead commit(s)"

if ($behind -gt 0) {
    Write-Host "`nNew upstream commits not in this branch:" -ForegroundColor Yellow
    Invoke-Git @('log', '--oneline', '--decorate', "HEAD..$upstreamRef")
}
if ($ahead -gt 0) {
    Write-Host "`nOur commits not in upstream:" -ForegroundColor Cyan
    Invoke-Git @('log', '--oneline', '--decorate', "$upstreamRef..HEAD")
}
if ($behind -eq 0 -and $ahead -eq 0) {
    Write-Host "`nNo divergence: this branch matches upstream/$Branch." -ForegroundColor Green
} elseif ($behind -eq 0) {
    Write-Host "`nUpstream has no new commits beyond our branch's base." -ForegroundColor Green
} else {
    Write-Host "`nDIVERGENCE DETECTED. Review upstream changes before merging or rebasing." -ForegroundColor Yellow
}