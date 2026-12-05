#!/usr/bin/env node
// Actual-EXE integration vectors for FTP.EXE.
//
// FTP is the only utility that runs TWO concurrent TCP sessions through one
// set of TCP state variables (SAVE_CTX/RESTORE_CTX), and the only one whose
// main path interleaves chip access with console output on every server
// reply. It had no coverage at all, which is how five ISA-discipline
// violations (DSS console/clock calls made with the ISA window mapped over
// 0xC000-0xFFFF) survived on the download path -- the failure mode they
// produce in MAME and on hardware is a transfer that freezes part-way.
//
// The scenarios below drive a real passive-mode FTP server model and, in
// the bulk-download vector, make the disk write cost wire time so the peer
// really does stream into the advertised window while the client is away
// flushing -- the condition under which the transfer used to die.
// PUT is covered with a file larger than one application buffer so an upload
// cannot silently overwrite the fixed library BSS at 0xA000.
// SPDX-License-Identifier: BSD-3-Clause
'use strict';

const assert = require('assert');
const path = require('path');
const { runExe } = require('./exe-harness/harness.js');
const { parseTcpSegment } = require('./exe-harness/net-builders.js');
const { count, caseCount, checkCleanupClaimedPage } = require('./exe-harness/test-util.js');

const root = path.resolve(__dirname, '..');
const exe = (name) => path.join(root, 'build', `${name}.EXE`);
const run = (args, scenario = {}) => runExe(exe('FTP'), args, scenario);

const NET_ENV = { NET_IP: '192.168.7.2', NET_MAC: '02:80:19:11:22:33' };
const arpToServer = { mac: [2, 0, 0, 0, 0, 1] };

// Deterministic printable payload: the harness carries FTP bodies as
// latin1 strings, so keeping every byte in 0x20..0x7d makes the round trip
// through the responder exact and any mismatch a real defect.
const payload = (n) => {
  const b = Buffer.alloc(n);
  for (let i = 0; i < n; i++) b[i] = 32 + ((i * 7 + (i >> 8)) % 94);
  return b;
};

const MODLAND_GREETING = [
  '220-      __  ___               __ __                      __',
  '220-    //  \\/   \\             |  |  |  .: welcome to :.  |  |',
  '220-   |          |  _____   __|  |  |  _____   _____   __|  |',
  '220-..:|          |// ,   |// ,   |  |// ,   |//     |// ,   |:..',
  '220-   |___,__,__/|______/|______/|__|____,__|____,__|______/',
  '220-',
  '220-Welcome to Modland - probably the largest module archive in the world.',
  '220-Currently there are 516118 modules online in 409 different formats,',
  '220-old and new! If you are a module freak like us, feel free to download!',
  '220-If you have no idea what a module is, then you are in the wrong place!',
  '220-',
  '220-If you find any duplicates or other errors, or you have something to',
  '220-add to the collection, or just a question - join our Discord at:',
  '220-https://discord.com/invite/AJ2xV8X',
  '220-',
  '220-Modland is administered by Menace and Ziphoid.',
  '220-For anything else, get in touch at admins@modland.com.',
  '220 Only anonymous FTP is allowed here',
].join('\r\n');

{ // ftp.modland.com sends its whole >512-byte multiline greeting in one
  // TCP segment. FTP must retain the final "220 " line instead of ACKing
  // and silently dropping the tail beyond its reply accumulator.
  const file = payload(64);
  const r = run('192.168.7.1 ALLMODS -y', {
    environment: { ...NET_ENV },
    responders: { arp: arpToServer, ftp: { file, greeting: MODLAND_GREETING } },
  });
  assert.strictEqual(r.exitCode, 0, 'long multiline FTP greeting must be parsed');
  assert.match(r.output, /220 Only anonymous FTP is allowed here/);
  assert.match(r.output, /RESULT OK/);
  checkCleanupClaimedPage(r);
}

