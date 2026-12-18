"""Seed generated v1 content and announce only on the isolated fixture network."""

import hashlib
import http.server
import socket
import socketserver
import ssl
import struct
import tempfile
import threading
import time
from pathlib import Path
from urllib.parse import unquote_to_bytes, urlsplit

import libtorrent as lt


TRACKER_PORT = 8080
TLS_TRACKER_PORT = 8443
PEER_PORT = 6881
DHT_PORT = 6882
UDP_TRACKER_PORT = 6883
OBSERVED_PEER_PORT = 6884
METADATA_CHECK_PEER_PORT = 6885
PIECE_SIZE = 16384
FILES = {
    b"first.bin": b"first" * 2001,
    b"middle.bin": b"middle" * 6201,
    b"last.bin": b"last" * 4001,
    b"empty.bin": b"",
}


def make_info(name=b"fixture", files=FILES, *, padding=False):
    entries = []
    contents = bytearray()
    for filename, data in files.items():
        if padding and (remainder := len(contents) % PIECE_SIZE):
            length = PIECE_SIZE - remainder
            entries.append({b"length": length, b"path": [b".pad", str(len(entries)).encode()],
                            b"attr": b"p"})
            contents.extend(bytes(length))
        entries.append({b"length": len(data), b"path": [filename]})
        contents.extend(data)
    return {
        b"name": name,
        b"piece length": PIECE_SIZE,
        b"pieces": b"".join(
            hashlib.sha1(contents[i:i + PIECE_SIZE]).digest()
            for i in range(0, len(contents), PIECE_SIZE)
        ),
        b"files": entries,
    }


def serve_synthetic_dht(server, info_hash, compact_peer, compact_node):
    """Answer only the fixture's find_node/get_peers KRPC queries."""
    while True:
        data, address = server.recvfrom(4096)
        try:
            message = lt.bdecode(data)
        except RuntimeError:
            continue
        if not isinstance(message, dict) or message.get(b"y") != b"q":
            continue
        query = message.get(b"q")
        transaction = message.get(b"t")
        arguments = message.get(b"a")
        if (not isinstance(transaction, bytes) or not transaction
                or not isinstance(arguments, dict)
                or not isinstance(arguments.get(b"id"), bytes)
                or len(arguments[b"id"]) != 20
                or message.get(b"ro") != 1):
            continue
        if query == b"find_node":
            target = arguments.get(b"target")
            if not isinstance(target, bytes) or len(target) != 20:
                continue
            response = {b"t": transaction, b"y": b"r",
                        b"r": {b"nodes": compact_node}}
        elif query == b"get_peers" and arguments.get(b"info_hash") == info_hash:
            response = {b"t": transaction, b"y": b"r", b"r": {
                b"token": b"pdm-fixture-token",
                b"values": [compact_peer],
            }}
        else:
            continue
        server.sendto(lt.bencode(response), address)


def serve_udp_tracker(server, info_hash, compact_peer):
    protocol_id = 0x41727101980
    connection_id = 0x89ABCDEF01234567
    url_data = b"/announce?fixture=pdm"
    options = bytes((2, len(url_data))) + url_data + b"\0"
    while True:
        data, address = server.recvfrom(4096)
        if len(data) < 16:
            continue
        identifier, action, transaction = struct.unpack_from("!QII", data)
        if len(data) == 16 and identifier == protocol_id and action == 0:
            response = struct.pack("!IIQ", 0, transaction, connection_id)
        elif (identifier == connection_id and action == 1
              and data[16:36] == info_hash and data[98:] == options):
            response = struct.pack("!IIIII", 1, transaction, 300, 0, 1) + compact_peer
        else:
            continue
        server.sendto(response, address)


class ObservedPeer(socketserver.BaseRequestHandler):
    """Relay to libtorrent unchanged; record the client's requested piece indices."""

    def handle(self):
        with socket.create_connection(self.server.target, timeout=5) as upstream:
            upstream.settimeout(None)
            sentry = threading.Thread(target=self._relay_requests, args=(upstream,))
            sentry.start()
            try:
                while data := upstream.recv(65536):
                    self.request.sendall(data)
            except OSError:
                pass
            finally:
                self._shutdown(self.request)
                self._shutdown(upstream)
                sentry.join()

    @staticmethod
    def _shutdown(stream):
        try:
            stream.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def _relay_requests(self, upstream):
        try:
            with self.request.makefile("rb") as stream:
                handshake = stream.read(68)
                if len(handshake) != 68:
                    return
                upstream.sendall(handshake)
                while len(header := stream.read(4)) == 4:
                    (size,) = struct.unpack("!I", header)
                    if size > 1024 * 1024:
                        return
                    frame = stream.read(size)
                    if len(frame) != size:
                        return
                    if size == 13 and frame[0] == 6:
                        (index,) = struct.unpack_from("!I", frame, 1)
                        with self.server.lock:
                            self.server.requests.append(index)
                    upstream.sendall(header + frame)
        except OSError:
            pass
        finally:
            self._shutdown(upstream)


