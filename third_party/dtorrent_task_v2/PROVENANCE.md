# Vendored dependency provenance

## Upstream

- Package: `dtorrent_task_v2`
- Version: `0.6.0`
- Publisher source: https://pub.dev/packages/dtorrent_task_v2/versions/0.6.0
- Repository: https://github.com/atlet99/dtorrent_task_v2
- Archive: `dtorrent_task_v2-0.6.0.tar.gz`
- Archive SHA-256: `1094f34bd3f1c81e703dd3c4086048ec119fa459cfd306d54b6a40d706ed09e1`
- License: BSD-3-Clause; the upstream `LICENSE` file is preserved unchanged in this directory.

Only the package runtime (`lib/`), `pubspec.yaml`, and `LICENSE` were copied from the verified archive. Upstream examples, tests, binaries, Makefile, and README were not vendored.

## Local modifications

The vendored package is not a pristine copy. PDM maintains the following source changes:

- `pubspec.yaml`: remove `dart_ipify` and replace `events_emitter2` (which logs to the root logger during disposal) with a quiet internal stream-based emitter in `lib/src/events.dart`.
- `lib/src/peer/swarm/peers_manager.dart`: remove startup public-IP discovery through Ipify.
- `lib/src/network_policy.dart`: add the PDM network authorization interface for resolved peer, tracker, DHT, and redirect endpoints.
- `lib/dtorrent_task_v2.dart`: export the network policy interface and managed piece transport to the PDM engine.
- `lib/src/managed_piece_transfer.dart`: use outbound policy-authorized TCP peers and explicit trackers or injected read-only DHT. Do not start the upstream torrent task, listener, upload, PEX, web seeds, or LAN/router discovery. Request missing selected pieces only, with one peer and one piece in flight and at most 16 outstanding 16 KiB block requests.
- `lib/src/metadata/metadata_downloader.dart`: replace the broad upstream metadata session with a one-shot managed BEP 9 metadata exchange. It uses only magnet-supplied trackers or an injected read-only DHT session, enforces endpoint policy and metadata limits, and drains peers, trackers, DHT work, timers, and connection attempts during cancellation or timeout.
- `lib/src/peer/extensions/extended_processor.dart`: correct BEP 10 extension identifier ownership. Remote extension IDs identify outgoing messages; local IDs identify incoming messages. The upstream map could incorrectly treat a remote ID as a local handler ID.
- `lib/src/peer/protocol/peer.dart`: wait for the complete inbound handshake before parsing length-prefixed frames. Make the initial extended handshake synchronous with the pinned package version, and accept extension frames only when both sides enable them. Fence callbacks and late socket results after disposal, destroy TCP sockets, and await event teardown.
- `lib/src/standalone/dht/standalone_dht.dart`: add injectable endpoint policy, bootstrap-node injection, send/resolve checks, and stop fencing. Encode binary KRPC fields as bencoded byte strings, decode them losslessly, and accept replies only for the pending transaction and endpoint.
- `lib/src/standalone/dtorrent_tracker/tracker/http_tracker_base.dart`: add policy-gated direct HTTP/HTTPS tracker access, pinned resolved addresses, same-origin redirect validation, response size and timeout limits, and connection/request drain on close.
- `lib/src/standalone/dtorrent_tracker/tracker/http_tracker.dart`: percent-encode a space byte in a binary info hash as `%20`, not `+`, for trackers that decode URI components without HTML form semantics.
- `lib/src/standalone/dtorrent_tracker/tracker/udp_tracker.dart` and `udp_tracker_base.dart`: add policy resolution and send checks, transaction/response validation support, timeouts, and close fencing for UDP tracker access.
- Across the remaining vendored Dart libraries, loggers were changed from root-attached `Logger(...)` constructors to `Logger.detached(...)` so vendored logs do not enter PDM's root logging tree. These mechanical changes do not alter protocol behavior.

PDM's engine adapter uses the validated v1 layout for all file offsets, including hybrid torrents, and holds at most one 16 MiB piece in its transfer buffer. It flushes verified selected ranges and any skipped boundary bytes to an engine-owned workspace. On reopen it hashes the on-disk ranges again rather than trusting a mutable resume map. Padding is virtual zero data. No transport method publishes to the user's destination.

## Independent protocol fixture

The verification peer is the Debian `python3-libtorrent` package version `2.0.8-1+b1`, asserting libtorrent `2.0.8.0`. The fixture image is pinned by the Debian bookworm-slim manifest digest in `tools/torrent_fixture/Dockerfile`. It runs only on a temporary Docker internal network with no published host ports, no host Docker socket, no real profile data, and no public swarm.

`bash tools/torrent_fixture/run.sh all` covers exact `btih` metadata, HTTP/HTTPS/UDP tracker and synthetic DHT lookup, HTTPS trust and same-origin redirects, metadata size and cancellation, subset requests, fresh-process checkpoint recovery, corrupted/missing data, private v1 and padding, payload handshake teardown, and a libtorrent-generated hybrid downloaded using its v1 hash and pieces. It does not establish v2-only support, public DHT reachability, Windows staging safety, or final publication.