{ // Small download: the whole control dialogue plus a one-flush transfer.
  const file = payload(4096);
  const ftp = { file };
  const r = run('192.168.7.1 SMALL.BIN -y', {
    environment: { ...NET_ENV },
    responders: { arp: arpToServer, ftp },
  });
  assert.strictEqual(r.exitCode, 0);
  assert.match(r.output, /220 harness FTP server ready\./);
  assert.match(r.output, /230 Guest login ok/);
  assert.match(r.output, /227 Entering Passive Mode/);
  assert.match(r.output, /226 Transfer complete\./);
  assert.match(r.output, /Done\. 4096 bytes received\./);
  assert.match(r.output, /RESULT OK/);
  assert.ok(ftp.ctrlFinAcked, "the server's control FIN after 221 must be ACKed");
  const data = r.files['C:\\NET\\SMALL.BIN'] || r.files['C:\\SMALL.BIN'];
  assert.ok(data, 'expected the downloaded file to exist');
  assert.ok(Buffer.from(data.data || data).equals(file), 'downloaded file must be byte-identical');
  checkCleanupClaimedPage(r);
}

{ // The field case: a 380 KB file (the im2.txt of the bug reports) with
  // disk writes that cost real wire time, so the server streams into the
  // window across every flush. This is the vector that reproduced the
  // "freezes at 7KB / 34KB" hang; it must run to completion and the file
  // must match exactly, with no RX-ring overflow left unrecovered.
  const file = payload(389579);
  const r = run('192.168.7.1 IM2.TXT -y', {
    environment: { ...NET_ENV },
    diskWriteMs: 30,
    stepLimit: 900_000_000,
    responders: { arp: arpToServer, ftp: { file } },
  });
  assert.strictEqual(r.exitCode, 0, 'bulk download must not stall');
  assert.match(r.output, /Done\. 389579 bytes received\./);
  assert.match(r.output, /RESULT OK/);
  const data = r.files['C:\\NET\\IM2.TXT'] || r.files['C:\\IM2.TXT'];
  assert.ok(Buffer.from(data.data || data).equals(file),
    'a 380 KB download must arrive byte-identical');
  checkCleanupClaimedPage(r);
}

{ // "226" while the download is still running: the server has written the
  // whole file into its socket buffer and closed, so the reply arrives with
  // the first data.  It must be ACKed during the data phase -- with a slow
  // disk the transfer outlives the server's retransmissions, and macOS then
  // reset the control connection -- and must still be printed at the end
  // (the harness server sends it only once).
  const file = payload(48 * 1024);
  const ftp = { file, early226: true };
  const r = run('192.168.7.1 EARLY.BIN -y', {
    environment: { ...NET_ENV }, diskWriteMs: 400, stepLimit: 900_000_000,
    responders: { arp: arpToServer, ftp },
  });
  assert.strictEqual(r.exitCode, 0);
  assert.match(r.output, /226 Transfer complete\./);
  assert.match(r.output, /Done\. 49152 bytes received\./);
  assert.ok(ftp.ack226?.duringData, `226 must be ACKed before the data closes: ${JSON.stringify(ftp.ack226)}`);
  const data = r.files['C:\\NET\\EARLY.BIN'] || r.files['C:\\EARLY.BIN'];
  assert.ok(Buffer.from(data.data || data).equals(file), 'download must be byte-identical');
  checkCleanupClaimedPage(r);
}

{ // Same transfer with the dot-progress switch: -d takes a different
  // console path (PUTCHAR per flush instead of the repainted counter),
  // which is its own opportunity to print through an open ISA window.
  const file = payload(65536);
  const r = run('192.168.7.1 DOTS.BIN -y -d', {
    environment: { ...NET_ENV }, diskWriteMs: 20, stepLimit: 900_000_000,
    responders: { arp: arpToServer, ftp: { file } },
  });
  assert.strictEqual(r.exitCode, 0);
  assert.match(r.output, /Done\. 65536 bytes received\./);
  const data = r.files['C:\\NET\\DOTS.BIN'] || r.files['C:\\DOTS.BIN'];
  assert.ok(Buffer.from(data.data || data).equals(file));
  checkCleanupClaimedPage(r);
}

