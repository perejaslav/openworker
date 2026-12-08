#requires -Version 5.1
<#
.SYNOPSIS
  Build the OpenWorker Portable folder (Windows 11 x64, no installer).

.DESCRIPTION
  Portable counterpart to build_windows.ps1:
    1. PyInstaller-bundle the server into onedir (same spec, no venv at runtime).
    2. `tauri build --no-bundle` with a portable overlay that disables the
       in-app updater (endpoints [], active false). The GUI additionally hides
       all update UI when VITE_PORTABLE=1 is set below (UpdateBanner off,
       Settings shows a releases link instead of check/install buttons).
       Update = manual ZIP replacement, data/ kept.
    3. Assemble a clean STAGE dir, mirror it to OpenWorker-Portable/, pack the
       ZIP from the stage only (never from user data), verify archive entries.

  Safety rules (hard):
    - Never stops processes. Only a process whose ExecutablePath points into
      the trees this script overwrites may block the build; anything else is
      unrelated (e.g. the installed app's sidecar).
    - Never copies user data into the ZIP: the archive is packed from a fresh
      stage containing only binaries, docs and an empty data
      skeleton (.keep files). A post-archive entry check aborts on anything
      else (secrets.json, configs, logs, models, workspaces, ...).
    - Never deletes or clears an existing $OutDir\data.
    - Restores every environment variable it sets (VITE_PORTABLE,
      COWORKER_STATE_DIR, COWORKER_SCRATCH_BASE) to its prior state.
    - Never touches %APPDATA% or installed-app data.

  Does NOT patch installed-app behavior: portable paths are compiled into this
  build only when VITE_PORTABLE=1; installed builds keep their normal paths.

  Prerequisites: same as build_windows.ps1 (Rust msvc, Node+npm, .venv with
  pyinstaller, tzdata and typer). No separate launcher toolchain is required.
  No external launcher scripts or wrapper executables are shipped. OpenWorker.exe
  configures portable paths itself before Tauri/WebView2 starts.
#>
[CmdletBinding()]
param(
    [string]$OutDir = ""
)
$ErrorActionPreference = "Stop"

$Here     = Split-Path -Parent $MyInvocation.MyCommand.Path
$Repo     = Split-Path -Parent $Here
$Portable = Join-Path $Repo "portable"
$Gui      = Join-Path $Repo "surfaces\gui"
$Venv     = Join-Path $Repo ".venv"
$PyInst   = Join-Path $Venv "Scripts\pyinstaller.exe"
$Overlay  = Join-Path $Portable "tauri-portable-overlay.json"
$TauriConf = Join-Path $Gui "src-tauri\tauri.conf.json"

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $Repo "OpenWorker-Portable"
}
# Canonical OutDir for reliable path comparisons in the preflight check.
function Trim-TrailingSep($p) {
    # Never trim a filesystem root itself ("D:\" must not become drive-relative "D:").
    $root = ""
    try { $root = [IO.Path]::GetPathRoot($p) } catch { return $p }
    if ($p.Length -gt $root.Length) { return $p.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) }
    return $p
}
try { $OutDirFull = [IO.Path]::GetFullPath($OutDir) } catch { $OutDirFull = $OutDir }
try { $RepoFull = [IO.Path]::GetFullPath($Repo) } catch { $RepoFull = $Repo }
$RepoFull = Trim-TrailingSep $RepoFull
$OutDirFull = Trim-TrailingSep $OutDirFull
$DefaultOutFull = [IO.Path]::Combine($RepoFull, "OpenWorker-Portable")

function Test-PathUnder($child, $parent) {
    # Separator-boundary prefix match, case-insensitive. A filesystem root
    # (drive root "D:\", UNC share root "\\server\share\") already ends with a
    # separator, so no extra one is appended — otherwise "D:\" would never
    # match its own children ("D:\\" prefix). Plain directories get the
    # trailing separator so "D:\github-other" is NOT treated as a child of
    # "D:\github".
    $prefix = $parent
    if (-not $prefix.EndsWith([IO.Path]::DirectorySeparatorChar) -and -not $prefix.EndsWith([IO.Path]::AltDirectorySeparatorChar)) {
        $prefix += [IO.Path]::DirectorySeparatorChar
    }
    return $child.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
}

