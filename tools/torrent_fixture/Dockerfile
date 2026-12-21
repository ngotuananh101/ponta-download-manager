# Debian bookworm-slim, pinned by digest.
FROM debian@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

RUN apt-get update \
    && apt-get install -y --no-install-recommends python3 python3-libtorrent=2.0.8-1+b1 \
    && rm -rf /var/lib/apt/lists/* \
    && python3 -I -c 'import libtorrent as lt; assert lt.version == "2.0.8.0", lt.version'

USER 65534:65534