class MetadataCheckPeer(socketserver.BaseRequestHandler):
    """Test the metadata size limit and cancellation without a real swarm."""

    def handle(self):
        server = self.server
        with server.lock:
            mode = server.mode
        self.request.settimeout(7)
        try:
            with self.request.makefile("rb") as stream:
                handshake = stream.read(68)
                if len(handshake) != 68:
                    return
                self._mark(b"pending")
                if mode == "stalled":
                    self._wait_for_close(stream)
                    return
                reserved = bytearray(8)
                reserved[5] = 16
                reply = handshake[:20] + reserved + handshake[28:48] + b"-PD0001-fixture-peer"
                if mode == "limit":
                    # A valid BitTorrent handshake can arrive in multiple TCP reads.
                    self.request.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                    self.request.sendall(reply[:20])
                    time.sleep(0.1)
                    self.request.sendall(reply[20:])
                else:
                    self.request.sendall(reply)
                size = 8 * 1024 * 1024 + (1 if mode == "oversize" else 0)
                payload = b"\x14\x00" + lt.bencode({b"m": {b"ut_metadata": 5},
                                                        b"metadata_size": size})
                self.request.sendall(struct.pack("!I", len(payload)) + payload)
                expected = b"\x14\x05" + lt.bencode({b"msg_type": 0, b"piece": 0})
                while len(header := stream.read(4)) == 4:
                    (length,) = struct.unpack("!I", header)
                    if length > 4096:
                        self._mark(b"unexpected")
                        return
                    if stream.read(length) == expected:
                        with server.lock:
                            server.requested = True
                            server.state = b"requested"
                        self._wait_for_close(stream)
                        return
                self._mark(b"closed")
        except ConnectionResetError:
            self._mark(b"closed")
        except TimeoutError:
            pass

    def _wait_for_close(self, stream):
        if not stream.read(1):
            self._mark(b"closed")

    def _mark(self, state):
        with self.server.lock:
            self.server.state = state