# -OutDir safety: the stage mirror COPIES INTO OutDir, so a hostile or sloppy
# value could overwrite sources or scripts. Rules (canonicalized,
# case-insensitive, separator-boundary comparisons):
#   - the default $Repo\OpenWorker-Portable is allowed;
#   - a custom OutDir outside the repo tree is allowed;
#   - $Repo itself, any ancestor of $Repo, and any other directory inside
#     $Repo are rejected.
if ($OutDirFull -ieq $DefaultOutFull) {
    # default output, allowed
}
elseif (($OutDirFull -ieq $RepoFull) -or (Test-PathUnder $OutDirFull $RepoFull)) {
    throw "Refusing -OutDir inside the repo tree (except the default output): '$OutDir'. A mirror copy there could overwrite sources or scripts. Use the default or a directory outside the repository."
}
elseif ((Test-PathUnder $RepoFull $OutDirFull) -or ($RepoFull -ieq $OutDirFull)) {
    throw "Refusing -OutDir that contains the repository: '$OutDir'. Use the default or a directory outside the repository."
}

function Require-Cmd($name) {
    if (-not (Get-Command $name -ErrorAction SilentlyContinue)) {
        throw "Required tool '$name' not found on PATH."
    }
}

function Get-ProcessExePath($proc) {
    try { if ($proc.Path) { return $proc.Path } } catch {}
    try {
        $cim = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $proc.Id) -ErrorAction Stop
        if ($cim.ExecutablePath) { return $cim.ExecutablePath }
    } catch {}
    return $null
}

Require-Cmd rustc
Require-Cmd npm
if (-not (Test-Path $PyInst)) { throw "PyInstaller not found at $PyInst. Create .venv first (see build_windows.ps1 header)." }
if (-not (Test-Path $Overlay)) { throw "Portable overlay not found: $Overlay." }
if (-not (Test-Path $TauriConf)) { throw "tauri.conf.json not found: $TauriConf." }

$AppVersion = (Get-Content -Raw $TauriConf | ConvertFrom-Json).version
if ([string]::IsNullOrWhiteSpace($AppVersion)) { throw "Could not read version from $TauriConf." }
Write-Host "==> version: $AppVersion" -ForegroundColor DarkGray

# Release artifacts are computed here (before any build action) so the lock
# probe below can cover the pre-existing files this run will delete/recreate.
$ZipName = "OpenWorker-Portable-$AppVersion-win64.zip"
$ZipPath = Join-Path $Repo $ZipName
$HashPath = "$ZipPath.sha256"

# Process preflight: NEVER stop or block on process identity alone. A process whose
# image lives in a tree this script overwrites is reported as a strong warning;
# a process whose ExecutablePath is unavailable is reported as a plain warning.
# The build aborts only on a CONFIRMED lock: an existing target file that cannot
# be opened exclusively. The probe runs before any Remove-Item, so a tree is
# never partially deleted before we know it is replaceable.
$LockProbeTargets = @(
    (Join-Path $Here "dist\openworker-server\openworker-server.exe"),
    (Join-Path $Gui "src-tauri\binaries\sidecar\openworker-server.exe"),
    (Join-Path $OutDirFull "sidecar\openworker-server.exe")
)
$LockProbeDirs = @(
    (Join-Path $Here "dist\openworker-server"),
    (Join-Path $Here "build"),
    (Join-Path $Gui "src-tauri\binaries\sidecar"),
    (Join-Path $OutDirFull "sidecar")
) | ForEach-Object { try { [IO.Path]::GetFullPath($_).TrimEnd([IO.Path]::DirectorySeparatorChar) } catch { $_ } } |
    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
