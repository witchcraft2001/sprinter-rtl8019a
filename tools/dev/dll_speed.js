#!/usr/bin/env node
// UNETRTL.DLL transfer-speed probe for the host EXE harness.  Not part of
// `make test-host`: it measures, it does not judge.
//
// A small libman consumer is assembled on the fly and drives the real
// relocated DLL through its public ABI: NETINIT, CONNECT, then either a
// RECV loop (the peer streams to us) or a SEND loop (the peer is a sink).
// The peer is modelled here, so its ACK policy can be chosen:
//
//   now       every segment ACKed at the next millisecond
//   delay:N   every segment ACKed N ms after it arrives
//   win       Windows-style delayed ACK: every second segment at once,
//             otherwise a 200 ms timer
//   linux     Linux-style: at once when more than one MSS is unACKed,
//             otherwise a 40 ms timer
//
// Time in the harness has two parts.  Z80 work is counted in T-states;
// waiting is counted in 1 ms ticks (each DELAY_1MS the DLL runs is one
// logical millisecond, and peer frames only arrive on those ticks).  The
// estimate below adds both: cycles at 21 MHz plus one real millisecond per
// tick.  Peer frames arrive one tick after they are sent, which is slower
// than a LAN, so the estimate is a floor for comparing builds, not a
// forecast for hardware.
//
// Usage:
//   node tools/dev/dll_speed.js rx [--buf 2144] [--bytes 262144]
//   node tools/dev/dll_speed.js tx [--chunk 4096] [--bytes 262144]
//        [--ack now|delay:N|win|linux] [--mss 1460] [--slice N]
//   common: [--dll path] [--sym path-to-unetrtl.asm-or-.sym] [--profile N]
//           [--json]
// SPDX-License-Identifier: BSD-3-Clause
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');
const root = path.resolve(__dirname, '../..');
const { runExe } = require(path.join(root, 'tools/exe-harness/harness'));
const { parseTcpSegment, buildTcpSegment, respond } = require(path.join(root, 'tools/exe-harness/net-builders'));

