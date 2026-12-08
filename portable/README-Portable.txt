OpenWorker Portable (Windows 11 x64)
====================================

Portable layout: OpenWorker.exe detects its portable build and directs its
state, WebView2 profile, caches and per-conversation scratch inside data/.
System temp files (%TEMP%) are still used for ephemeral locks/downloads, and
machine-bound integrations (autostart, OpenShell sandbox, external Ollama
models) live outside the folder by design. A full no-external-writes claim
requires the clean-VM acceptance run (step 5 below) — it has not been done yet.

Layout
  OpenWorker.exe            app (Tauri, --no-bundle build)
  sidecar/                  openworker-server.exe + _internal/ (PyInstaller onedir)
  data/coworker/            COWORKER_STATE_DIR (config, secrets, logs, models)
  data/workspaces/          COWORKER_SCRATCH_BASE (per-conversation scratch)
  data/WebView2/            WEBVIEW2_USER_DATA_FOLDER (browser profile)
  data/cache/               LLAMA_CACHE + HF caches + XDG_CACHE_HOME
  version.txt               repo SHA + build date

Run
  Double-click OpenWorker.exe. No BAT/CMD/PowerShell launcher or separate
  wrapper is required.
  First launch: Windows SmartScreen warns (build is unsigned) -> More info -> Run anyway.
  Do NOT run the installed OpenWorker at the same time: single-instance
  will raise the already-running window instead of the portable one.

What stays portable
  Settings, keys (secrets.json), conversations, logs, STT models,
  scratch workspaces, WebView2 profile, llama/HF caches.
  App writes to %TEMP% as usual (ephemeral locks/downloads) — not counted.

What is NOT portable (by design)
  - Autostart / OpenShell sandbox: machine-bound, off by default.
  - External Ollama (localhost:11434): its models live where Ollama stores
    them, outside this folder. Local llamacpp downloads stay in data/cache.
  - Update: in-app auto-update and in-app install are DISABLED in portable
    (updater endpoints are empty AND the update banner/buttons are compiled
    out via VITE_PORTABLE=1; Settings shows a releases-page link instead).
    Update = download new portable ZIP, verify SHA256, replace
    OpenWorker.exe + sidecar/, keep data/.
    Check releases manually in a browser. Installed-app behavior is unchanged
    (VITE_PORTABLE is off there).
  - FAT32/exFAT/network drives: no NTFS ACLs, secrets.json is NOT
    user-only there. Use NTFS for real use. App already ACLs state_dir
    via icacls on NTFS.

Move / backup
  Close via tray -> Quit, copy the whole folder to another disk or path
  (spaces in path are fine). Backup = copy data/.

Acceptance (clean Win11 VM)
  1. Rename %APPDATA%\coworker away. Start portable, configure model.
  2. Tray -> Quit, restart: settings + history intact.
  3. %APPDATA%\coworker NOT recreated; data/coworker/logs fresh;
     data/WebView2 populated; scratch under data/workspaces.
  4. Move folder to another disk/path with space, repeat 2-3.
  5. Monitor %USERPROFILE% / %APPDATA% / %LOCALAPPDATA% / %TEMP%:
     only expected user-chosen workspace paths + TEMP may appear.