if ($LockProbeDirs.Count -eq 0) { throw "Internal error: empty lock-probe directory list. Aborting." }
foreach ($p in (Get-Process -Name "openworker-server" -ErrorAction SilentlyContinue)) {
    $ppath = Get-ProcessExePath $p
    if ([string]::IsNullOrWhiteSpace($ppath)) {
        Write-Host ("    WARNING: openworker-server PID {0}: ExecutablePath unavailable, cannot attribute its files; continuing with lock probe." -f $p.Id) -ForegroundColor Yellow
        continue
    }
    try { $full = [IO.Path]::GetFullPath($ppath) } catch { $full = $ppath }
    $hit = $false
    foreach ($t in $LockProbeTargets) {
        try { if ($full -ieq [IO.Path]::GetFullPath($t)) { $hit = $true; break } } catch {}
    }
    if (-not $hit) {
        foreach ($d in $LockProbeDirs) {
            if ($full.StartsWith($d + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { $hit = $true; break }
        }
    }
    if ($hit) {
        Write-Host ("    WARNING: openworker-server PID {0} runs from a tree this script overwrites: {1}" -f $p.Id, $full) -ForegroundColor Yellow
    }
}

function Test-FileReplaceable($path) {
    # $true when the file can be opened exclusively (not locked). Missing files
    # are trivially replaceable. Read-only attribute is not a lock.
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $true }
    $fs = $null
    try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        return $true
    }
    catch [IO.IOException] { return $false }
    finally { if ($fs) { $fs.Close() } }
}

function Get-ProbeFiles($dir) {
    # Missing dir: nothing to lock. Existing but non-enumerable dir (ACL/IO
    # error): fail CLOSED with the exact path, before any deletion/overwrite.
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    try {
        return @(Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction Stop | ForEach-Object { $_.FullName })
    }
    catch {
        throw "Cannot enumerate '$dir' (ACL/IO error). Aborting before any deletion or build overwrite. $_"
    }
}

$LockProbeFiles = @()
foreach ($d in $LockProbeDirs) { $LockProbeFiles += @(Get-ProbeFiles $d) }
# (OutDir top-level files are covered by the mirror probe below.)
# Tauri/Cargo output: a running OpenWorker.exe from a previous build locks the
# binary the linker must replace. Probe only our app names, never the whole
# target tree and never foreign processes.
$ReleaseProbeDir = Join-Path $Gui "src-tauri\target\release"
if (Test-Path -LiteralPath $ReleaseProbeDir) {
    try {
        $LockProbeFiles += @(Get-ChildItem -LiteralPath $ReleaseProbeDir -Filter *.exe -File -Force -ErrorAction Stop |
            Where-Object { $_.Name -match '^(OpenWorker|openworker|coworker|openworker-desktop)\.exe$' } |
            ForEach-Object { $_.FullName })
    }
    catch {
        throw "Cannot enumerate '$ReleaseProbeDir' (ACL/IO error). Aborting before any deletion or build overwrite. $_"
    }
}
# Mirrored files: the stage->OutDir copy overwrites exactly these top-level
# file names (whatever else a user keeps in OutDir, e.g. notes.txt, is never
# touched). data/ is excluded: user data is only ever created, never
# overwritten. Enumeration stays fail-closed.
$MirrorNames = @("OpenWorker.exe", "Start-OpenWorker.cmd", "Start-OpenWorker.exe", "README-Portable.txt", "version.txt")
if (Test-Path -LiteralPath $OutDirFull) {
    try {
        $LockProbeFiles += @(Get-ChildItem -LiteralPath $OutDirFull -File -Force -ErrorAction Stop |
            Where-Object { $MirrorNames -contains $_.Name } |
            ForEach-Object { $_.FullName })
    }
    catch {
        throw "Cannot enumerate '$OutDirFull' (ACL/IO error). Aborting before any deletion or build overwrite. $_"
    }
}
# Release artifacts: pre-existing ZIP/SHA256 are deleted and recreated by this
# run, so a lock on them must abort before any build action. Probed, not touched.
foreach ($rel in @($ZipPath, $HashPath)) {
    if (Test-Path -LiteralPath $rel -PathType Leaf) { $LockProbeFiles += $rel }
}
$locked = @($LockProbeFiles | Where-Object { -not (Test-FileReplaceable $_) })
if ($locked.Count -gt 0) {
    foreach ($f in $locked) { Write-Host "    locked: $f" -ForegroundColor Red }
    throw "Target files are locked by a running process. Close the app/sidecar holding them (tray -> Quit) and rerun. No process was stopped; nothing was deleted."
}
Write-Host "    process preflight: no locks in build trees" -ForegroundColor DarkGray

