# System logging

Enable **Settings → System → Enable system logging**, then select **Save**.
The preference is opt-in, persists across restarts, and takes effect without
restarting PDM. Cancel or Back discards the draft. Turning logging off stops
new records but retains existing files.

The System section displays the current `system.log` path and provides
**Copy log path**. Files live beside the settings file, in its `logs` directory:

- Windows: `%LOCALAPPDATA%\pdm\logs\system.log`
- Linux: `$XDG_DATA_HOME/pdm/logs/system.log`, or
  `~/.local/share/pdm/logs/system.log` when `XDG_DATA_HOME` is unset.

Logs rotate at 2 MiB, retaining the current file and three numbered backups.
Each record and the pending write queue are bounded. File write failures disable
logging for the current session rather than failing downloads or changing the
saved preference. The System section reports the error. Select **Save** again
or restart PDM to retry. Logging covers application/engine log records in the
desktop process, not arbitrary operating-system logs or the separate native-host
process.

## Diagnose a download that saves HTML

1. Enable logging and save the setting before reproducing the problem.
2. Retry the affected download once.
3. Open the displayed log path. Include numbered backups if the log rotated.
4. Locate `Download <id> starting`, the HTTP responses, and the terminal result.

HTTP diagnostics include method, response status, final URL, redirect count,
content type, declared length, and range metadata. They indicate whether cookie
and referrer headers were supplied without recording their values. A GET that
returns `text/html` or `application/xhtml+xml` emits a warning: a successful HTTP
status does not prove that the intended binary file was served.

PDM's HTTP client follows standard HTTP redirects. A `200 text/html` landing,
login, or challenge page is not an HTTP redirect. JavaScript or meta-refresh
navigation is not executed by the download transport. This logging change does
not reject legitimate HTML downloads or change redirect/download behavior.

## Browser download handoff

The browser extension sends metadata to PDM, preserving the browser-suggested
filename when available. It cancels the browser transfer only after PDM
acknowledges the request. It does not transfer the browser's response body or
connection.

The current interception path sends `DownloadItem.url`, not `DownloadItem.finalUrl`.
Cookies are collected for that original URL, and the referrer is forwarded when
available. The native host preserves the suggested destination name. The engine
then makes new HEAD/GET requests; the probe's resolved URL is recorded, but stream
requests still start from the submitted URL and follow redirects again.

Consequently, a correct filename does not establish that PDM received the same
representation as the browser. An expired or one-time URL, a session-dependent
redirect, or a different response to HEAD/Range can change the representation.
These are diagnostic hypotheses, not proof of a particular host's behavior.

The current HTTP transport has no download-scoped cookie jar: cookies newly set
by a response are not automatically applied to subsequent requests. Browser
cookies supplied at creation are forwarded, subject to `dart:io` redirect rules;
sensitive headers such as Cookie are not copied across different origins. Do not
work around this by forwarding one host's cookies to unrelated hosts.

### Verified behavior in an isolated fixture

A temporary no-network Docker fixture exercised the real `HttpTransport`,
`DownloadScheduler`, and `FileChunkSink`, without publishing a host port:

| Response flow | Result |
| --- | --- |
| Standard 302 redirect to a binary response | Correct binary file, completed |
| 200 HTML response with destination `archive.zip` | HTML saved as `archive.zip`, completed |
| Direct binary endpoint instead of the HTML landing endpoint | Correct binary file, completed |
| Redirect sets a required cookie; destination returns HTML without it | HTML saved, completed |
| Required cookie supplied when creating the download | Correct binary file, completed |

The task checks byte counts when the total is known, and the scheduler reports
completion after the partial file is renamed. Neither check proves that the
payload is the intended file: the declared length can be the length of the HTML
page itself. This fixture confirms the general failure mechanism, not a live
file-host session.

For a live incident, correlate the HEAD and GET response metadata with the HTML
warning and terminal result. A homepage fetch alone cannot establish the download
redirect chain or session requirements. Avoid sharing raw Cookie headers, signed
URLs, or entire HTML responses without reviewing them for private data.

## Privacy

Logs stay local; PDM does not upload them. URL user information, query values,
and fragments are removed, and sensitive header lines are redacted. Response
bodies and raw request headers are not logged. Hostnames, URL paths, local paths,
and error details may still identify private resources. Review files before
sharing them.