{ // -o redirects the local filename.
  const file = payload(1024);
  const r = run('192.168.7.1 REMOTE.BIN -y -o LOCAL.BIN', {
    environment: { ...NET_ENV },
    responders: { arp: arpToServer, ftp: { file } },
  });
  assert.strictEqual(r.exitCode, 0);
  assert.ok(r.files['C:\\NET\\LOCAL.BIN'] || r.files['C:\\LOCAL.BIN'],
    'expected -o to choose the local output name');
  checkCleanupClaimedPage(r);
}

{ // PUT crosses multiple file-buffer fills and preserves every source byte.
  // A former 8192-byte buffer started at 0x8054 and ended at 0xA054, so every
  // full read overwrote RTL_BASE_PTR and the first 84 bytes of library state.
  const file = payload(14090);
  const ftp = {};
  const r = run('192.168.7.1 PUT FTP.EXE -o FTP_TEST.EXE', {
    environment: { ...NET_ENV }, files: { 'FTP.EXE': file },
    stepLimit: 900_000_000,
    responders: { arp: arpToServer, ftp },
  });
  assert.strictEqual(r.exitCode, 0, 'multi-block FTP upload must complete');
  assert.match(r.output, /Done\. 14090 bytes sent\./);
  assert.match(r.output, /RESULT OK/);
  assert.ok(ftp.uploads?.['FTP_TEST.EXE'], 'server must receive the STOR target');
  assert.ok(ftp.uploads['FTP_TEST.EXE'].equals(file), 'uploaded file must be byte-identical');
  checkCleanupClaimedPage(r);
}

{ // Drop one RM2 data frame after 200 KiB. The same data must be resent.
  const file = payload(256 * 1024 + 17);
  let dropped = false;
  const ftp = {
    dropUpload(offset) {
      if (offset < 200 * 1024 || dropped) return false;
      dropped = true;
      return true;
    },
  };
  const r = run('192.168.7.1 PUT LARGE.BIN', {
    environment: { ...NET_ENV }, files: { 'LARGE.BIN': file },
    stepLimit: 900_000_000,
    responders: { arp: arpToServer, ftp },
  });
  assert.ok(dropped);
  assert.strictEqual(r.exitCode, 0);
  assert.match(r.output, /RESULT OK/);
  assert.ok(ftp.uploads?.['LARGE.BIN']?.equals(file), 'large upload must be byte-identical');
  checkCleanupClaimedPage(r);
}

{ // The peer never receives a segment, even after retransmissions.
  let attempts = 0;
  const ftp = {
    dropUpload(offset) {
      if (offset < 536) return false;
      attempts++;
      return true;
    },
  };
  const r = run('192.168.7.1 PUT LOST.BIN', {
    environment: { ...NET_ENV }, files: { 'LOST.BIN': payload(4096) },
    stepLimit: 900_000_000,
    responders: { arp: arpToServer, ftp },
  });
  assert.ok(attempts > 1, 'must retry the missing segment');
  assert.notStrictEqual(r.exitCode, 0);
  assert.match(r.output, /RESULT FAIL/);
  assert.doesNotMatch(r.output, /RESULT OK|bytes sent\./);
  checkCleanupClaimedPage(r);
}

for (const uploadReply of ['426 Connection closed; transfer aborted.', '']) {
  const ftp = { uploadReply };
  const r = run('192.168.7.1 PUT NOOK.BIN', {
    environment: { ...NET_ENV }, files: { 'NOOK.BIN': payload(4096) },
    stepLimit: 900_000_000,
    responders: { arp: arpToServer, ftp },
  });
  assert.notStrictEqual(r.exitCode, 0, 'STOR needs a positive completion reply');
  assert.match(r.output, /RESULT FAIL/);
  assert.doesNotMatch(r.output, /RESULT OK|bytes sent\./);
  checkCleanupClaimedPage(r);
}

