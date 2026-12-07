# SAPHIR local-cache deployment

For repeated deployments from a downloaded GitHub ZIP, use the [standalone Desktop deploy script](DESKTOP-DEPLOYMENT.md). Configure the shared paths once; it builds locally and invokes the existing full-release packager against the stable distribution.

This deployment keeps only a small graphical launcher, `current.json`, and versioned release ZIPs on the shared network folder. Each employee automatically runs the application from `%LOCALAPPDATA%\SAPHIR\versions` while continuing to use the same shared data folder. The launcher itself is also copied to `%LOCALAPPDATA%\SAPHIR\launcher`, so its status window can still open when the deployment share is temporarily unavailable.

New releases use the single canonical application tree, `app/backend` and
`app/frontend`. The versioned runtime starts at
`app/backend/saphir-server.ps1`, with configuration in
`app/backend/saphir-config.psd1`. Launcher source files live under
`deploy/bootstrap` in the repository, although packaging still places them at
the root of `SAPHIR-Distribution` for employees.

## Preparing a new distribution

1. Choose a stable application parent folder, for example `\\server\department\Applications`.
2. Choose the existing shared SAPHIR data folder. A UNC path such as `\\server\department\SAPHIR-Data` is preferred, but a mapped network drive such as R:\SAPHIR-Data is also supported.
3. Open PowerShell in the root of the updated source-code repository on a Windows administrator/deployment workstation, then run:

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\package-app.ps1 `
  -OutputRoot "\\server\department\Applications" `
  -DataFolderPath "\\server\department\SAPHIR-Data" `
  -NoZip
```

This creates the stable employee folder:

```text
\\server\department\Applications\SAPHIR-Distribution
```

The only visible top-level installer is `Installer SAPHIR sur le Bureau.vbs`. Launcher internals and the icon live under `deployment/launcher`. The employee importer (`scripts/import-saphir-employees.ps1`) and compensation backfill are under `scripts`, with guides under `tools`. A hidden root compatibility installer and version marker preserve older launchers' automatic updates. Obsolete root launch/stop files are moved to `deployment/legacy-bootstrap` during publication, not deleted. Previously published benchmark tools are moved to the sibling `SAPHIR-Retired-Tools` folder; existing release ZIPs are unchanged. Employees use `SAPHIR-Distribution`, not the source-code repository. It contains no production data or tests.

If your department only exposes a mapped R: drive, use the equivalent command:

    powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\package-app.ps1 -OutputRoot "R:\Applications" -DataFolderPath "R:\SAPHIR-Data" -NoZip

The publisher first tries to resolve R: to its underlying UNC provider path. If Windows cannot reveal that path but confirms that R: is a network drive, the release keeps the R:\... path and prints a warning. In that fallback case, every employee must have the same R: mapping available when launching SAPHIR.

Use simple folder permissions:

- `SAPHIR-Distribution`: employees receive **Read & execute** only; the person who publishes releases receives **Modify**.
- Existing SAPHIR data folder: employees keep their current **Modify** access under the per-user backend design.

These permissions do not add runtime encryption or expensive security checks. They mainly prevent accidental deletion or replacement of the launcher and release files.

## First shortcut installation

`SAPHIR-Distribution` is a stable folder. When moving to a different network path, ask employees to run `Installer SAPHIR sur le Bureau.vbs` once. This installs a zero-admin launcher under `%LOCALAPPDATA%\SAPHIR\launcher`, creates the **SAPHIR** Desktop shortcut and opens the launcher automatically. Later updates at the same distribution path remain automatic, including this layout change. The hidden `Install SAPHIR Shortcut.vbs` bridge supports older installed hosts; do not remove it.

The launcher uses Windows Script Host, Windows PowerShell 5.1 and WPF already included with supported Windows workstations. It does not require PowerShell 7, .NET SDK, an Internet download, a package manager or administrator rights.

Full application releases also carry an automatic launcher-update worker and a publisher-owned `scripts/launcher-origin.json`. After the application passes readiness, its new local `launch-app.ps1` starts this worker in the background. This upgrades older launchers too: employees do not need to return to the source folder or rerun the installer for ordinary updates. The worker compares fingerprints and uses the existing immutable-bundle installer and update lock. It does not restart SAPHIR or reset a failed application release. The new launcher appearance is used on the next launcher opening. Failures leave the app usable and are recorded in `%LOCALAPPDATA%\SAPHIR\runtime\logs\launcher-update.log`; a later app start retries. Publish a full release at the stable distribution path to deliver this hook, not just BootstrapOnly.

SAPHIR deliberately does not delete the previous local cache during this cutover, so a pilot can still be rolled back safely. That inactive cache consumes disk space only; it does not run and does not slow SAPHIR. It can be removed later through your normal managed workstation cleanup after the rollout is confirmed.

## Required two-step transition from an existing deployment

Do not publish the first canonical release directly over a distribution whose
employees still have an older locally installed launcher. The transition is
intentionally split so every workstation learns both application layouts before
`current.json` points to the canonical one.

### Step 1 — publish only the bootstrap

From the updated repository, run:

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\package-app.ps1 `
  -OutputRoot "\\server\department\Applications" `
  -BootstrapOnly
