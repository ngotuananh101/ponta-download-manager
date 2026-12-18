# Ponta Download Manager (pdm)

Desktop download manager inspired by IDM. Windows and Linux, Flutter UI,
Dart download engine, SQLite persistence. Engine-first, UI-independent.

Architecture: `docs/architecture.md`. UI architecture follows
[ssoad/flutter_riverpod_clean_architecture](https://github.com/ssoad/flutter_riverpod_clean_architecture)
(Riverpod 3.x, clean architecture, fpdart).

## Layout

```text
apps/desktop/          Flutter desktop app (Windows, Linux)
apps/engine/           Standalone Dart engine (CLI only: the download subcommand)
packages/download_api/ Public engine API: models, commands, events
packages/download_*/   Engine packages (see docs/architecture.md §14, §21)
integrations/          Browser extension + native host
tools/                 fetch_external_tools.sh (ffmpeg + yt-dlp + quickjs, not committed)
docs/                  architecture.md, plans
```

The engine runs in-process in the desktop app (`PdmEngine`); the app
also hosts the IPC server the browser extension talks to. The engine
CLI (`apps/engine/bin/engine.dart`) only offers the `download`
subcommand for headless use; there is no engine daemon.

## Prerequisites

Flutter SDK 3.47+ / Dart SDK 3.13+ (verified: Flutter 3.50.0, Dart 3.14.0).
Linux desktop toolchain for `flutter run -d linux` / `flutter build linux`.
Bundled tools: run `tools/fetch_external_tools.sh` once before building —
ffmpeg, yt-dlp and quickjs are fetched into `apps/desktop/bundle/bin/` and
are not committed (see `tools/THIRD_PARTY.md`). Also run
`bash tools/build_native_host.sh linux` (or `windows` on Windows) before a
release build to ship the native messaging host.

Release builds also need the browser extension bundle. Use Node.js 24.15+
(on the Node 24 LTS line) and run from the repository root:

```sh
cd integrations/browser-extension
npm ci --ignore-scripts --no-audit --no-fund
npm run build
```

This generates `integrations/browser-extension/dist/` for **Load unpacked**
and desktop packaging. Desktop debug builds can omit it. The release workflow
prepares the bundled tools, native host, and extension automatically.

## Commands

```sh
flutter pub get                                   # from the repo root
flutter analyze                                   # from the repo root
flutter test                                      # from apps/desktop
dart test                                         # per package: apps/engine, packages/<name>
flutter run -d linux                              # from apps/desktop
dart run apps/engine/bin/engine.dart --help       # engine CLI, from the repo root
```

Freezed/json_serializable codegen, when a model changes (in
`packages/download_api` or `apps/desktop`):

```sh
dart run build_runner build --delete-conflicting-outputs
```

## Release

Releases are built by GitHub Actions (`.github/workflows/release.yml`).
Pushing a tag `v*` runs the tests, builds all 7 artifacts and creates a
GitHub Release; a manual run (`workflow_dispatch`) builds the same
artifacts without creating a release.

### Build provenance

**Menu → About** shows project/developer information and two build fields:
**Commit** and **Build time**. CI embeds the full Git commit SHA and the UTC
start time of the Flutter release build into the binary.

For a local release with the same metadata, put Flutter and Git on `PATH`,
prepare the bundled tools, native host, and extension as described above,
then run from the repository root (use the target matching your build host):

```sh
python3 tools/build_desktop.py linux
# On Windows:
python tools/build_desktop.py windows
```

The wrapper can also be invoked by absolute path from another directory.
Modified tracked files and non-ignored untracked files add ` (dirty)` to the
commit value; ignored build outputs (such as `build/` and `dist/`) do not.
This identifies the base commit without claiming that local modifications
came from it. Metadata is captured at build time, not at app
startup, and no Git checkout or network access is needed to display it.

`flutter run` (debug mode) shows **Development mode** in both build fields,
even when Dart defines are supplied. A direct `flutter build ... --release`
without the wrapper shows **Unavailable** for unstamped fields rather than
inventing build metadata.

```sh
# 1. Bump the version in apps/desktop/pubspec.yaml (e.g. 0.1.0+1 -> 0.2.0+1)
#    and keep kAppVersion in apps/desktop/lib/app/app_info.dart in sync.
# 2. Commit and push, then tag:
git tag v0.2.0
git push origin v0.2.0
```

Artifacts (all for x64):

| File | Platform |
|---|---|
| `pdm-<version>-windows-x64-setup.exe` | Windows installer (Inno Setup) |
| `pdm-<version>-windows-x64.msi` | Windows installer (WiX) |
| `pdm-<version>-windows-x64-portable.zip` | Windows portable |
| `pdm-<version>-linux-x64.deb` | Debian/Ubuntu |
| `pdm-<version>-linux-x64.rpm` | Fedora/RHEL |
| `pdm-<version>-linux-x64.AppImage` | Linux portable |
| `pdm-<version>-linux-x64-portable.tar.gz` | Linux portable |

The installers are unsigned (no code signing certificate yet): Windows
shows a SmartScreen warning on first run.

## Settings

Open **Menu → Settings** to edit download and system preferences. The screen
lists its sections on the left (**Downloads**, **System**, **Browser
integration**, **External tools**) and shows the selected section on the right.
Preference changes are saved only with **Save**; **Cancel** or **Back** discards
the draft. External-tool install/remove actions take effect immediately.

- **Download folder:** defaults to the OS Downloads folder; use **Browse** for
  a custom absolute path or **Use system Downloads folder** to restore it.
- **Concurrent downloads:** 1–32, default 3. Changes apply without restarting
  the engine; lowering the limit does not interrupt running downloads.
- **Connections per download:** 1–32, default 8. New downloads use the new
  value; existing/queued downloads keep their saved connection count.
- **File conflicts:** ask every time, rename automatically, or overwrite.
- **When deleting a download:** ask every time (default), remove the row only,
  or delete the finished file from disk too. "Ask every time" applies to a whole
  selection as well: one answer covers every download in it.
- **Launch at system startup:** current-user registration (Linux XDG autostart
  or Windows Run key). Enabling requires a packaged release. AppImages register
  the persistent AppImage path, not the temporary mount. Moving a portable
  installation requires disabling and re-enabling this preference.
- **When minimizing or closing:** hide to the tray (default) or gracefully quit
  the application. Explicit **Quit** always exits.
- **Initial window state:** normal (default) or minimized to tray. `--minimized`
  also requests tray startup. If tray initialization fails, startup remains
  visible, minimize uses the taskbar, and close quits.
- **Browser integration:** the same status list as the Browser integration
  section — native host registration and the extension state per browser
  profile — with **Check again** to re-run the install after closing a browser.
  See [Browser integration](#browser-integration) for platform limits.

- **External tools:** every desktop launch checks GitHub release metadata for
  ffmpeg, yt-dlp and quickjs without blocking the window or downloading binaries.
  A yellow dot beside **Settings** in the menu and **External tools** in the
  sidebar indicates a confirmed newer version. **Check now** retries a check.
  Each tool has its own card: **Update** verifies SHA-256 and installs only that
  tool; **Remove downloaded version** removes only its downloaded copy.
  Install/remove is unavailable during external downloads, probes or maintenance.
  New tools apply to the next probe/download or thumbnail extraction, without a
  restart. Removing a downloaded version returns to bundled/PATH tools; it never
  modifies the bundle. Updates live in `%LOCALAPPDATA%\\pdm\\bin` on Windows or
  `$XDG_DATA_HOME/pdm/bin` (default `~/.local/share/pdm/bin`) on Linux. Runtime
  updates support x64 Linux and Windows only. Unknown/missing local versions do
  not produce update offers; check errors are shown in the section, not as dots.

Preferences share the existing app-data `settings.json` with recent save
folders. Existing files remain compatible. **Export settings** includes these
preferences; **Import settings** validates and applies them through the same
save path, reporting disk or startup-registration failures. Ordinary app startup
never rewrites autostart registration. Snail mode remains session-only.

## Browser integration

Release bundles ship the extension and native messaging host. On first
launch PDM registers the host for the current user's detected browsers;
no `install.sh` or extension-id copying is needed. On Linux it can also
add the unpacked extension while a Chromium browser is closed, provided the
user has already enabled Developer mode. PDM never enables Developer mode
or re-enables a disabled extension. If the browser is running, quit it and
choose **Menu → Settings → Browser integration → Check again**. This
profile-based setup is best-effort; **Load unpacked** may still be needed.
Windows still requires enabling Developer mode and **Load unpacked** once;
Firefox requires a signed add-on (not yet published). PDM does not bypass
browser authentication or install force policies. See
[`integrations/browser-extension/README.md`](integrations/browser-extension/README.md)
for platform limits and development setup.

## BitTorrent

Torrent downloads are currently enabled on Linux x64 desktop only. PDM
accepts `btih` magnet links and local v1 `.torrent` files. Hybrid torrents
work through their v1 metadata and hashes; v2-only torrents are not supported.

- Paste a magnet in **Add download**, or choose **Open .torrent** to inspect a
  local file without network access. In the extension, choose a detected link
  under **Torrent links**, or use PDM's link context menu on a magnet. This
  brings back PDM's own window and opens a prompt; detection does not launch a
  download.
- **Get file list** authorizes magnet metadata lookup. Trackers and peers can
  see your IP address. Magnets without trackers may use read-only public DHT.
  If that lookup finds private metadata, use the original `.torrent` file.
  No browser credentials or referrer are passed along.
- Choose files and a destination, then click **Start download**. PDM verifies
  pieces before publishing selected files and never replaces an existing
  destination. Interrupted jobs can resume after restart; paused jobs remain
  paused. Removing a completed torrent from the list keeps its output.

PDM uses one torrent transfer slot and one outbound TCP peer at a time. It
neither uploads payload nor seeds after completion, and Snail Mode does not
cap torrent traffic. Some swarms are not reachable with these limits. See
[BitTorrent architecture](docs/architecture.md#121-bittorrent-offers) for
network and staging details.

## Notes

- The app id is `com.ponta.pdm`, matching the installed `.desktop` file
  (`StartupWMClass`) and the native messaging host. It is also what makes a
  second launch a remote activation of the running instance (Linux: GApplication
  unique mode; Windows: a named mutex) instead of a second app over the same
  download database.
- Generated files (`*.freezed.dart`, `*.g.dart`) are committed.
