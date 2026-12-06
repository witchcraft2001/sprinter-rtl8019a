#!/usr/bin/env python3
"""TCP sink for UNETTEST -s KB [CHUNK] HOST PORT (UNETRTL SEND throughput).

Accepts connections one at a time, reads until the peer closes, and checks
the stream: byte n is (i + (i >> 8)) & 255 with i = n % CHUNK, the same
pattern UNETTEST sends from its buffer on every call.  Prints the byte
count, the first mismatch if any, the SHA-256, and the time from the first
to the last data byte, which is the figure to compare between DLL builds
(UNETTEST's own RTC figure has one-second resolution).

Pair with tcpdump on the host side of the stand to count segments,
retransmissions and ACKs.
"""
import argparse
import hashlib
import socket
import time


def expected(chunk):
    return bytes(((i + (i >> 8)) & 255) for i in range(chunk))


def serve(conn, chunk, expect_bytes):
    pattern = expected(chunk)
    sha = hashlib.sha256()
    total = 0
    first = last = None
    bad_at = None
    conn.settimeout(120)
    while True:
        block = conn.recv(65536)
        if not block:
            break
        now = time.monotonic()
        if first is None:
            first = now
        last = now
        sha.update(block)
        if bad_at is None:
            for k, b in enumerate(block):
                n = total + k
                if b != pattern[n % chunk]:
                    bad_at = n
                    break
        total += len(block)
    elapsed = (last - first) if first is not None else 0.0
    rate = total / 1024 / elapsed if elapsed > 0 else 0.0
    ok = bad_at is None and (expect_bytes is None or total == expect_bytes)
    print(f"bytes={total} sha256={sha.hexdigest()} first_to_last={elapsed:.3f}s "
          f"rate={rate:.1f}KB/s pattern={'OK' if bad_at is None else f'BAD@{bad_at}'} "
          f"result={'OK' if ok else 'FAIL'}", flush=True)
    return ok


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bind", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8080)
    parser.add_argument("--chunk", type=int, default=2048, help="UNETTEST CHUNK (default 2048)")
    parser.add_argument("--kb", type=int, help="expected size in KB (UNETTEST -s KB)")
    parser.add_argument("--once", action="store_true", help="exit after one connection")
    args = parser.parse_args()
    expect = args.kb * 1024 if args.kb else None
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as srv:
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind((args.bind, args.port))
        srv.listen(1)
        print(f"sink listening on {args.bind}:{args.port} chunk={args.chunk}", flush=True)
        while True:
            conn, peer = srv.accept()
            with conn:
                print(f"connection from {peer[0]}:{peer[1]}", flush=True)
                try:
                    ok = serve(conn, args.chunk, expect)
                except (OSError, ValueError) as exc:
                    print(f"error: {exc}", flush=True)
                    ok = False
            if args.once:
                raise SystemExit(0 if ok else 1)


if __name__ == "__main__":
    main()