def main():
    ip = socket.gethostbyname(socket.gethostname())
    compact_peer = socket.inet_aton(ip) + PEER_PORT.to_bytes(2, "big")
    compact_dht_node = hashlib.sha1(b"pdm-dht-node").digest() + socket.inet_aton(ip) + DHT_PORT.to_bytes(2, "big")
    info = make_info()
    info_bytes = lt.bencode(info)
    info_hash = hashlib.sha1(info_bytes).digest()
    metainfo = lt.bencode({b"info": info})
    private_info = make_info(b"private-fixture", padding=True)
    private_info[b"private"] = 1
    private_hash = hashlib.sha1(lt.bencode(private_info)).digest()

    def payload_metainfo(route, payload_info=info):
        return lt.bencode({
            b"announce": f"http://swarm:8080/{route}?fixture=pdm".encode("ascii"),
            b"info": payload_info,
        })

    observed_peer = socket.inet_aton(ip) + OBSERVED_PEER_PORT.to_bytes(2, "big")
    metadata_peer = socket.inet_aton(ip) + METADATA_CHECK_PEER_PORT.to_bytes(2, "big")
    tls_checks = dict.fromkeys(("redirect", "foreign", "redirected", "unexpected"), 0)
    tls_lock = threading.Lock()
    pending_announce = threading.Event()
    closed_announce = threading.Event()

    class Tracker(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            request = urlsplit(self.path)
            if request.path == "/ready":
                response = info_hash.hex().encode("ascii")
            elif request.path == "/metainfo":
                response = metainfo
            elif request.path == "/transfer-metainfo":
                response = payload_metainfo("transfer-announce")
            elif request.path == "/empty-swarm-metainfo":
                response = payload_metainfo("empty-swarm")
            elif request.path == "/private-metainfo":
                response = payload_metainfo("private-announce", private_info)
            elif request.path == "/hybrid-metainfo":
                response = hybrid_metainfo
            elif request.path == "/stalled-payload-metainfo":
                response = payload_metainfo("stalled-handshake")
            elif request.path == "/metadata-peer-state":
                with metadata_check.lock:
                    response = metadata_check.state + (b":1" if metadata_check.requested else b":0")
            elif request.path in ("/oversize", "/at-limit", "/stalled-handshake"):
                with metadata_check.lock:
                    metadata_check.mode = {"/oversize": "oversize", "/at-limit": "limit",
                                           "/stalled-handshake": "stalled"}[request.path]
                    metadata_check.state = b"idle"
                    metadata_check.requested = False
                response = lt.bencode({b"interval": 300, b"peers": metadata_peer})
            elif request.path == "/piece-requests":
                with observed.lock:
                    response = ",".join(map(str, observed.requests)).encode("ascii")
                    observed.requests.clear()
            elif request.path == "/stalled":
                pending_announce.set()
                self.connection.settimeout(6)
                try:
                    if not self.connection.recv(1):
                        closed_announce.set()
                except ConnectionResetError:
                    closed_announce.set()
                except TimeoutError:
                    pass
                return
            elif request.path == "/stalled-state":
                response = b"closed" if closed_announce.is_set() else (
                    b"pending" if pending_announce.is_set() else b"idle"
                )
            elif request.path == "/tls-checks":
                with tls_lock:
                    response = ":".join(str(count) for count in tls_checks.values()).encode("ascii")
            elif request.path in ("/redirect", "/foreign"):
                with tls_lock:
                    tls_checks[request.path[1:]] += 1
                if request.path == "/foreign":
                    location = f"http://swarm:{TRACKER_PORT}/unexpected?{request.query}"
                else:
                    location = f"/redirected?{request.query}"
                self.send_response(302)
                self.send_header("Location", location)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            elif request.path in ("/announce", "/redirected", "/unexpected",
                                  "/transfer-announce", "/empty-swarm", "/private-announce",
                                  "/hybrid-announce"):
                if request.path in ("/redirected", "/unexpected"):
                    with tls_lock:
                        tls_checks[request.path[1:]] += 1
                query = {key: unquote_to_bytes(value) for pair in request.query.split("&")
                         if "=" in pair for key, value in [pair.split("=", 1)]}
                expected_hash = {"/private-announce": private_hash,
                                 "/hybrid-announce": hybrid_hash}.get(request.path, info_hash)
                if query.get("info_hash") != expected_hash or query.get("fixture") != b"pdm":
                    response = lt.bencode({b"failure reason": b"Invalid fixture announce"})
                else:
                    peers = {"/transfer-announce": observed_peer, "/private-announce": observed_peer,
                             "/hybrid-announce": observed_peer, "/empty-swarm": b""}.get(request.path, compact_peer)
                    response = lt.bencode({b"interval": 300, b"peers": peers})
            else:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header("Content-Length", str(len(response)))
            self.end_headers()
            self.wfile.write(response)

        def log_message(self, *_):
            pass

    with tempfile.TemporaryDirectory() as directory:
        for root in ("fixture", "private-fixture", "hybrid-fixture"):
            data_dir = Path(directory, root)
            data_dir.mkdir()
            for name, data in FILES.items():
                (data_dir / name.decode("ascii")).write_bytes(data)
        session = lt.session({
            "listen_interfaces": f"{ip}:{PEER_PORT}",
            "enable_dht": False,
            "enable_lsd": False,
            "enable_upnp": False,
            "enable_natpmp": False,
        })
        hybrid_files = lt.file_storage()
        for filename in sorted(FILES):
            hybrid_files.add_file(f"hybrid-fixture/{filename.decode('ascii')}", len(FILES[filename]))
        hybrid = lt.create_torrent(hybrid_files, PIECE_SIZE, 0)
        hybrid.add_tracker("http://swarm:8080/hybrid-announce?fixture=pdm")
        lt.set_piece_hashes(hybrid, directory)
        hybrid_root = hybrid.generate()
        hybrid_metainfo = lt.bencode(hybrid_root)
        hybrid_info = hybrid_root[b"info"]
        hybrid_hash = hashlib.sha1(lt.bencode(hybrid_info)).digest()
        handles = [session.add_torrent({
            "ti": lt.torrent_info(source),
            "save_path": directory,
        }) for source in (metainfo, lt.bencode({b"info": private_info}), hybrid_metainfo)]
        deadline = time.monotonic() + 10
        while not all(handle.status().is_seeding for handle in handles):
            if time.monotonic() >= deadline:
                raise RuntimeError("Fixture did not enter seeding state")
            threading.Event().wait(0.05)
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain("/fixture.crt", "/fixture.key")

        def check_sni(_socket, name, _context):
            if name != "swarm":
                return ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME
            return None

        tls.sni_callback = check_sni
        with (socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as dht,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp_tracker,
              socketserver.ThreadingTCPServer((ip, OBSERVED_PEER_PORT), ObservedPeer) as observed,
              socketserver.ThreadingTCPServer((ip, METADATA_CHECK_PEER_PORT), MetadataCheckPeer) as metadata_check,
              http.server.ThreadingHTTPServer((ip, TLS_TRACKER_PORT), Tracker) as https,
              http.server.ThreadingHTTPServer((ip, TRACKER_PORT), Tracker) as tracker):
            observed.target = (ip, PEER_PORT)
            observed.lock = threading.Lock()
            observed.requests = []
            threading.Thread(target=observed.serve_forever, daemon=True).start()
            metadata_check.lock = threading.Lock()
            metadata_check.mode = "stalled"
            metadata_check.state = b"idle"
            metadata_check.requested = False
            threading.Thread(target=metadata_check.serve_forever, daemon=True).start()
            https.socket = tls.wrap_socket(https.socket, server_side=True)
            threading.Thread(target=https.serve_forever, daemon=True).start()
            dht.bind((ip, DHT_PORT))
            udp_tracker.bind((ip, UDP_TRACKER_PORT))
            threading.Thread(
                target=serve_synthetic_dht,
                args=(dht, info_hash, compact_peer, compact_dht_node),
                daemon=True,
            ).start()
            threading.Thread(
                target=serve_udp_tracker,
                args=(udp_tracker, info_hash, compact_peer),
                daemon=True,
            ).start()
            print(f"libtorrent {lt.version} ready", flush=True)
            tracker.serve_forever()


if __name__ == "__main__":
    main()
