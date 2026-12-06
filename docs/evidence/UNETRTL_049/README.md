# UNETRTL 0.4.9: windowed SEND and direct receive

Plan: `docs/UNETRTL_SPEED_PLAN.md` (rev 2, section 8 lists the deviations).
No commit or tag was created.

| DLL | Bytes | SHA-256 |
|-----|-------|---------|
| 0.4.8 (baseline) | 18148 | `fed40ec950e3d62b733541c1e55b830d8f0077efddad470a905682d2bf58df73` |
| 0.4.9 | 17479 | `9d1e53e2f9d83d8d216cb2ce68b6763f0ea610a090486b3065fcaa7eae81317a` |

Image `distr/sprinter-rtl8019a.img` after the last documentation change:
`c8939ae38719a10ba6c93ea5039a9c60867cc9f10812a1677a1527c72917bfd2`.
The MAME runs used the image built before the `docs/USAGE.md` note on
`UNETTEST -s`. The DLL and every EXE are the same in both images.
Free space in the libman L1 image went from 13 to 370 bytes.

## What changed

- The resolver and PING now live in the WIN0 cold overlay. `RX_BUF` keeps its
  1514 bytes.
- TCP SEND keeps up to four segments in flight, but never more than the
  peer's window. Segments follow the peer's MSS (64..1460, default 536) and
  are split evenly. Recovery is go-back-N on timeout. The DLL TX checksum is
  computed during the DMA write.
- RECV puts an in-order segment with a plain 20-byte header straight into
  the caller's buffer. The opening ACK of a RECV is sent only when it widens
  the window.
- After a peer FIN during SEND, no new data goes out while sent data is
  unacknowledged. The data timeout then gives NERR_CLOSED (scenario H keeps
  `nerr=07 tcp=08`, about one second later than before).
- `UNETTEST -s KB [CHUNK] HOST PORT` (new) and `tools/dev/sink_server.py`.

## Host checks

`make test-host package image` passed with 107/174/72/50/333 actual-EXE
checks (333 DLL checks, previously 294). The DLL suite has these new blocks:

- windowed SEND: MSS, window, delayed-ACK, loss and FIN-in-flight vectors;
- direct receive: exact streams for buffers 600..2144 and MSS 536/1460;
- options, overlap, reorder and loss;
- FIN with data, RST mid-stream, foreign segment;
- idle polls without duplicate ACKs.

Each of the following mutants is caught:

- no direct path;
- the sequence check skipped;
- the options check skipped;
- the opening ACK always sent;
- new data sent after a FIN.

Before the version bump every EXE except UNETTEST.EXE was byte-identical to
0.4.8.

Harness throughput (`node tools/dev/dll_speed.js`, Z80 cycles plus 1 ms
peer ticks, a floor for comparing builds):

| Case | 0.4.8 | 0.4.9 |
|------|-------|-------|
| SEND 4 KB calls, immediate ACK | 122 KB/s | 304 KB/s |
| SEND, ACK every 2nd segment else 200 ms | 2.3 KB/s | 330 KB/s |
| SEND, every ACK 40 ms late | 10.9 KB/s | 72.8 KB/s |
| RECV 2144-byte buffer, CPU per byte | 76.3 T | 56.9 T |
| RECV 2048-byte buffer, CPU per byte | 80.1 T | 66.7 T |

## MAME (2026-12-05)

The MAME 0.306 Sprinter build boots `sp_hdd_sys_0726.chd`. The card is on
`-isa1 rtl8019as`, using pcap on feth0 with the host at 192.168.7.1 on feth1.
The floppy image goes in B:. NET.CFG is NETSMPL.CFG, and both runs use the
same EXEs. Only `UNETRTL.DLL` was swapped between runs. tcpdump ran on feth1.

The test commands, with the DLL in the current directory for DLSPEED:

```
b:\unettest.exe -s 1024 2048 192.168.7.1 9000
b:\unettest.exe -s 1024 3072 192.168.7.1 9000
dlspeed.exe http://192.168.7.1:18081/test.bin      (2 MB, from B:)
```

The sink was `tools/dev/sink_server.py` logic, the rate is first-to-last data
byte. The HTTP server sent 2097152 bytes with `Connection: close`.

| Test | 0.4.8 | 0.4.9 |
|------|-------|-------|
| SEND 1 MB, 2048-byte calls | 24.4 KB/s, 41.9 s | 97.8 KB/s, 10.5 s |
| SEND 1 MB, 3072-byte calls | 24.4 KB/s, 41.9 s | 66.9 KB/s, 15.3 s |
| DLSPEED 2 MB (DSS screen) | 93 KB/s, 22 s | 120 KB/s, 17 s |
| DLSPEED 2 MB (pcap, first to last) | 92.8 KB/s | 114.9 KB/s |

Every run ended with `pattern=OK result=OK` (SHA-256 per chunk size equal
across DLLs) or `Integrity: OK`. Every run had 0 retransmissions and 0 pure
duplicate ACKs.

SEND segments:

| Calls | 0.4.8 | 0.4.9 |
|-------|-------|-------|
| 2048-byte | 536+536+536+440 | 1460+588 |
| 3072-byte | 536 x5 + 392 or 488 | 4 x 768 (even split of n = 3) |

The peer advertised 65535 bytes. RECV segments are 536 bytes (the DLL's
receive MSS) in both builds, with an advertised window of 536..2680.

**Reading the MAME figures.** MAME runs the emulated machine in bursts: about
20 ms of emulated time passes in about 1 ms of wall time, and the host's ACK
reaches the guest only in the next burst. A blocking SEND therefore costs at
least one 20 ms frame, and the pcap shows exactly that. With 0.4.8, each 536-byte
segment waited for its own ACK, which made four frames per 2048-byte call.
With 0.4.9, both segments go out in one burst, so the whole call takes one
frame, and 2048 bytes per 20 ms is the stand's ceiling. Four 768-byte segments
do not fit into one burst, so a 3072-byte call takes two frames. On a real
LAN the round trip is far below a frame, and the harness figures above are the
better guide. MAME proves correctness and the 4x drop in round trips.

## Pending

- Hardware runs of the same three commands.
- Acceptance scenarios 0 and A..H from `docs/UNETRTL_TESTING_RU.md`, including
  H with the new timing.
- Battleship (DIRECT/MQTT) on 0.4.9.