const argv = process.argv.slice(2);
const mode = argv[0];
const opt = (name, dflt) => { const i = argv.indexOf(`--${name}`); return i < 0 ? dflt : argv[i + 1]; };
const flag = name => argv.includes(`--${name}`);
if (mode !== 'rx' && mode !== 'tx') {
  console.error('usage: dll_speed.js rx|tx [options]  (see the header)');
  process.exit(1);
}
const total = Number(opt('bytes', 262144));
const bufSize = Number(opt('buf', 2144));
const chunk = Number(opt('chunk', 4096));
const ackMode = opt('ack', 'now');
const peerMss = Number(opt('mss', 1460));
const slice = opt('slice');
const dllFile = opt('dll', path.join(root, 'build/UNETRTL.DLL'));
const symSource = opt('sym', path.join(root, 'src/dll/unetrtl.asm'));
const profileTop = Number(opt('profile', 12));
const CPU_HZ = 21e6;
const pattern = i => (i * 7 + (i >> 8) + 3) & 255;

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'dll-speed-'));
try {
  // ---- consumer EXE ----
  const call = (fn, a, de, ix, iy) => ` LD A,${a}\n LD DE,${de}\n LD IX,${ix}\n LD IY,${iy}\n LD B,${fn}\n LD HL,(HANDLE)\n CALL LIBMAN.l_call\n`;
  const count = Math.ceil(total / chunk);
  if (mode === 'tx' && count > 255) throw new Error('tx: --bytes / --chunk must be <= 255 calls');
  const asm = ` DEVICE NOSLOT64K
 INCLUDE "dss.inc"
 INCLUDE "unet.inc"
 ORG 0x8080
 DB "EXE",1
 DW 128,0,0,0,0,0,START,START,0xBFFF
 DS 106,0
 ORG 0x8100
START
 LD HL,DLL_NAME
 LD A,1
 CALL LIBMAN.l_load
 JP C,FAIL
 LD (HANDLE),HL
${call(3, 0, 0, 0, 0)}${slice ? call(17, 3, slice, 0, 0) : ''}${call(5, 0, 'HOST', 'PORT', 0)} OR A
 JP NZ,DONE
${mode === 'rx' ? call(6, 0, 'REQ', 7, 0) : ''}T_START
 NOP
${mode === 'rx' ? `LOOP
${call(7, 0, 'BUFFER', bufSize, 10)}T_RET
 NOP
 OR A
 JR Z,LOOP
` : ` LD A,${count}
 LD (CNT),A
LOOP
${call(6, 0, 'BUFFER', chunk, 0)}T_RET
 NOP
 CP 15
 JR Z,LOOP
 OR A
 JR NZ,T_END
 LD HL,CNT
 DEC (HL)
 JR NZ,LOOP
`}T_END
 NOP
${call(8, 0, 0, 0, 0)}DONE
 LD HL,(HANDLE)
 CALL LIBMAN.l_free
 LD B,0
 JR EXIT
FAIL
 LD B,3
EXIT
 LD C,DSS_EXIT
 RST DSS
DLL_NAME DB "UNETRTL.DLL",0
HOST DB "192.168.7.1",0
PORT DB "8080",0
REQ DB "GET",13,10,13,10
 INCLUDE "libman13.asm"
 ASSERT $ < 0xA000
HANDLE EQU 0xA000
CNT EQU 0xA002
BUFFER EQU 0xA100
`;
  fs.writeFileSync(path.join(tmp, 'speed.asm'), asm);
  const assemble = (source, raw, sym) => execFileSync('sjasmplus', ['--nologo', '-I', path.join(root, 'src/include'),
    '-I', path.join(root, 'src/lib'), `--raw=${raw}`, `--sym=${sym}`, source], { stdio: 'pipe' });
  assemble(path.join(tmp, 'speed.asm'), path.join(tmp, 'speed.EXE'), path.join(tmp, 'speed.sym'));
  const readSyms = file => Object.fromEntries(fs.readFileSync(file, 'utf8').trim().split('\n').flatMap(line => {
    const m = line.match(/^(\S+): EQU 0x([0-9A-F]+)/i);
    return m ? [[m[1], parseInt(m[2], 16)]] : [];
  }));
  const syms = readSyms(path.join(tmp, 'speed.sym'));
  let dllSyms = {};
  if (symSource.endsWith('.sym')) dllSyms = readSyms(symSource);
  else { assemble(symSource, path.join(tmp, 'dll.bin'), path.join(tmp, 'dll.sym')); dllSyms = readSyms(path.join(tmp, 'dll.sym')); }
  const dllBase = 0x4000 + 0x20;

  // ---- peer ----
  const server = { mac: [0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0x01] };
  const stats = { framesIn: 0, framesOut: 0, pureDupAcks: 0, retransmits: 0, segSizes: {}, maxInFlight: 0, rto: 0 };
  let peerData = [];
  let t = null;
  const setupPeer = card => {
    card.onTransmit = frame => {
      stats.framesIn++;
      const seg = parseTcpSegment(frame);
      if (!seg) { respond(frame, card, { responders: { arp: { '192.168.7.1': 'aa:bb:cc:dd:ee:01' } } }); return; }
      const out = (opts, delay = 1) => { stats.framesOut++; card.schedule(delay, buildTcpSegment(t, { window: 64240, ...opts })); };
      if (seg.flags === 2) {
        t = { clientMac: seg.sourceMac, clientIp: seg.sourceIp, clientPort: seg.srcPort, serverMac: server.mac,
          serverIp: seg.destIp, serverPort: seg.dstPort, isn: 0x12345678, clientNext: (seg.seq + 1) >>> 0,
          clientMss: seg.mss ?? 536, sent: 0, acked: 0, lastAck: -1, lastWin: -1, unacked: 0, segs: 0, timer: false,
          received: 0, started: false, finSent: false };
        out({ flags: 18, seq: t.isn, ack: t.clientNext, mss: peerMss });
        return;
      }
      if (!t) return;
      const base = (t.isn + 1) >>> 0;
      if (mode === 'rx') {
        if (seg.payload.length) { t.clientNext = (seg.seq + seg.payload.length) >>> 0; t.started = true; }
        if (seg.flags & 1) { t.clientNext = (seg.seq + seg.payload.length + 1) >>> 0; out({ flags: 16, seq: (base + total + 1) >>> 0, ack: t.clientNext }); return; }
        if (!seg.payload.length && !(seg.flags & 7) && seg.ack === t.lastAck && seg.window === t.lastWin && t.lastAck !== -1) stats.pureDupAcks++;
        t.lastAck = seg.ack; t.lastWin = seg.window;
        const acked = (seg.ack - base) >>> 0;
        if (acked <= total && acked > t.acked) { t.acked = acked; t.progressMs = card.currentMs; }
        const emit = () => {
          while (t.started && t.sent < total && t.sent - t.acked + Math.min(t.clientMss, total - t.sent) <= t.window) {
            const size = Math.min(t.clientMss, total - t.sent);
            const payload = Array.from({ length: size }, (_, k) => pattern(t.sent + k));
            out({ flags: 24, seq: (base + t.sent) >>> 0, ack: t.clientNext, payload });
            t.sent += size;
          }
          if (t.acked >= total && !t.finSent) { t.finSent = true; out({ flags: 17, seq: (base + total) >>> 0, ack: t.clientNext }); }
        };
        t.window = seg.window;
        emit();
        if (!t.timer && t.started) {
          t.timer = true;
          const rto = () => {
            if (t.acked >= total) return;
            if (card.currentMs - (t.progressMs ?? 0) >= 200 && t.sent > t.acked) { stats.rto++; t.sent = t.acked; t.progressMs = card.currentMs; emit(); }
            card.scheduleCallback(50, rto);
          };
          card.scheduleCallback(50, rto);
        }
        return;
      }
      // tx: sink
      if (seg.flags & 1) { t.clientNext = (seg.seq + seg.payload.length + 1) >>> 0; out({ flags: 17, seq: (t.isn + 1) >>> 0, ack: t.clientNext }); return; }
      if (!seg.payload.length) return;
      const len = seg.payload.length;
      stats.segSizes[len] = (stats.segSizes[len] || 0) + 1;
      const inFlight = (seg.seq + len - t.clientNext) >>> 0;
      if (seg.seq !== t.clientNext) {
        stats.retransmits++;
        out({ flags: 16, seq: (t.isn + 1) >>> 0, ack: t.clientNext });     // immediate dup ACK
        return;
      }
      stats.maxInFlight = Math.max(stats.maxInFlight, inFlight);
      for (let k = 0; k < len; k++) {
        if (seg.payload[k] !== pattern((t.received + k) % chunk)) throw new Error(`tx: byte ${t.received + k} differs`);
      }
      t.received += len;
      t.clientNext = (seg.seq + len) >>> 0;
      t.unacked += len; t.segs++;
      const ackNow = () => { t.unacked = 0; t.segs = 0; t.timerArmed = false; out({ flags: 16, seq: (t.isn + 1) >>> 0, ack: t.clientNext }); };
      const arm = ms => { if (t.timerArmed) return; t.timerArmed = true; const gen = t.gen = (t.gen || 0) + 1;
        card.scheduleCallback(ms, () => { if (t.timerArmed && t.gen === gen && t.unacked) ackNow(); }); };
      if (ackMode === 'now') ackNow();
      else if (ackMode.startsWith('delay:')) { const d = Number(ackMode.slice(6)); const ack = t.clientNext; stats.framesOut++;
        card.schedule(d, buildTcpSegment(t, { flags: 16, seq: (t.isn + 1) >>> 0, ack, window: 64240 })); }
      else if (ackMode === 'win') { if (t.segs >= 2) ackNow(); else arm(200); }
      else if (ackMode === 'linux') { if (t.unacked > peerMss) ackNow(); else arm(40); }
      else throw new Error(`unknown --ack ${ackMode}`);
    };
  };

  // ---- run ----
  let startAt = null, endAt = null, delivered = 0, calls = 0, again = 0;
  const cpuProbes = {
    [syms.START]: ({ card }) => setupPeer(card),
    [syms.T_START]: ctx => { startAt = { cycles: ctx.cycles, ms: ctx.logicalMs }; },
    [syms.T_RET]: ctx => {
      calls++;
      const s = ctx.state, de = s.d * 256 + s.e;
      if (mode === 'rx') {
        if (s.a === 0) for (let k = 0; k < de; k++) {
          const b = ctx.read(syms.BUFFER + k);
          if (b !== pattern(delivered + k)) throw new Error(`rx: byte ${delivered + k} is ${b}, expected ${pattern(delivered + k)}`);
        }
        if (s.a === 0) delivered += de;
        if (delivered >= total && !endAt) endAt = { cycles: ctx.cycles, ms: ctx.logicalMs };
      } else {
        if (s.a === 15) again++;
        else if (s.a !== 0) throw new Error(`tx: SEND returned ${s.a} after ${delivered} bytes`);
        delivered += de;
        if (delivered >= total && !endAt) endAt = { cycles: ctx.cycles, ms: ctx.logicalMs };
      }
    },
    [syms.T_END]: ctx => { if (!endAt) endAt = { cycles: ctx.cycles, ms: ctx.logicalMs }; },
  };
  const scenario = {
    environment: { NET_IP: '192.168.7.2', NET_MASK: '255.255.255.0', NET_GW: '192.168.7.1',
      NET_MAC: '02:80:19:11:22:33', NET_RTL_HW: '1/#300', NET: 'RTL' },
    appDir: 'C:\\NET', files: { 'C:\\NET\\UNETRTL.DLL': fs.readFileSync(dllFile) },
    cpuProbes, pcSample: profileTop ? 1 : 0, pcSampleCycles: true, stepLimit: 2_000_000_000,
  };
  if (mode === 'tx') cpuProbes[syms.START + 3] = ctx => {   // fill the send buffer once
    for (let k = 0; k < chunk; k++) ctx.write(syms.BUFFER + k, pattern(k));
  };
  const r = runExe(path.join(tmp, 'speed.EXE'), '', scenario);
  if (!startAt || !endAt) throw new Error(`incomplete run: exit ${r.exitCode}, ${delivered}/${total} bytes`);
  if (delivered < total) throw new Error(`only ${delivered}/${total} bytes`);
  if (r.badTxChecksums.length) throw new Error(`bad TX checksums: ${JSON.stringify(r.badTxChecksums.slice(0, 3))}`);
  const cycles = endAt.cycles - startAt.cycles, ms = endAt.ms - startAt.ms;
  const seconds = cycles / CPU_HZ + ms / 1000;
  const result = {
    mode, bytes: total, ...(mode === 'rx' ? { buf: bufSize } : { chunk, ack: ackMode, peerMss, slice: slice ?? null }),
    calls, again, ticks: ms, cycles, tPerByte: +(cycles / total).toFixed(1), estKBps: +(total / 1024 / seconds).toFixed(1),
    ...stats, overflow: r.card.stats.overflowEvents || 0,
  };
  // ---- profile: T-states by DLL routine ----
  if (profileTop && r.pcSamples) {
    const routines = Object.entries(dllSyms).filter(([n, a]) => /^[A-Z0-9_]+\.[A-Z0-9_]+$/.test(n) && a < 0x3900)
      .map(([n, a]) => [a + dllBase, n]).sort((x, y) => x[0] - y[0]);
    const byName = {};
    let sum = 0;
    for (const [key, tStates] of r.pcSamples) {
      const pc = key & 0xffff;
      let name = 'consumer/libman';
      if (pc < 0x4000) name = 'cold overlay / DSS';
      else if (pc < 0x8000) {
        let lo = 0, hi = routines.length - 1, best = null;
        while (lo <= hi) { const mid = (lo + hi) >> 1; if (routines[mid][0] <= pc + 15) { best = routines[mid][1]; lo = mid + 1; } else hi = mid - 1; }
        name = best || 'DLL';
      }
      byName[name] = (byName[name] || 0) + tStates; sum += tStates;
    }
    result.profile = Object.entries(byName).sort((a, b) => b[1] - a[1]).slice(0, profileTop)
      .map(([n, v]) => [n, +(v / total).toFixed(2), +(100 * v / sum).toFixed(1)]);
  }
  if (flag('json')) console.log(JSON.stringify(result));
  else {
    const { profile, ...head } = result;
    console.log(Object.entries(head).map(([k, v]) => `${k}=${typeof v === 'object' ? JSON.stringify(v) : v}`).join(' '));
    if (profile) for (const [n, tpb, pct] of profile) console.log(`  ${n.padEnd(32)} ${String(tpb).padStart(7)} T/byte ${String(pct).padStart(5)}%`);
  }
} finally { fs.rmSync(tmp, { recursive: true, force: true }); }
