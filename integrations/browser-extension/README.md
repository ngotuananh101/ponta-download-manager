# Browser extension

Send a download from the browser to the PDM engine: right-click a
link (or an image, video, audio) and choose **Download with PDM**.
The extension forwards the URL to the native host, which creates
the download in the running engine over IPC.

## Release setup (Linux and Windows)

Release bundles include `bin/pdm-native-host[.exe]` and the unpacked
`extension/` folder. Start PDM once under your own desktop account: it
registers `com.ponta.pdm` for detected browser installations. Native host
registration needs no terminal commands or extension-id copying, and is
retried on every app launch for newly installed browsers or a moved app.

- **Linux Chromium browsers:** enable **Developer mode** in the browser once.
  PDM can then add the unpacked extension to existing profiles while the
  browser is closed. If it is running, quit it fully and choose
  **Menu → Browser integration → Check again**, then reopen it.
  PDM never enables Developer mode or re-enables an extension you or the
  browser disabled. This uses Chromium's profile format, not a stable browser
  installation API; browser updates or enterprise policies may require
  **Load unpacked**. AppImages stage the host and extension under
  `$XDG_DATA_HOME/pdm/browser-integration/` (default
  `~/.local/share/pdm/browser-integration/`) so paths survive the mount closing.
- **Windows Chromium browsers:** open `chrome://extensions` (or
  `edge://extensions`), enable **Developer mode**, choose **Load unpacked**,
  and select `extension/` next to `pdm.exe`. This browser-controlled step
  remains manual; PDM does not tamper with authenticated browser preferences
  or force enterprise policies on a personal browser.
- **Firefox:** the native host is registered, but a permanent extension
  installation needs a Mozilla-signed add-on. No signed release is published
  yet. Temporary loading via `about:debugging` is for development only.

Check **Menu → Browser integration** for status and retry instructions.
Standard browser profile locations are detected; custom `--user-data-dir`,
Snap/Flatpak browser sandboxes and policy-managed installations are not
supported automatically.

## Build the extension

Use Node.js 24.15+ (on the Node 24 LTS line). From the repository root:

```sh
cd integrations/browser-extension
npm ci --ignore-scripts --no-audit --no-fund
npm test
npm run build
```

The build generates `integrations/browser-extension/dist/`. In Chromium,
select this directory with **Load unpacked**. After rebuilding, click
**Reload** on the extension card. For a temporary Firefox install, select
`dist/manifest.json` in `about:debugging`. Do not load the raw `extension/`
source directory. The popup and Settings use bundled Vue without a server.

## Source checkout setup (Linux)

1. Build the extension as above. From the repository root, run `flutter pub get`
   and `bash tools/build_native_host.sh linux`, then build the app with
   `flutter build linux --release` from `apps/desktop`.
2. Start the release bundle to use automatic registration and setup above.
   Debug builds do not register a native host pointing at a disposable build.
3. For development with `flutter run`, load
   `integrations/browser-extension/dist/` through **Load unpacked**,
   then run `bash integrations/browser-extension/install.sh` to compile
   the host to `~/.local/bin/pdm-native-host` and register detected browsers.
   Alternatively, use `install.sh --host /absolute/path/to/pdm-native-host`
   to register an existing executable. The pinned Chrome id is
   `hiojpajnfchdajfiegibmklalpgndono`; Firefox's id is `pdm@ponta.dev`.
4. Right-click a link → **Download with PDM**. A notification confirms
   the download was added or reports the error.

## Behaviour

- **Settings** opens or focuses a separate browser tab with the **Intercept
  downloads** and **Detect stream playlists** switches and the **Excluded sites**
  list. That page does not scan the active tab for media or run a probe.
- Download interception is on by default: every
  http(s) browser download is paused and handed to PDM; the browser's
  own download is cancelled only once PDM accepts it. If PDM rejects
  it, disconnects, or does not answer within a minute, the paused
  download is resumed and the browser keeps it. `blob:` and `data:`
  downloads stay in the browser.
- **Excluded sites** keeps automatic interception off for chosen sites: their
  downloads stay in the browser. Enter a domain or an http(s) URL; it is saved
  as a lowercase hostname (port and path dropped) and survives restarts. A
  rule matches that hostname and its subdomains (`example.com` matches
  `files.example.com` but not `badexample.com`). A download is excluded when
  its URL, its redirected final URL, or its referrer (the page it came from,
  when the browser reports one) matches. Adding a rule also releases a
  download PDM has not accepted yet. Exclusions affect automatic interception
  only: **Download with PDM**, the popup's Download buttons, yt-dlp formats,
  and stream playlist detection are unchanged.