// ---- PUT sliding-window sender (TCP.BULK_SEND) ----------------------------
// A real receiver delays the ACK of a lone segment (Linux 40 ms, Windows
// 200 ms) and ACKs every second full segment at once.  The old stop-and-wait
// upload paid that delay on every 536-byte segment (~10 KiB/s).  logicalMs
// only advances while FTP idles in DELAY_1MS, so it is the time spent
// waiting for the peer; the sender must keep it near zero.
const realisticPeer = (extra = {}) =>
  ({ uploadWindow: 65535, uploadDelayedAckMs: 40, uploadOoo: true, ...extra });
const putRun = (name, file, ftp) => run(`192.168.7.1 PUT ${name}`, {
  environment: { ...NET_ENV }, files: { [name]: file },
  stepLimit: 900_000_000,
  responders: { arp: arpToServer, ftp },
});
const putOk = (r, ftp, name, file) => {
  assert.strictEqual(r.exitCode, 0, `${name}: upload must complete`);
  assert.match(r.output, new RegExp(`Done\\. ${file.length} bytes sent\\.`));
  assert.match(r.output, /RESULT OK/);
  assert.ok(ftp.uploads?.[name]?.equals(file), `${name}: upload must be byte-identical`);
  assert.ok(ftp.stats.serverFinAcked, `${name}: the server's data FIN must be ACKed`);
  assert.ok(ftp.ack226, `${name}: the 226 must be ACKed`);
  assert.ok(ftp.ctrlFinAcked, `${name}: the control FIN after 221 must be ACKed`);
  checkCleanupClaimedPage(r);
};

{ // Several full-sized segments in flight against a delayed-ACK receiver.
  const file = payload(128 * 1024 + 333);
  const ftp = realisticPeer();
  const r = putRun('PIPE.BIN', file, ftp);
  putOk(r, ftp, 'PIPE.BIN', file);
  assert.strictEqual(ftp.stats.maxPayload, 1460, 'segments use the peer MSS');
  assert.ok(ftp.stats.maxAhead > 2 * 1460, `flight ${ftp.stats.maxAhead} must exceed two segments`);
  assert.ok(ftp.stats.maxAhead <= 6144, 'flight must stay within ring minus one chunk');
  assert.ok(r.logicalMs < 400, `waited ${r.logicalMs} ms for ACKs (stop-and-wait: >10000)`);
}

{ // Windows-style 200 ms delayed ACK must not throttle the stream either.
  const file = payload(64 * 1024);
  const ftp = realisticPeer({ uploadDelayedAckMs: 200 });
  const r = putRun('WIN.BIN', file, ftp);
  putOk(r, ftp, 'WIN.BIN', file);
  assert.ok(r.logicalMs < 600, `waited ${r.logicalMs} ms for ACKs`);
}

for (const uploadOoo of [true, false]) {
  // One segment lost mid-stream: three duplicate ACKs must resend it (go-back
  // from SND.UNA) without waiting for the 500 ms RTO, whether or not the
  // receiver keeps the segments that followed the hole.
  const file = payload(96 * 1024);
  let dropped = 0;
  const ftp = realisticPeer({
    uploadOoo,
    dropUpload(offset) { if (offset < 40000 || dropped) return false; dropped++; return true; },
  });
  const r = putRun('LOSS.BIN', file, ftp);
  putOk(r, ftp, 'LOSS.BIN', file);
  assert.strictEqual(dropped, 1);
  assert.ok(r.logicalMs < 500, `fast retransmit expected, waited ${r.logicalMs} ms`);
}