```

This updates only the stable launcher, installer, icon and launcher-side
PowerShell libraries in `SAPHIR-Distribution`. It does not publish an
application release, does not update `current.json`, does not touch DATA, and
cannot modify launchers that are already installed in another user's AppData.

Ask every employee to open `SAPHIR-Distribution` and run
`Installer SAPHIR sur le Bureau.vbs` again. Confirm on a pilot workstation that the
success message shows a new launcher bundle identifier, close any launcher
window that was already open, then reopen SAPHIR from the refreshed Desktop
shortcut. The installer refreshes `%LOCALAPPDATA%\SAPHIR\launcher` and safely
unlocks a release that the former launcher rejected before it understood the
canonical layout. That release is retried through **Update and start** or
**Update and restart**.
This is the last manual reinstall required for workstations that still use the
old shortcut target. Once the stable host is installed, future bootstrap
changes are detected through `launcher-version.txt` and installed in a hidden
background check after the launcher window has opened.

If the canonical release was accidentally published before this step, it does
not need to be copied manually or assigned another identifier: publish the
fixed bootstrap, rerun the installer, close the old launcher window, and use
**Update and start**, **Update and restart** or **Repair** once. **Open**
and **Refresh** do not install releases.

### Step 2 — publish the first canonical release

Only after the shortcut reinstall has been confirmed, publish normally:

```powershell
powershell -NoProfile -ExecutionPolicy RemoteSigned -File .\scripts\package-app.ps1 `
  -OutputRoot "\\server\department\Applications" `
  -DataFolderPath "\\server\department\SAPHIR-Data" `
  -NoZip
```

Then stop and start SAPHIR on the pilot workstation. Confirm that its new cache
contains `app/backend/saphir-server.ps1` and `app/frontend/index.html`, and run
the shared-DATA checks below before wider rollout.

### Legacy rollback compatibility

The updated launcher recognizes both the canonical layout and the historical
`apps/admin` layout. This exception exists only so an already cached previous
release can be used for automatic rollback; it is not a supported source layout
for new development or packaging. Keep the previous release ZIP and local cache
throughout the pilot. Do not remove them merely because the canonical release
started once.

## Publishing an update

After the two-step transition has been completed once, ordinary updates require
only the normal packaging command. The publisher:

1. creates a new immutable runtime ZIP;
2. computes its SHA-256 checksum;
3. copies the complete ZIP into `deployment\releases`;
4. updates `deployment\current.json` last.

Employees see **Update and start** while SAPHIR is stopped or **Update and restart** while it is running. Both actions use the versioned cache, checksum validation and automatic rollback workflow. **Repair** force-downloads and validates the currently published release again, without deleting or replacing DATA. Merely choosing **Open SAPHIR** leaves the healthy backend untouched. The previous local version remains available for automatic rollback if the new version cannot start.

## Recommended rollout and rollback

For the first deployment and important updates, publish first to a separate pilot parent folder and give that shortcut to one or two employees. After they confirm that sign-in, loading, saving and stopping work from the real Windows shared-drive environment, run the normal production publish command above.

If the first canonical production release cannot start, the updated launcher can
fall back to the previous cached release even when that release uses the legacy
layout. Keep the updated bootstrap in place and publish a corrected canonical
release under a new release ID. Do not republish an old bootstrap, edit
`current.json` by hand or delete the previous cache during the incident. A
first-time user who has no previous local release needs the corrected canonical
release to be published.

## Initial validation

Before giving the shortcut to everyone:

1. Test from an ordinary employee account, not an administrator account.
2. Test from the actual UNC network folder or mapped R: drive used by employees.
3. Run `Installer SAPHIR sur le Bureau.vbs` and confirm that a **SAPHIR** shortcut with the blue logo appears on the Desktop.
4. Confirm that the launcher opens automatically without a console window and displays separate **Application** and **Shared data** states.
5. Confirm that the launcher and icon were copied under `%LOCALAPPDATA%\SAPHIR\launcher` and `%LOCALAPPDATA%\SAPHIR\assets`.
6. With SAPHIR stopped, choose **Update and start** on a first installation (or **Start SAPHIR** when no update is pending) and confirm that `%LOCALAPPDATA%\SAPHIR\versions\<release>` is created.
7. Confirm that the cached release has no `data` folder and that **Open SAPHIR** opens the browser without changing the backend PID.
8. Confirm that **Stop** removes the managed backend PID and changes the launcher to the offline state.
9. Publish one test update, choose **Update and start** or **Update and restart**, and confirm that the backend starts on the new cached version.
10. Publish a bootstrap-only change, open the Desktop shortcut, close the launcher, then open it again and confirm that `%LOCALAPPDATA%\SAPHIR\launcher\current.txt` identifies a newer launcher bundle without rerunning the installer.
11. Disconnect only the deployment share after at least one successful installation. Confirm that the local launcher window still opens and reports the unavailable resource without freezing.
12. Verify that an unrelated process occupying port 8081 is reported as a conflict and is never terminated by the launcher.

This Windows pilot is mandatory: automated tests on another operating system cannot verify your organization’s SMB, antivirus, AppLocker, shortcut and PowerShell 5.1 policies.

## Development-only local packaging

For local tests outside Windows/shared storage, explicitly add `-AllowLocalDataPath`. Never use that switch for the employee distribution.
