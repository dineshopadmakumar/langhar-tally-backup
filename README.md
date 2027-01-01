# Tally Backup

Tally Backup is a small Windows notification-area app that backs up Tally
accounting backup folders to Google Cloud Storage.

- **Tray app** — runs scheduled syncs, shows status and failure notifications,
  and opens the Settings dialog (source folder, bucket, credentials, sync
  interval, pause, start with Windows, delete local files after upload).
- **Sync engine** — mirrors the source folder structure into the bucket and
  uploads files under a timestamped version name; existing objects are never
  overwritten. An unchanged local snapshot re-checks Cloud Storage every 24
  hours; enable **Check Cloud Storage before skipping unchanged backups** in
  Settings (config `VerifyRemoteEverySync`), pass `-ForceRemoteVerify`, or use
  **Run backup now** in the tray to verify immediately and re-upload objects
  deleted from the bucket. See the comment-based help at the top of
  `Tally-Backup.ps1` for the full behaviour, Cloud Logging events and exit codes.
- **Delete uploaded files from this PC** — optional cleanup (Settings →
  **Delete local backup files after they are uploaded**, config
  `DeleteUploadedFiles`, CLI `-DeleteUploadedFiles`, off by default). Files are
  deleted only after the upload succeeds and every file is confirmed in Cloud
  Storage (uploaded in this run or matched by MD5 against an existing object).
  Deletion is permanent: files are not moved to the Recycle Bin. Folders are
  kept, and files that change during a sync or cannot be deleted stay on the PC;
  the next sync retries them. An empty backup folder is treated as unchanged
  (exit code 3) while the option is on.

## Install (Windows)

Run the installer:

```
Tally-Backup-Setup-<version>.exe
```

The installer builds a per-user install (no administrator prompt) in
`%LOCALAPPDATA%\Programs\Tally Backup`:

- stops a running Tally Backup tray, replaces `Tally-Backup.ps1` and the
  runtime assets (removing files from the previous version while preserving
  settings, logs, sync state and the hash cache), and starts the tray again;
- rewrites or removes the `LangharTallyBackup` Windows startup registration
  to match the saved `StartWithWindows` setting;
- creates the Start Menu shortcut **Tally Backup** (and optionally a desktop
  shortcut);
- writes the default `sync-tally-backups.config.json` when missing;
- registers **Tally Backup** in Windows Settings → Apps so it can be
  uninstalled.

If an upgrade fails partway through, the previous app files are restored and
the installer keeps the downloaded setup for a later retry.

Settings, logs, sync state and the MD5 hash cache live next to the installed
script and are preserved on upgrade. Backup folders on disk and objects in
Cloud Storage are never touched by install or uninstall.

### Update

The tray tooltip and menu show the running version. Installed copies check the
latest GitHub release of `dineshopadmakumar/langhar-tally-backup` shortly after
startup and every 6 hours. When a newer release is published with a
`Tally-Backup-Setup-<version>.exe` asset, the tray app downloads it (verifying
the release SHA-256 digest when GitHub provides one), waits for any running sync
to finish, closes, runs the installer silently and restarts the new version.

- Use **Check for updates...** / **Update to vX...** in the tray menu to check or
  install on demand.
- Clear **Install new releases automatically** in Settings (config `AutoUpdate`,
  default `true`) to only be notified of new releases.
- You can still run the new installer manually; it stops the running tray,
  replaces the app files and restarts the tray. There is no separate launcher
  script.

To publish a release, commit your changes and push a `v<version>` tag. The tag
is the source of truth: the GitHub Actions workflow stamps that version into the
release build of `Tally-Backup.ps1`, builds
`dist/Tally-Backup-Setup-<version>.exe` and attaches it to the release. Local
builds use the nearest reachable `v<version>` git tag, or `$script:AppVersion` in
`src/00-entry.ps1` if the repository has no tags.

### Uninstall

Use Windows Settings → Apps → **Tally Backup** → Uninstall (or run the
uninstaller from `%LOCALAPPDATA%\Programs\Tally Backup`). The uninstaller stops
the tray, removes the `LangharTallyBackup` logon entry, and asks whether to
delete settings, logs and sync state.

## Build from source

Requirements: Python 3.9+; Inno Setup 6 (`ISCC.exe`) to compile the installer
on Windows.

```bash
python3 tools/build.py              # rebuild Tally-Backup.ps1 from src/
python3 tools/build.py --check      # verify Tally-Backup.ps1 matches src/
python3 tools/build-installer.py    # build dist/Tally-Backup-Setup-<version>.exe
python3 tools/build-installer.py --tag v1.2.3   # build for a release tag
python3 tools/build-installer.py --check   # validate installer inputs
```

Release builds take the version from the `--tag` argument (for example
`v1.2.3`), stamp it into the built `Tally-Backup.ps1`, and compile the installer
with the same version. Without `--tag`, local builds use the nearest reachable
`v<version>` git tag, falling back to `$script:AppVersion` in `src/00-entry.ps1`
when no tags exist. The GitHub Actions workflow
`.github/workflows/build-installer.yml` passes the pushed `v*` tag to the build,
uploads the installer as an artifact, and attaches it to the GitHub release.

### Code signing (optional)

Unsigned installers and PowerShell scripts can be quarantined by Windows
Defender or SmartScreen as false positives. To sign release builds, add these
repository secrets (Settings -> Secrets and variables -> Actions):

- `WINDOWS_CODE_SIGN_PFX_BASE64` - base64 of a code-signing `.pfx` certificate
- `WINDOWS_CODE_SIGN_PFX_PASSWORD` - its password

When both are present, the workflow signs `Tally-Backup.ps1` before packaging
and signs the built installer with SHA-256 and a DigiCert timestamp.

## Tests

Pester tests for the helper functions in `Tally-Backup.ps1` (config, MD5 hash
cache, upload planning, worker-script dependencies and cloud log buffering).
The GitHub Actions workflow runs them on every installer build.

```powershell
Invoke-Pester -Path .\tests
```

## Layout

| Path | What it is |
| --- | --- |
| `src/` | Modular PowerShell sources; concatenated by `tools/build.py` into `Tally-Backup.ps1`. |
| `Tally-Backup.ps1` | Generated runtime script installed by the installer (tray app, sync engine and CLI). |
| `installer/Tally-Backup.iss` | Inno Setup 6 installer script (app files, shortcut, stop/restart tray, uninstaller). |
| `installer/sync-tally-backups.config.json` | Default config template installed only when no config exists. |
| `tools/build.py` | Builds/checks `Tally-Backup.ps1` from `src/`. |
| `tools/build-installer.py` | Validates inputs and builds the Windows installer with Inno Setup. |
| `tools/generate_brand_assets.py` | Regenerates the brand and tray icons in `assets/`. |
| `assets/` | Runtime icons and fonts (see `assets/README.md`). |
| `tests/` | Pester tests. |