{ // Repeated losses past the 32 KB offset (16-bit stream offsets wrap) and a
  // lost FIN: every byte still arrives exactly once and the FIN is resent.
  const file = payload(200 * 1024 + 7);
  const lost = new Set([0, 33000, 65000, 70000, 140000]);
  const ftp = realisticPeer({
    dropFin: 1,
    dropUpload(offset) { for (const o of lost) if (offset >= o) { lost.delete(o); return true; } return false; },
  });
  const r = putRun('MANY.BIN', file, ftp);
  putOk(r, ftp, 'MANY.BIN', file);
  assert.strictEqual(lost.size, 0, 'every planned loss must have happened');
  assert.strictEqual(ftp.dropFin, 0, 'the FIN must have been resent');
}

{ // The server's own data FIN. The harness server ACKs the client's FIN,
  // sends "226" on the control connection and only then closes its socket.
  // The 226 therefore reaches the client while BULK_SEND is waiting for that
  // FIN on the data connection: TCP_SIDE_FRAME must keep it (the harness
  // server never retransmits a reply) and the FIN must still be ACKed.
  // Before, the FIN went unACKed and pyftpdlib resent it ~13 times.
  for (const serverFinMs of [5, 600]) {
    const file = payload(20000);
    const ftp = realisticPeer({ serverFinMs });
    const r = putRun('FIN.BIN', file, ftp);
    putOk(r, ftp, 'FIN.BIN', file);
    assert.match(r.output, /226 Transfer complete\./);
  }
  // A server that never closes costs at most the bounded FIN wait.
  const file = payload(20000);
  const ftp = realisticPeer({ serverFinMs: null });
  const r = putRun('NOFIN.BIN', file, ftp);
  assert.strictEqual(r.exitCode, 0, 'a missing server FIN is not an error');
  assert.match(r.output, /226 Transfer complete\./);
  assert.ok(ftp.uploads?.['NOFIN.BIN']?.equals(file));
  assert.ok(r.logicalMs < 1500, `waited ${r.logicalMs} ms for the server FIN`);
  checkCleanupClaimedPage(r);
}

{ // A server announcing MSS 536 gets 536-byte segments, still pipelined.
  const file = payload(40 * 1024);
  const ftp = realisticPeer({ mss: 536 });
  const r = putRun('SMALL.BIN', file, ftp);
  putOk(r, ftp, 'SMALL.BIN', file);
  assert.strictEqual(ftp.stats.maxPayload, 536);
  assert.ok(ftp.stats.maxAhead > 2 * 536);
}

{ // Zero window for 1.5 s: the sender stops, probes with an empty old-sequence
  // segment (no octet consumed, so no hole), and resumes on the update.
  const file = payload(48 * 1024);
  const ftp = realisticPeer({ zeroWindowAt: 20000, zeroWindowMs: 1500 });
  const r = putRun('ZERO.BIN', file, ftp);
  putOk(r, ftp, 'ZERO.BIN', file);
  assert.ok(ftp.stats.probes >= 1, 'a zero window must be probed');
  assert.ok(r.logicalMs < 1500 + 400, `resume must follow the window update, waited ${r.logicalMs} ms`);
}

{ // A window that never reopens is bounded by the RTO budget, not a hang.
  const file = payload(16 * 1024);
  const ftp = realisticPeer({ zeroWindowAt: 4000, zeroWindowMs: 3_600_000 });
  const r = putRun('SHUT.BIN', file, ftp);
  assert.notStrictEqual(r.exitCode, 0);
  assert.match(r.output, /data send failed, code 0x02/);
  assert.match(r.output, /RESULT FAIL/);
  assert.ok(r.logicalMs < 20000, `gave up after ${r.logicalMs} ms`);
  checkCleanupClaimedPage(r);
}

{ // Esc during an upload is a clean user abort, not a network error.  The
  // 60th key poll falls mid-stream (BULK_FILL polls once per 2 KB chunk).
  const file = payload(64 * 1024);
  const ftp = realisticPeer();
  const r = run('192.168.7.1 PUT ESC.BIN', {
    environment: { ...NET_ENV }, files: { 'ESC.BIN': file },
    stepLimit: 900_000_000, key: 'escape', keyAtScan: 60,
    responders: { arp: arpToServer, ftp },
  });
  assert.strictEqual(r.exitCode, 7, 'Esc must exit with the cancel status');
  assert.match(r.output, /Aborted by user/);
  assert.doesNotMatch(r.output, /RESULT OK|code 0x/);
  assert.ok(ftp.stats.dataSegments > 0 && !ftp.uploads, 'abort must land mid-upload');
  checkCleanupClaimedPage(r);
}