Write-Host "==> [1/6] PyInstaller: bundling openworker-server" -ForegroundColor Cyan
& $PyInst --noconfirm --clean `
    --distpath (Join-Path $Here "dist") --workpath (Join-Path $Here "build") `
    (Join-Path $Here "openworker-server.spec")
if ($LASTEXITCODE -ne 0) { throw "PyInstaller failed (exit $LASTEXITCODE)" }

Write-Host "==> [2/6] staging sidecar resources" -ForegroundColor Cyan
$BinDir = Join-Path $Gui "src-tauri\binaries"
New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
$Src = Join-Path $Here "dist\openworker-server"
$Dst = Join-Path $BinDir "sidecar"
if (Test-Path $Dst) { Remove-Item -Recurse -Force $Dst }
Copy-Item -Recurse -Force $Src $Dst
Write-Host "    -> $Dst" -ForegroundColor DarkGray

Write-Host "==> [3/6] tauri build --no-bundle (portable: updater off, VITE_PORTABLE=1)" -ForegroundColor Cyan
$hadVite = Test-Path Env:\VITE_PORTABLE
$oldVite = $env:VITE_PORTABLE
$env:VITE_PORTABLE = "1"
$pushed = $false
try {
    Push-Location $Gui
    $pushed = $true
    & (Join-Path $Gui "node_modules\.bin\tauri.cmd") build --no-bundle --config $Overlay
    if ($LASTEXITCODE -ne 0) { throw "tauri build failed (exit $LASTEXITCODE)" }
}
finally {
    if ($pushed) { Pop-Location }
    if ($hadVite) { $env:VITE_PORTABLE = $oldVite } else { Remove-Item Env:\VITE_PORTABLE -ErrorAction SilentlyContinue }
}

$ReleaseDir = Join-Path $Gui "src-tauri\target\release"
try {
    $candidates = Get-ChildItem -Path $ReleaseDir -Filter *.exe -File -Force -ErrorAction Stop |
        Where-Object { $_.Name -notlike "*build*" } |
        Sort-Object Length -Descending
}
catch {
    throw "Cannot enumerate '$ReleaseDir' after tauri build (ACL/IO error). Aborting. $_"
}
# No arbitrary fallback: the probed names below must match the selected binary,
# otherwise a locked file could escape the lock probe. Expected product names only.
$AppExe = $candidates | Where-Object { $_.Name -match '^(OpenWorker|openworker|coworker|openworker-desktop)\.exe$' } | Select-Object -First 1
if (-not $AppExe) { throw "No OpenWorker/openworker/coworker/openworker-desktop.exe found in $ReleaseDir. Refusing to pick an arbitrary exe (lock-probe safety). Candidates were: $((@($candidates | ForEach-Object { $_.Name })) -join ', ')." }
Write-Host "    app exe: $($AppExe.FullName)" -ForegroundColor DarkGray