- Edit the same list in **Settings > Browser integration > Excluded sites**
  on desktop. **Save** commits the draft; **Cancel** discards it. The list
  lives in desktop `settings.json` and is included in settings export/import.
  The extension always checks its local copy without waiting for PDM. On first
  successful sync it merges existing browser rules with the desktop list.
  Later syncs send only pending additions and removals by hostname. When PDM
  is offline, changes apply locally and **Desktop sync pending** remains
  visible in Settings. Sync retries on browser startup, extension install or
  update, opening the popup, edits and subsequent successful PDM connections.
  Desktop edits reach the browser on the next sync, not via polling.
  **Sync alone never launches PDM.** Upgrade both desktop and native host for
  sync and playlist quality selection; older versions keep local rules usable.
- The popup lists the video/audio the content script found on the
  active tab (including `.m3u8`/`.mpd` streams); each row has a
  Download button that reports PDM's answer (Sent, or Failed with the
  reason) instead of assuming the download started. Ordinary HTML5 videos
  show a resolution when the player reports intrinsic dimensions for the
  active source or an alternative source has an explicit quality label or
  size. Metadata changes refresh the list. Unknown resolutions stay blank;
  no media file is fetched for inspection. Audio has no video quality label.
- **Detect stream playlists** is on by default. It lists HLS and DASH
  candidates observed after navigation in the top-level document, even if the
  player's source is a `blob:` URL. On installation or upgrade the browser may
  ask you to approve the extension's required `webRequest` and `webNavigation`
  permissions. Reload an already open tab to start detecting playlists. Turn
  the switch off in Settings to stop capture and discard candidates. The
  setting is saved across restarts. Capture does not inspect response bodies,
  collect credentials, or modify browser requests. Candidates are tab-scoped
  and expire after 10 minutes.
- **Auto** lets yt-dlp choose the best available quality. The popup checks
  up to two detected HLS/DASH playlists automatically; focus another quality
  control to check it on demand. Choose a listed resolution before clicking
  **Download**. The chosen height survives pause, retry and desktop restart.
  Probes use the captured playlist directly, without browser cookies or
  referrer. If probing fails or no height is known, **Download** still works
  in Auto mode. **Not confirmed** means check PDM before trying again.
- Click **Download** on a detected HLS or DASH candidate to send it to PDM
  for download via yt-dlp. This requires an up-to-date PDM and native host.
  The action sends no browser credentials; a candidate may not be independently
  downloadable. The popup uses the matching video element's title, the active
  tab title, or a descriptive playlist basename, in that order. PDM uses that
  title for the download, removes unsafe filename characters, and keeps the
  extension of the media yt-dlp produces. If no usable title is found, the row
  keeps its generic label and the file starts with `stream`. **Sent** means the
  engine accepted a job, not that the transfer finished.
- Opening the popup also probes the active tab with yt-dlp: if the
  site is supported, the popup lists the video's formats (resolution,
  size, video-only/audio-only markers) and the chosen one downloads
  through yt-dlp. The probe runs only when the popup opens, never on
  page load.
- For downloads and media probes the desktop app is auto-launched when needed: the native host
  starts it and waits up to 15 s for the IPC endpoint. Only when it
  cannot be started does the extension report "Engine is not running".

## Isolated playlist verification

Run the opt-in smoke test in a disposable container with the locked Dart
workspace, the packaged yt-dlp and FFmpeg, and a private network without
published ports. From `apps/engine` inside that container:

```sh
PDM_NETWORK_PLAYLIST_SMOKE=1 \
PDM_TEST_YT_DLP=/test-tools/yt-dlp \
PDM_TEST_FFMPEG=/test-tools/ffmpeg \
dart test --reporter expanded test/network_playlist_smoke_test.dart
```

The test generates its own short, unencrypted media and serves it on an
isolated loopback socket. To verify the browser handoff separately, check
playlist detection, a single accepted click, and a playable output in
disposable Chromium and Firefox profiles. Do not install the extension or
native host into a real profile for this check.

## Known limitations

- Network detection covers successful HTTP(S) GET responses attributable to
  the top-level document after navigation. If you enable capture again in
  Settings, reload the media tab to begin observing the current page.
- Network detection does not replace `blob:` links, inspect private tabs or
  iframes, or bypass DRM or access controls.

- On the existing browser download and page-probe paths, the extension sends the cookies the browser would send for the URL plus the page referrer, so login-walled links can work. The separate network playlist action does not send either. They live in memory only: after an app restart they are gone, and a login-walled download must be re-added from the browser. Cookies and the referrer are also passed to yt-dlp for the probe and the download (via a temporary Netscape-format file that is deleted right after use), so login-walled pages probe as supported. For ordinary page probes the chosen format id is in-memory only too: after a restart, a resumed yt-dlp download falls back to yt-dlp's default format. Other request headers are still not sent.
- The file name comes from the URL (or the link target); a server
  `Content-Disposition` filename does not rename the file, because
  the destination is fixed before the engine probes the URL.