{ // A non-default control port must be carried through to the SYN.
  const file = payload(512);
  const r = run('192.168.7.1:2121 P.BIN -y', {
    environment: { ...NET_ENV },
    responders: { arp: arpToServer, ftp: { file, port: 2121 } },
  });
  assert.strictEqual(r.exitCode, 0);
  assert.match(r.output, /RESULT OK/);
  checkCleanupClaimedPage(r);
}

{ // Receive geometry: direct clients advertise MSS 1460 with a
  // two-segment (2920-byte) window. This is a deliberate default and is
  // checked so it cannot drift silently in either direction.
  //
  // MSS was briefly lowered to 536 after a MAME stand lost a segment out
  // of every burst; that was the wrong fix (it halves per-frame
  // efficiency to work around a host-side capture drop, and builds stuck
  // behind such a host define USE_TCP_RX_SMALL instead). The WINDOW,
  // however, was lowered from three segments to two on purpose: three
  // occupied 18 of the ring's 25 usable pages, so one stray broadcast
  // plus an 8 KB disk flush overflowed the ring, and with no out-of-order
  // queue that cost a whole window and stalled the transfer on real
  // hardware (the 2026-09-14 "ovw 0x03" capture). Two segments occupy 12
  // pages, keep MSS 1460 (so throughput is unchanged), and match what the
  // sibling 3C509B kit uses.
  const r = run('192.168.7.1 G.BIN -y', {
    environment: { ...NET_ENV },
    responders: { arp: arpToServer, ftp: { file: payload(64) } },
  });
  assert.strictEqual(r.exitCode, 0);
  const syn = r.transmittedFrames
    .map((f) => parseTcpSegment(Buffer.from(f, 'hex')))
    .filter(Boolean).find((s) => s.flags === 2);
  assert.strictEqual(syn?.mss, 1460, 'FTP must advertise receive MSS 1460');
  assert.strictEqual(syn?.window, 2920, 'FTP must advertise the two-MSS receive window');
  checkCleanupClaimedPage(r);
}

{ // LIST streams the listing straight to the console instead of a file,
  // which is a different console path again (PRINT_DATA_CHUNK) and skips
  // the byte/rate summary.
  const r = run('192.168.7.1 -l', {
    environment: { ...NET_ENV }, stepLimit: 900_000_000,
    responders: { arp: arpToServer, ftp: { file: Buffer.alloc(0) } },
  });
  assert.strictEqual(r.exitCode, 0);
  assert.match(r.output, /im2\.txt/);
  assert.match(r.output, /226 Transfer complete\./);
  assert.match(r.output, /RESULT OK/);
  checkCleanupClaimedPage(r);
}

{ // Usage and environment failures stay clean (no page/file leaks).
  const r = run('', { environment: { ...NET_ENV } });
  assert.strictEqual(r.exitCode, 1);
  checkCleanupClaimedPage(r);
}
{
  const r = run('192.168.7.1 F.BIN -y', { environment: { ...NET_ENV }, cardPresent: false });
  assert.strictEqual(r.exitCode, 2);
  checkCleanupClaimedPage(r);
}
for (const missing of ['NET_IP', 'NET_MAC']) {
  const environment = { ...NET_ENV }; delete environment[missing];
  const r = run('192.168.7.1 F.BIN -y', { environment });
  assert.strictEqual(r.exitCode, 4);
  checkCleanupClaimedPage(r);
}

count();
console.log(`Actual DSS EXE FTP harness: ${caseCount()} FTP checks passed`);