Write-Host "==> [4/6] assembling clean stage + mirroring to: $OutDirFull" -ForegroundColor Cyan
# The ZIP is packed from $Stage only. $Stage is created fresh by this script, so
# user data can never leak into the archive. $OutDir\data is never deleted,
# cleared, or copied into the ZIP.
$Stage = Join-Path ([IO.Path]::GetTempPath()) ("ow-portable-stage-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $Stage | Out-Null
try {
    Copy-Item -Force $AppExe.FullName (Join-Path $Stage "OpenWorker.exe")
    Copy-Item -Recurse -Force $Src (Join-Path $Stage "sidecar")
    Copy-Item -Force (Join-Path $Portable "README-Portable.txt") (Join-Path $Stage "README-Portable.txt")

    # data/ skeleton: .keep files keep the directories present inside the ZIP
    # (Compress-Archive skips empty dirs). The launcher also mkdirs them at start.
    $dataDirs = @("data\coworker", "data\workspaces", "data\WebView2", "data\cache\huggingface\hub", "data\cache\llama")
    foreach ($d in $dataDirs) {
        $full = Join-Path $Stage $d
        New-Item -ItemType Directory -Force -Path $full | Out-Null
        Set-Content -Path (Join-Path $full ".keep") -Value "" -Encoding ascii
    }

    $sha = ""
    try { $sha = (& git -C $Repo rev-parse --short HEAD).Trim() } catch { $sha = "unknown" }
    $stamp = Get-Date -Format "yyyy-MM-dd HH:mm"
    Set-Content -Path (Join-Path $Stage "version.txt") -Value "OpenWorker Portable $AppVersion`r`nrepo: $sha`r`nbuilt: $stamp`r`nupdater: disabled in portable (manual ZIP update, data/ kept)`r`n" -Encoding ascii

    # Mirror stage -> $OutDir (runnable copy). Existing user files under
    # $OutDir\data are preserved: only missing data dirs are created.
    New-Item -ItemType Directory -Force -Path $OutDirFull | Out-Null
    # Remove only obsolete launchers from the previous portable layout.
    foreach ($oldLauncher in @("Start-OpenWorker.cmd", "Start-OpenWorker.exe")) {
        Remove-Item -LiteralPath (Join-Path $OutDirFull $oldLauncher) -Force -ErrorAction SilentlyContinue
    }
    foreach ($item in Get-ChildItem -Path $Stage -Force) {
        if ($item.Name -ieq "data") { continue }
        Copy-Item -Recurse -Force $item.FullName (Join-Path $OutDirFull $item.Name)
    }
    foreach ($d in $dataDirs) {
        New-Item -ItemType Directory -Force -Path (Join-Path $OutDirFull $d) | Out-Null
    }

    Write-Host "==> [5/6] smoke check (--check in an isolated temp state dir)" -ForegroundColor Cyan
    $ok = $true
    foreach ($p in @("OpenWorker.exe", "sidecar\openworker-server.exe", "README-Portable.txt", "version.txt")) {
        $full = Join-Path $Stage $p
        if (Test-Path $full) { Write-Host "    OK $p" } else { Write-Host "    MISSING $p" -ForegroundColor Red; $ok = $false }
    }
    # Isolated server wiring check: own temp dir only, never the real
    # %APPDATA%\coworker or any user data. Prior env values are restored.
    $smokeState = Join-Path ([IO.Path]::GetTempPath()) ("ow-portable-smoke-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $smokeState | Out-Null
    $hadState = Test-Path Env:\COWORKER_STATE_DIR
    $oldState = $env:COWORKER_STATE_DIR
    $hadScratch = Test-Path Env:\COWORKER_SCRATCH_BASE
    $oldScratch = $env:COWORKER_SCRATCH_BASE
    try {
        $env:COWORKER_STATE_DIR = $smokeState
        $env:COWORKER_SCRATCH_BASE = Join-Path $smokeState "workspaces"
        & (Join-Path $Stage "sidecar\openworker-server.exe") --check 2>&1 | Select-Object -First 5 | Out-String -Width 200 | Write-Host
        if ($LASTEXITCODE -ne 0) { Write-Host "    --check exit code: $LASTEXITCODE" -ForegroundColor Red; $ok = $false }
        else { Write-Host "    --check exit code: 0" -ForegroundColor DarkGray }
    }
    finally {
        if ($hadState) { $env:COWORKER_STATE_DIR = $oldState } else { Remove-Item Env:\COWORKER_STATE_DIR -ErrorAction SilentlyContinue }
        if ($hadScratch) { $env:COWORKER_SCRATCH_BASE = $oldScratch } else { Remove-Item Env:\COWORKER_SCRATCH_BASE -ErrorAction SilentlyContinue }
        Remove-Item -Recurse -Force $smokeState -ErrorAction SilentlyContinue
    }
    if (-not $ok) { throw "Smoke check failed." }

    Write-Host "==> [6/6] packing ZIP + SHA256 (from clean stage only)" -ForegroundColor Cyan
    # $ZipName/$ZipPath/$HashPath were computed before the preflight (their
    # pre-existing files are lock-probed there). Recreate them here.
    if (Test-Path $ZipPath) { Remove-Item -Force $ZipPath }
    if (Test-Path $HashPath) { Remove-Item -Force $HashPath }
    try {
        Compress-Archive -Path (Join-Path $Stage "*") -DestinationPath $ZipPath -Force
        "{0}  {1}" -f (Get-FileHash -Path $ZipPath -Algorithm SHA256).Hash.ToLower(), $ZipName | Set-Content -Path $HashPath -Encoding ascii
        Write-Host "    $ZipPath" -ForegroundColor DarkGray
        Write-Host "    $HashPath" -ForegroundColor DarkGray

        # Post-archive entry check (strict allowlist): only the expected
        # top-level files, the sidecar/ tree, the exact data/ skeleton
        # directories and the five .keep files may be present. Anything else —
        # secrets.json, configs, logs, models, workspaces, stray directories —
        # aborts the release and deletes the artifacts made by this run.
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
        try {
            $entries = @($zip.Entries | ForEach-Object { $_.FullName.Replace('\', '/') })
            $allowedTop = @("OpenWorker.exe", "README-Portable.txt", "version.txt")
            $allowedDataDirs = @(
                "data",
                "data/coworker",
                "data/workspaces",
                "data/WebView2",
                "data/cache",
                "data/cache/huggingface",
                "data/cache/huggingface/hub",
                "data/cache/llama"
            )
            $expectedKeeps = @(
                "data/coworker/.keep",
                "data/workspaces/.keep",
                "data/WebView2/.keep",
                "data/cache/huggingface/hub/.keep",
                "data/cache/llama/.keep"
            )
            foreach ($e in $entries) {
                $isDir = $e.EndsWith('/')
                $n = if ($isDir) { $e.TrimEnd('/') } else { $e }
                if ($n -match '^sidecar(/|$)') { continue }  # PyInstaller build output, no user data
                if ($isDir) {
                    if ($allowedDataDirs -notcontains $n) { throw "ZIP post-check FAILED: unexpected directory entry '$e'. Aborting." }
                    continue
                }
                if ($expectedKeeps -contains $n) { continue }
                if ($allowedTop -contains $n) { continue }
                throw "ZIP post-check FAILED: unexpected file entry '$e' - only expected files and skeleton .keep may ship. Aborting."
            }
            foreach ($k in $expectedKeeps) {
                if ($entries -notcontains $k) { throw "ZIP post-check FAILED: expected skeleton entry missing: $k." }
            }
        }
        finally { $zip.Dispose() }
        Write-Host ("    ZIP post-check: {0} entries, skeleton only, no user data" -f $entries.Count) -ForegroundColor DarkGray
    }
    catch {
        # Never leave a failed release artifact behind.
        Remove-Item -Force $ZipPath, $HashPath -ErrorAction SilentlyContinue
        throw
    }
}
finally {
    Remove-Item -Recurse -Force $Stage -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "Done. Portable folder: $OutDirFull" -ForegroundColor Green
Write-Host "Run: $OutDirFull\OpenWorker.exe"
