#!/usr/bin/env node
// Phone Farm web remote: live screens of every phone ADB sees, control of one at a time, and the
// automatic run's status. Video and input go through scrcpy's server on the phone (H.264 decoded in the
// browser with WebCodecs). No npm packages: Node 22 only.
//
//   node server.mjs                 serve on 127.0.0.1:8077 (PORT, HOST to change)
//   node server.mjs set-password    read a login password from stdin and store its scrypt hash
//
// Put it behind HTTPS (Cloudflare Tunnel): WebCodecs needs a secure page (https or localhost).

import http from 'node:http';
import net from 'node:net';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { EventEmitter } from 'node:events';
import { spawn, execFile } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HOME = os.homedir();
const HERE = path.dirname(fileURLToPath(import.meta.url));
const PF_DIR = process.env.PF_DIR || path.join(HOME, 'phone-farm-browse');
const CONFIG = {
  host: process.env.HOST || '127.0.0.1',
  port: Number(process.env.PORT || 8077),
  adb: process.env.ADB || path.join(HOME, '.local/share/rom-profiles/platform-tools/adb'),
  scrcpyServer: process.env.SCRCPY_SERVER || path.join(HERE, 'scrcpy-server'),
  scrcpyVersion: process.env.SCRCPY_VERSION || '5.0.1',
  helperDex: process.env.HELPER_DEX || path.join(PF_DIR, 'Resources/KeyboardReader.dex'),
  phoneFarm: process.env.PHONE_FARM || path.join(PF_DIR, 'PhoneFarm'),
  keyFile: path.join(PF_DIR, 'Resources/ai-key.enc.json'),
  stopFile: path.join(PF_DIR, 'STOP'),
  supervisor: process.env.SUPERVISOR || path.join(HOME, 'phone-farm-supervise.sh'),
  runTmux: process.env.RUN_TMUX || 'phonefarm-browse',
  dataDir: process.env.PF_DATA || path.join(HOME, '.local/share/Phone Farm'),
  runLog: process.env.RUN_LOG || path.join(HOME, 'phone-farm-run-browse.log'),
  authDir: process.env.AUTH_DIR || path.join(HOME, '.config/phone-farm-remote'),
  // Cloudflare Access: with both set, a valid Access login is enough (the password page is skipped).
  accessTeam: process.env.CF_ACCESS_TEAM || '',
  accessAud: process.env.CF_ACCESS_AUD || '',
  requirePassword: process.env.REQUIRE_PASSWORD === '1',
};
const REMOTE_SERVER = '/data/local/tmp/pf-remote-scrcpy.jar';
const REMOTE_HELPER = '/data/local/tmp/pf-remote-helper.dex';
const MODES = {
  thumb: { maxSize: 480, maxFps: 8, bitRate: 450_000, power: false, backlog: 384 << 10 },
  full: { maxSize: 1280, maxFps: 30, bitRate: 4_000_000, power: true, backlog: 3 << 20 },
};
// Progress lines (Vietnamese, from the Swift app) while the phone is typing, posting or switching profile:
// a touch then could post something wrong, so control is refused outright.
const BUSY = /gõ|Đăng|đăng|Posting|Posted|bình luận|ảnh|Gboard|Đã chọn bài|Meta AI|Đang chạy lượt|Đang mở|Đang chuẩn bị|Đang xử lý profile|Profile đã sẵn sàng|Đang dừng|trả lời/;
// A wait keeps the last error in its line ("Lỗi: … Đã bấm Đăng 0 lần … · Đang lướt feed"), which BUSY alone would
// read as posting. These words only appear while the run waits between comments or rests.
const IDLE = /Đang lướt feed|Chờ lượt|lướt feed đến hết lượt|Chờ hết khung|Đang nghỉ|· nghỉ|nghỉ \d+ giờ đến|chờ đến/;

const log = (...parts) => console.log(new Date().toISOString(), ...parts);
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));

function run(file, args, { input, timeout = 15_000, encoding = 'utf8', env } = {}) {
  return new Promise(resolve => {
    const child = execFile(file, args, { timeout, encoding, maxBuffer: 64 << 20, env: env || process.env },
      (error, stdout, stderr) => resolve({ code: error ? (typeof error.code === 'number' ? error.code : 1) : 0, stdout, stderr }));
    if (input !== undefined) child.stdin.end(input);
  });
}
const adb = (args, options) => run(CONFIG.adb, args, options);

// ---------------------------------------------------------------- auth

const authFile = name => path.join(CONFIG.authDir, name);
const sessions = new Map(); // sha256(token) → expiry (ms)
const failures = new Map(); // client address → [timestamps]
const SESSION_DAYS = 30;

function loadSessions() {
  try {
    const saved = JSON.parse(fs.readFileSync(authFile('sessions.json'), 'utf8'));
    for (const [hash, expiry] of Object.entries(saved)) if (expiry > Date.now()) sessions.set(hash, expiry);
  } catch { /* first run */ }
}
function saveSessions() {
  fs.mkdirSync(CONFIG.authDir, { recursive: true, mode: 0o700 });
  fs.writeFileSync(authFile('sessions.json'), JSON.stringify(Object.fromEntries(sessions)), { mode: 0o600 });
}
const tokenHash = token => crypto.createHash('sha256').update(token).digest('hex');

function passwordMatches(password) {
  let stored;
  try { stored = fs.readFileSync(authFile('password'), 'utf8').trim(); } catch { return false; }
  const [kind, salt, hash] = stored.split(':');
  if (kind !== 'scrypt' || !salt || !hash) return false;
  const expected = Buffer.from(hash, 'base64');
  const actual = crypto.scryptSync(String(password), Buffer.from(salt, 'base64'), expected.length);
  return crypto.timingSafeEqual(expected, actual);
}

function clientAddress(req) {
  return String(req.headers['cf-connecting-ip'] || req.socket.remoteAddress || '');
}
function tooManyFailures(req) {
  const recent = (failures.get(clientAddress(req)) || []).filter(time => Date.now() - time < 15 * 60_000);
  failures.set(clientAddress(req), recent);
  return recent.length >= 8;
}
function noteFailure(req) {
  failures.set(clientAddress(req), [...(failures.get(clientAddress(req)) || []), Date.now()]);
}

function cookies(req) {
  const result = {};
  for (const part of String(req.headers.cookie || '').split(';')) {
    const index = part.indexOf('=');
    if (index > 0) result[part.slice(0, index).trim()] = decodeURIComponent(part.slice(index + 1).trim());
  }
  return result;
}

let accessKeys = { keys: new Map(), fetched: 0 };
async function accessUser(req) {
  if (!CONFIG.accessTeam || !CONFIG.accessAud) return null;
  const token = req.headers['cf-access-jwt-assertion'] || cookies(req).CF_Authorization;
  if (!token) return null;
  const [head, body, signature] = String(token).split('.');
  if (!signature) return null;
  try {
    const header = JSON.parse(Buffer.from(head, 'base64url'));
    const payload = JSON.parse(Buffer.from(body, 'base64url'));
    if (header.alg !== 'RS256') return null;
    if (!accessKeys.keys.has(header.kid) || Date.now() - accessKeys.fetched > 3_600_000) {
      const response = await fetch(`https://${CONFIG.accessTeam}/cdn-cgi/access/certs`);
      const { keys = [] } = await response.json();
      accessKeys = { keys: new Map(keys.map(key => [key.kid, crypto.createPublicKey({ key, format: 'jwk' })])), fetched: Date.now() };
    }
    const key = accessKeys.keys.get(header.kid);
    if (!key || !crypto.verify('RSA-SHA256', Buffer.from(`${head}.${body}`), key, Buffer.from(signature, 'base64url'))) return null;
    const audiences = Array.isArray(payload.aud) ? payload.aud : [payload.aud];
    if (!audiences.includes(CONFIG.accessAud) || payload.exp * 1000 < Date.now()
        || payload.iss !== `https://${CONFIG.accessTeam}`) return null;
    return payload.email || payload.sub || 'access';
  } catch { return null; }
}

function passwordUser(req) {
  const token = cookies(req).pf_remote;
  if (!token) return null;
  const expiry = sessions.get(tokenHash(token));
  return expiry && expiry > Date.now() ? 'password' : null;
}

async function authenticate(req) {
  const access = await accessUser(req);
  if (access && !CONFIG.requirePassword) return access;
  const password = passwordUser(req);
  if (CONFIG.requirePassword && CONFIG.accessTeam) return access && password ? access : null;
  return password || access;
}

// Browsers send Origin on POST and WebSocket requests; another site must not drive the phones.
function sameOrigin(req) {
  const origin = req.headers.origin;
  if (!origin) return false;
  try { return new URL(origin).host === req.headers.host; } catch { return false; }
}

// ---------------------------------------------------------------- devices, Phone Farm data

const devices = new Map(); // serial → { serial, state, model, user, lastUser }
let farmData = { names: {}, usernames: {}, labels: {} };

async function pollDevices() {
  const result = await adb(['devices', '-l'], { timeout: 8_000 });
  if (result.code !== 0) return;
  const seen = new Set();
  for (const line of result.stdout.split('\n').slice(1)) {
    const match = line.trim().match(/^(\S+)\s+(\S+)(.*)$/);
    if (!match) continue;
    const [, serial, state, rest] = match;
    seen.add(serial);
    const device = devices.get(serial) || { serial, model: '', user: null, userCheckedAt: 0 };
    if (!device.model) device.model = ((rest.match(/model:(\S+)/) || [])[1] || '').replace(/_/g, ' ');
    const changed = device.state !== state;
    device.state = state;
    devices.set(serial, device);
    if (changed) reconcile(serial);
    // A phone that comes back (USB, reboot) gets its panel turned off again if that was asked.
    if (changed && state === 'device' && screenOff.has(serial)) setTimeout(() => setDisplay(serial, false), 3_000);
  }
  for (const [serial, device] of devices) {
    if (!seen.has(serial) && device.state !== 'offline') {
      device.state = 'offline';
      reconcile(serial);
    }
  }
  const run = runStatus();
  for (const device of devices.values()) {
    if (device.state !== 'device' || romJobs.get(device.serial)?.running || (run?.active && run.serial === device.serial)) continue;
    const listed = profileCache.get(device.serial);
    if (!listed?.pending && Date.now() - (listed?.at || 0) > (listed?.data?.ok === false ? 600_000 : 60_000)) romProfiles(device.serial);
  }
  for (const device of devices.values()) {
    if (device.state !== 'device' || Date.now() - device.userCheckedAt < 10_000) continue;
    device.userCheckedAt = Date.now();
    refreshUser(device);
    if (!device.exactModel) {
      const model = await adb(['-s', device.serial, 'shell', 'getprop', 'ro.product.model'], { timeout: 6_000 });
      if (model.code === 0 && model.stdout.trim()) { device.model = model.stdout.trim(); device.exactModel = true; }
    }
  }
}

async function refreshUser(device) {
  const result = await adb(['-s', device.serial, 'shell', 'am', 'get-current-user'], { timeout: 6_000 });
  const user = Number.parseInt(result.stdout, 10);
  if (result.code === 0 && Number.isInteger(user)) device.user = user;
  return device.user;
}

async function pollFarmData() {
  const script = `
import json, sqlite3, sys
db = sqlite3.connect("file:" + sys.argv[1] + "?mode=ro", uri=True, timeout=3)
out = {"names": dict(db.execute("select serial, name from devices")), "usernames": {}, "labels": {}}
for key, value in db.execute("select key, value from app_settings where key like 'rom.username.%' or key like 'rom.account.%'"):
    if key.startswith("rom.username."): out["usernames"][key[len("rom.username."):]] = value
    else: out["labels"][key[len("rom.account."):]] = value
print(json.dumps(out))`;
  const result = await run('python3', ['-c', script, path.join(CONFIG.dataDir, 'phone-farm.sqlite3')], { timeout: 8_000 });
  if (result.code === 0) {
    try { farmData = JSON.parse(result.stdout); } catch { /* keep the last good read */ }
  }
}

function pidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try { process.kill(pid, 0); return true; } catch (error) { return error.code === 'EPERM'; }
}

/// What the supervisor is doing between PhoneFarm runs ("waiting_adb": the phone is gone and it waits for it).
function supervisorState() {
  try {
    const state = JSON.parse(fs.readFileSync(path.join(PF_DIR, 'supervisor-state.json'), 'utf8'));
    return { state: String(state.state || ''), since: String(state.since || ''), note: String(state.note || '') };
  } catch { return null; }
}

function runStatus() {
  let status;
  try { status = JSON.parse(fs.readFileSync(path.join(CONFIG.dataDir, 'automatic-run-status.json'), 'utf8')); }
  catch { return null; }
  const age = (Date.now() - Date.parse(status.updatedAt)) / 1000;
  const alive = pidAlive(status.pid);
  const active = alive && ['running', 'preparing'].includes(status.phase) && age < 90;
  const profiles = (status.profiles || []).map(profile => ({
    user: profile.user, profileId: profile.profileId, phase: profile.phase, status: profile.status,
    until: profile.until || '', reason: profile.reason || '', failures: profile.failures || 0,
    commentsToday: profile.commentsToday || 0, promotions: profile.promotions || 0, ordinary: profile.ordinary || 0,
    browsedSeconds: profile.browsedSeconds || 0, windowEnds: profile.windowEnds || '',
    account: farmData.usernames[`${status.serial}.${profile.profileId}`] || profile.account || '',
  }));
  return {
    serial: status.serial, active, alive, pid: status.pid, mode: status.mode, minutes: status.minutes,
    turnLabel: status.turnLabel || '', turnEndsAt: active ? status.turnEndsAt || '' : '',
    maxComments: status.maxComments || 0, maxBrowseSeconds: status.maxBrowseSeconds || 0, windowSeconds: status.windowSeconds || 0,
    // A dead process leaves its last phase behind ("running"): report what is true now.
    phase: active ? status.phase : alive ? status.phase : status.phase === 'failed' ? 'failed' : 'stopped',
    progress: active ? status.progress || '' : '', updatedAt: status.updatedAt, users: status.users || [], profiles,
    stopPending: Boolean(pendingStop && alive),
    supervisor: supervisorState(),
  };
}

function lockFor(serial, run = runStatus()) {
  const job = romJobs.get(serial);
  if (job?.running) return { level: 'hard', reason: `${job.title}: ${job.message}` };
  if (!run || !run.active || run.serial !== serial) return { level: 'free' };
  // "Vừa đăng": the minute after Post that keeps Threads open so an upload is not cut short.
  if (BUSY.test(run.progress) && (!IDLE.test(run.progress) || /Vừa đăng/.test(run.progress))) return { level: 'hard', reason: run.progress };
  return { level: 'soft', reason: run.progress || 'Vòng tự động đang chạy' };
}

function accountLabel(serial, profileId) {
  return farmData.usernames[`${serial}.${profileId}`] || farmData.labels[`${serial}.${profileId}`] || '';
}

function accountFor(device, run) {
  if (device.user == null) return '';
  const listed = profileCache.get(device.serial)?.data;
  const profileId = (listed?.ok ? listed.profiles.find(profile => profile.userId === device.user)?.id : null)
    || (run?.serial === device.serial ? run.profiles.find(profile => profile.user === device.user)?.profileId : null);
  return profileId ? accountLabel(device.serial, profileId) : '';
}

// ---------------------------------------------------------------- ROM profiles (through the PhoneFarm CLI)
//
// Switching and creating profiles run the Swift app's own code (`PhoneFarm --rom-switch/--rom-create`):
// proxy tested over HTTPS, no proxy shared between profiles, backup of the current profile, network guard
// verified afterwards. The proxy line goes on stdin only.

const profileCache = new Map(); // serial → { at, data, pending }
const romJobs = new Map(); // serial → { kind, title, running, message, ok, error, startedAt, finishedAt }

function phoneFarm(args, { input = '', timeout = 900_000, onLine } = {}) {
  return new Promise(resolve => {
    const child = spawn(CONFIG.phoneFarm, args, { cwd: PF_DIR, env: { ...process.env, ADB: CONFIG.adb }, stdio: ['pipe', 'pipe', 'pipe'] });
    let stdout = '';
    let stderr = '';
    let partial = '';
    const timer = setTimeout(() => child.kill('SIGINT'), timeout);
    child.stdout.on('data', data => { stdout += data; });
    child.stderr.on('data', data => {
      stderr += data;
      partial += data;
      const lines = partial.split('\n');
      partial = lines.pop();
      for (const line of lines) if (line.trim()) onLine?.(line.trim());
    });
    child.on('error', error => { clearTimeout(timer); resolve({ code: 1, stdout, stderr: String(error.message) }); });
    child.on('close', code => { clearTimeout(timer); resolve({ code, stdout, stderr }); });
    child.stdin.on('error', () => {});
    child.stdin.end(input);
  });
}

function lastJSON(text) {
  for (const line of String(text).trim().split('\n').reverse()) {
    try { return JSON.parse(line); } catch { /* progress or other output */ }
  }
  return null;
}

async function romProfiles(serial, fresh = false) {
  const cached = profileCache.get(serial);
  if (cached?.pending) return cached.pending;
  if (!fresh && cached?.data && Date.now() - cached.at < 20_000) return cached.data;
  const pending = phoneFarm(['--rom-profiles', serial], { timeout: 60_000 }).then(result => {
    const data = lastJSON(result.stdout) || { ok: false, error: (result.stderr.trim().split('\n').pop() || 'Không đọc được danh sách profile.').slice(0, 300) };
    profileCache.set(serial, { at: Date.now(), data });
    return data;
  });
  profileCache.set(serial, { ...cached, pending });
  return pending;
}

function profilesBody(serial, data) {
  if (!data?.ok) return { ok: false, error: data?.error || 'Không đọc được danh sách profile.' };
  return {
    ok: true, activeUser: data.activeUser, maxProfiles: data.maxProfiles, guarded: data.guarded,
    missingApps: data.missingApps || [], appsKnown: data.appsKnown === true,
    profiles: data.profiles.map(profile => ({ ...profile, account: accountLabel(serial, profile.id) })),
  };
}

function romJobSummary(serial) {
  const job = romJobs.get(serial);
  if (!job || (!job.running && Date.now() - job.finishedAt > 10 * 60_000)) return null;
  return { kind: job.kind, title: job.title, running: job.running, ok: job.ok, message: job.message };
}

function startRomJob(serial, kind, title, args, input) {
  if (romJobs.get(serial)?.running) return { status: 409, body: { error: 'Máy này đang có một thao tác khác chưa xong.' } };
  const run = runStatus();
  if (run?.active && run.serial === serial) {
    return { status: 409, body: { error: 'Vòng tự động đang chạy trên máy này. Dừng vòng chạy trước.' } };
  }
  if (devices.get(serial)?.state !== 'device') return { status: 409, body: { error: 'Máy chưa sẵn sàng qua ADB.' } };
  const job = { kind, title, running: true, message: 'Đang bắt đầu…', startedAt: Date.now(), finishedAt: 0 };
  romJobs.set(serial, job);
  log(`[profile] ${serial} ${title}`);
  phoneFarm(args, { input, onLine: line => { job.message = line; } }).then(result => {
    const out = lastJSON(result.stdout);
    job.running = false;
    job.finishedAt = Date.now();
    job.ok = out?.ok === true;
    job.message = job.ok
      ? (out.message || (kind === 'create' ? `Đã tạo và chuyển sang profile mới (user ${out.activeUser})` : `Đã chuyển sang user ${out.activeUser}`))
      : (out?.error || result.stderr.trim().split('\n').pop() || `PhoneFarm thoát mã ${result.code}`);
    log(`[profile] ${serial} ${title}: ${job.message}`);
    const device = devices.get(serial);
    if (device) device.userCheckedAt = 0;
    pollFarmData().finally(() => romProfiles(serial, true));
  });
  return { status: 202, body: { ok: true } };
}

// ---------------------------------------------------------------- scrcpy sessions

const pushed = new Map(); // serial|remote → local mtime
async function ensurePushed(serial, local, remote) {
  const stamp = fs.statSync(local).mtimeMs;
  if (pushed.get(`${serial}|${remote}`) === stamp) return;
  const result = await adb(['-s', serial, 'push', local, remote], { timeout: 30_000 });
  if (result.code !== 0) throw new Error(`adb push: ${(result.stderr || result.stdout).trim()}`);
  pushed.set(`${serial}|${remote}`, stamp);
}

function connectFirst(port, deadline, cancelled) {
  // The forward accepts at once but closes the connection until the server listens: retry until the
  // server's first byte (send_dummy_byte) arrives.
  return new Promise((resolve, reject) => {
    const attempt = () => {
      if (cancelled()) return reject(new Error('cancelled'));
      if (Date.now() > deadline) return reject(new Error('scrcpy không trả lời (quá 10 giây)'));
      const socket = net.connect(port, '127.0.0.1');
      let settled = false;
      const fail = () => {
        if (settled) return;
        settled = true;
        socket.destroy();
        setTimeout(attempt, 150);
      };
      socket.once('data', chunk => {
        if (settled) return;
        settled = true;
        socket.pause();
        socket.removeAllListeners('close');
        socket.removeAllListeners('error');
        if (chunk.length > 1) socket.unshift(chunk.subarray(1));
        resolve(socket);
      });
      socket.once('error', fail);
      socket.once('close', fail);
      setTimeout(fail, 2_000);
    };
    attempt();
  });
}

function connectPlain(port) {
  return new Promise((resolve, reject) => {
    const socket = net.connect(port, '127.0.0.1', () => resolve(socket));
    socket.once('error', reject);
  });
}

class Session {
  constructor(serial, mode) {
    this.serial = serial;
    this.mode = mode;
    this.params = MODES[mode];
    this.closed = false;
    this.meta = null;
    this.config = null;
    this.gop = [];
    this.output = [];
    this.lastReset = 0;
  }

  async start() {
    const scid = crypto.randomInt(1, 0x7fffffff).toString(16).padStart(8, '0');
    // scrcpy deletes its jar from the phone once started, so it is pushed again for every session.
    pushed.delete(`${this.serial}|${REMOTE_SERVER}`);
    await ensurePushed(this.serial, CONFIG.scrcpyServer, REMOTE_SERVER);
    const forward = await adb(['-s', this.serial, 'forward', 'tcp:0', `localabstract:scrcpy_${scid}`]);
    if (forward.code !== 0) throw new Error(`adb forward: ${forward.stderr.trim()}`);
    this.port = Number(forward.stdout.trim());
    const p = this.params;
    const command = [`CLASSPATH=${REMOTE_SERVER}`, 'app_process', '/', 'com.genymobile.scrcpy.Server', CONFIG.scrcpyVersion,
      `scid=${scid}`, 'log_level=info', 'audio=false', 'control=true', 'tunnel_forward=true', 'video_codec=h264',
      `max_size=${p.maxSize}`, `max_fps=${p.maxFps}`, `video_bit_rate=${p.bitRate}`, 'send_device_meta=false',
      'send_dummy_byte=true', `power_on=${p.power}`, 'clipboard_autosync=false', 'cleanup=true'].join(' ');
    this.process = spawn(CONFIG.adb, ['-s', this.serial, 'shell', command], { stdio: ['ignore', 'pipe', 'pipe'] });
    const keep = data => {
      for (const line of String(data).split('\n')) {
        if (!line.trim()) continue;
        this.output.push(line.trim());
        if (this.output.length > 40) this.output.shift();
      }
    };
    this.process.stdout.on('data', keep);
    this.process.stderr.on('data', keep);
    this.process.on('exit', code => this.close(`scrcpy dừng (mã ${code})`));
    this.video = await connectFirst(this.port, Date.now() + 10_000, () => this.closed);
    this.control = await connectPlain(this.port);
    this.control.on('data', () => {}); // device messages (clipboard, UHID): not used
    this.control.on('error', () => this.close('mất kết nối điều khiển'));
    this.control.on('close', () => this.close('mất kết nối điều khiển'));
    this.video.on('error', () => this.close('mất luồng hình'));
    this.video.on('close', () => this.close('mất luồng hình'));
    this.readVideo();
    log(`[session] ${this.serial} ${this.mode} bắt đầu (cổng ${this.port})`);
  }

  readVideo() {
    let chunks = [];
    let length = 0;
    let need = 4;
    let state = 'codec';
    let flags = 0n;
    const take = count => {
      let out;
      if (count === 0) return Buffer.alloc(0);
      if (chunks[0].length >= count) {
        out = chunks[0].subarray(0, count);
        chunks[0] = chunks[0].subarray(count);
        if (!chunks[0].length) chunks.shift();
      } else {
        const all = Buffer.concat(chunks);
        out = all.subarray(0, count);
        chunks = all.length > count ? [all.subarray(count)] : [];
      }
      length -= count;
      return out;
    };
    this.video.on('data', chunk => {
      chunks.push(chunk);
      length += chunk.length;
      while (!this.closed && length >= need) {
        const data = take(need);
        if (state === 'codec') {
          const codec = data.readUInt32BE(0);
          if (codec === 0 || codec === 1) return this.close('điện thoại không mở được luồng hình');
          state = 'header';
          need = 12;
        } else if (state === 'header') {
          if (data.readUInt32BE(0) & 0x80000000) {
            this.onMeta(data.readUInt32BE(4), data.readUInt32BE(8));
          } else {
            flags = data.readBigUInt64BE(0);
            need = data.readUInt32BE(8);
            state = 'payload';
            if (need === 0) { state = 'header'; need = 12; }
          }
        } else {
          const config = (flags >> 62n) & 1n;
          const key = (flags >> 61n) & 1n;
          this.onPacket(config ? 1 : key ? 2 : 3, flags & ((1n << 61n) - 1n), data);
          state = 'header';
          need = 12;
        }
      }
    });
    this.video.resume();
  }

  onMeta(width, height) {
    this.meta = { width, height };
    this.config = null;
    this.gop = [];
    for (const client of this.clients()) {
      client.needsKey = true;
      client.send({ type: 'meta', width, height, mode: this.mode });
    }
  }

  onPacket(kind, pts, data) {
    const header = Buffer.alloc(9);
    header[0] = kind;
    header.writeBigUInt64BE(pts, 1);
    const message = Buffer.concat([header, data]);
    if (kind === 1) {
      this.config = message;
      this.gop = [];
      return;
    }
    if (kind === 2) this.gop = [message];
    else if (this.gop.length) {
      this.gop.push(message);
      if (this.gop.length > 1_200) { this.gop = []; this.requestKeyFrame(); }
    }
    for (const client of this.clients()) {
      if (client.needsKey) {
        if (kind !== 2 || client.ws.backlog > this.params.backlog / 2) continue;
        if (this.config) client.ws.sendBinary(this.config);
        client.ws.sendBinary(message);
        client.needsKey = false;
      } else if (client.ws.backlog > this.params.backlog) {
        // A slow link (phone data, a busy tunnel) skips to the next key frame instead of lagging behind.
        client.needsKey = true;
        this.requestKeyFrame();
      } else {
        client.ws.sendBinary(message);
      }
    }
  }

  join(client) {
    if (!this.meta) return;
    client.send({ type: 'meta', ...this.meta, mode: this.mode });
    if (this.config && this.gop.length) {
      client.ws.sendBinary(this.config);
      for (const packet of this.gop) client.ws.sendBinary(packet);
      client.needsKey = false;
    } else {
      client.needsKey = true;
      if (this.config) this.requestKeyFrame();
    }
  }

  clients() {
    const viewers = viewersFor(this.serial);
    return this.mode === 'full' ? viewers.full : viewers.thumb;
  }

  requestKeyFrame() {
    if (Date.now() - this.lastReset < 2_000) return;
    this.lastReset = Date.now();
    this.write(Buffer.from([17])); // RESET_VIDEO: the encoder restarts with a key frame
  }

  write(buffer) {
    if (this.closed || !this.control || this.control.destroyed) return false;
    this.control.write(buffer);
    return true;
  }

  close(reason) {
    if (this.closed) return;
    this.closed = true;
    this.video?.destroy();
    this.control?.destroy();
    if (this.process && this.process.exitCode === null) this.process.kill('SIGTERM');
    if (this.port) adb(['-s', this.serial, 'forward', '--remove', `tcp:${this.port}`], { timeout: 5_000 });
    log(`[session] ${this.serial} ${this.mode} dừng: ${reason}${this.output.length ? ' · ' + this.output.slice(-3).join(' | ') : ''}`);
    this.endReason = reason;
    const viewers = viewersFor(this.serial);
    if (viewers.session === this) viewers.session = null;
    for (const client of this.clients()) client.send({ type: 'ended', reason });
    setTimeout(() => reconcile(this.serial), 0);
  }
}

// ---------------------------------------------------------------- viewers

const viewers = new Map(); // serial → { thumb: Set, full: Set, session, starting, retryAt, failures, idleTimer }
function viewersFor(serial) {
  if (!viewers.has(serial)) viewers.set(serial, { thumb: new Set(), full: new Set(), session: null, starting: false, retryAt: 0, failures: 0 });
  return viewers.get(serial);
}

function reconcile(serial) {
  const entry = viewersFor(serial);
  const device = devices.get(serial);
  const online = device?.state === 'device';
  const want = !online ? null : entry.full.size ? 'full' : entry.thumb.size ? 'thumb' : null;
  for (const client of entry.thumb) {
    const controlled = entry.full.size > 0;
    if (client.controlled !== controlled) { client.controlled = controlled; client.send({ type: controlled ? 'controlled' : 'released' }); }
    if (!online && client.onlineSent !== false) { client.onlineSent = false; client.send({ type: 'offline', state: device?.state || 'offline' }); }
    if (online) client.onlineSent = true;
  }
  for (const client of entry.full) {
    if (!online && client.onlineSent !== false) { client.onlineSent = false; client.send({ type: 'offline', state: device?.state || 'offline' }); }
    if (online) client.onlineSent = true;
  }
  const session = entry.session;
  if (session && !session.closed && session.mode !== want) {
    // Leaving the page or closing the big screen often comes back at once: keep the stream a moment.
    if (want === null) {
      if (!entry.idleTimer) {
        entry.idleTimer = setTimeout(() => {
          entry.idleTimer = null;
          if (entry.session === session) { session.intentional = true; session.close('không còn ai xem'); }
        }, 12_000);
      }
      return;
    }
    clearTimeout(entry.idleTimer); entry.idleTimer = null;
    session.intentional = true;
    session.close(want === 'full' ? 'chuyển sang điều khiển' : 'thôi điều khiển');
    return;
  }
  clearTimeout(entry.idleTimer); entry.idleTimer = null;
  if (!want || entry.session || entry.starting) return;
  const wait = entry.retryAt - Date.now();
  if (wait > 0) { setTimeout(() => reconcile(serial), wait); return; }
  entry.starting = true;
  const next = new Session(serial, want);
  entry.session = next;
  next.start().then(() => {
    entry.starting = false;
    entry.failures = 0;
    if (next.closed) return reconcile(serial);
    for (const client of next.clients()) next.join(client);
  }).catch(error => {
    entry.starting = false;
    // Closed on purpose while starting (switched to control and back): not a failure.
    if (next.intentional) return reconcile(serial);
    entry.failures += 1;
    entry.retryAt = Date.now() + Math.min(60_000, 3_000 * 2 ** Math.min(entry.failures - 1, 5));
    log(`[session] ${serial} ${want} không mở được: ${error.message} · ${next.output.slice(-3).join(' | ')}`);
    for (const client of next.clients()) client.send({ type: 'error', message: error.message });
    next.close(error.message);
  });
}

// Touch events are played back with the rhythm they had in the browser (its event times), a little
// later than they arrive: a network hiccup would otherwise bunch the moves, and Android would read a
// swipe as slower or faster than it was (pagers then stop between two pages).
const TOUCH_DELAY_MS = 80;

class Client {
  constructor(ws, serial, mode) {
    this.ws = ws;
    this.serial = serial;
    this.mode = mode;
    this.needsKey = true;
    this.override = false;
    this.timelines = new Map(); // pointer → { client, server, last, from, moves }
  }
  send(object) { this.ws.sendText(JSON.stringify(object)); }

  /** Milliseconds to wait before injecting this touch event. */
  touchDelay(pointer, action, time, x, y) {
    const now = performance.now();
    let line = this.timelines.get(pointer);
    if (action === 0 || !line) {
      line = { client: Number.isFinite(time) ? time : null, server: now + TOUCH_DELAY_MS, last: now, from: [x, y], moves: 0, startedAt: now };
      this.timelines.set(pointer, line);
    }
    let at = line.client === null || !Number.isFinite(time) ? now : line.server + (time - line.client);
    at = Math.min(Math.max(at, line.last, now), now + 1_000);
    line.last = at;
    if (action === 2) line.moves += 1;
    if (action === 1 || action === 3) {
      this.timelines.delete(pointer);
      const distance = Math.hypot(x - line.from[0], y - line.from[1]);
      if (distance > 0.02) {
        log(`[input] ${this.serial} vuốt (${line.from.map(v => v.toFixed(2)).join(',')}) → (${x.toFixed(2)},${y.toFixed(2)}) · ${line.moves} bước · ${Math.round(at - line.startedAt - TOUCH_DELAY_MS)} ms`);
      }
    }
    return at - now;
  }
}

// ---------------------------------------------------------------- control

const KEYS = { back: 4, home: 3, recents: 187, power: 26, volup: 24, voldown: 25, wake: 224, paste: 279 };

function keycodeMessage(action, keycode, meta = 0) {
  const buffer = Buffer.alloc(14);
  buffer[0] = 0;
  buffer[1] = action;
  buffer.writeInt32BE(keycode, 2);
  buffer.writeInt32BE(0, 6);
  buffer.writeInt32BE(meta, 10);
  return buffer;
}

function pressKey(session, keycode, meta = 0) {
  session.write(keycodeMessage(0, keycode, meta));
  session.write(keycodeMessage(1, keycode, meta));
}

function position(buffer, offset, session, x, y) {
  const { width, height } = session.meta;
  buffer.writeInt32BE(Math.round(Math.min(1, Math.max(0, Number(x) || 0)) * (width - 1)), offset);
  buffer.writeInt32BE(Math.round(Math.min(1, Math.max(0, Number(y) || 0)) * (height - 1)), offset + 4);
  buffer.writeUInt16BE(width, offset + 8);
  buffer.writeUInt16BE(height, offset + 10);
}

function touchMessage(session, action, pointer, x, y) {
  const buffer = Buffer.alloc(32);
  buffer[0] = 2;
  buffer[1] = action;
  buffer.writeBigInt64BE(BigInt(pointer), 2);
  position(buffer, 10, session, x, y);
  buffer.writeUInt16BE(action === 1 ? 0 : 0xffff, 22);
  buffer.writeInt32BE(0, 24);
  buffer.writeInt32BE(0, 28);
  return buffer;
}

function scrollMessage(session, x, y, dx, dy) {
  const buffer = Buffer.alloc(21);
  buffer[0] = 3;
  position(buffer, 1, session, x, y);
  const fixed = value => Math.max(-0x8000, Math.min(0x7fff, Math.round((Math.max(-16, Math.min(16, Number(value) || 0)) / 16) * 0x8000)));
  buffer.writeInt16BE(fixed(dx), 13);
  buffer.writeInt16BE(fixed(dy), 15);
  buffer.writeInt32BE(0, 17);
  return buffer;
}

function textMessage(text) {
  const data = Buffer.from(text, 'utf8');
  const buffer = Buffer.alloc(5 + data.length);
  buffer[0] = 1;
  buffer.writeUInt32BE(data.length, 1);
  data.copy(buffer, 5);
  return buffer;
}

// Typed text goes through the clipboard of the profile on screen, then Paste: any language, Telex untouched.
async function pasteText(serial, session, text) {
  const device = devices.get(serial);
  const user = device ? await refreshUser(device) : 0;
  await ensurePushed(serial, CONFIG.helperDex, REMOTE_HELPER);
  const encoded = Buffer.from(text, 'utf8').toString('base64');
  const result = await adb(['-s', serial, 'shell', `CLASSPATH=${REMOTE_HELPER} app_process / ClipboardSetter ${encoded} ${user ?? 0}`], { timeout: 15_000 });
  if (!result.stdout.includes('"set"')) throw new Error(`không đặt được clipboard: ${(result.stdout + result.stderr).trim().slice(0, 200)}`);
  pressKey(session, KEYS.paste);
}

async function handleControl(client, message) {
  const entry = viewersFor(client.serial);
  const session = entry.session;
  if (message.type === 'override') {
    client.override = Boolean(message.on);
    return client.send({ type: 'override', on: client.override });
  }
  if (message.type === 'command' && (message.name === 'screen_off' || message.name === 'screen_on')) {
    // Only the panel: allowed even while the run works (nothing on the phone's screen is touched).
    const off = message.name === 'screen_off';
    const ok = await changeScreen(client.serial, off);
    return client.send(ok ? { type: 'screen', off } : { type: 'error', message: `Chưa ${off ? 'tắt' : 'bật'} được màn hình.` });
  }
  if (client.mode !== 'full' || !session || session.closed || session.mode !== 'full' || !session.meta) return;
  const lock = lockFor(client.serial);
  if (lock.level === 'hard' || (lock.level === 'soft' && !client.override)) {
    if (message.type !== 'touch' || message.action === 'down') client.send({ type: 'locked', ...lock });
    return;
  }
  switch (message.type) {
    case 'touch': {
      const action = { down: 0, up: 1, move: 2, cancel: 3 }[message.action];
      if (action === undefined) return;
      const pointer = Number.isInteger(message.id) ? message.id : -2;
      const x = Math.min(1, Math.max(0, Number(message.x) || 0));
      const y = Math.min(1, Math.max(0, Number(message.y) || 0));
      const wait = client.touchDelay(pointer, action, Number(message.t), x, y);
      const inject = () => { if (!session.closed && session.meta) session.write(touchMessage(session, action, pointer, x, y)); };
      if (wait <= 0) inject(); else setTimeout(inject, wait);
      break;
    }
    case 'swipe': {
      // One straight swipe at an even speed (a trackpad's sideways gesture): Android flings to the next page.
      if (client.swiping) return;
      client.swiping = true;
      const clamp = value => Math.min(1, Math.max(0, Number(value) || 0));
      const [x0, y0, x1, y1] = [message.x0, message.y0, message.x1, message.y1].map(clamp);
      const duration = Math.min(800, Math.max(80, Number(message.duration) || 200));
      const steps = 12;
      const pointer = -3; // scrcpy's virtual finger id: never the mouse's -2
      try {
        session.write(touchMessage(session, 0, pointer, x0, y0));
        for (let step = 1; step <= steps; step++) {
          await sleep(duration / steps);
          if (session.closed) return;
          session.write(touchMessage(session, 2, pointer, x0 + (x1 - x0) * step / steps, y0 + (y1 - y0) * step / steps));
        }
        session.write(touchMessage(session, 1, pointer, x1, y1));
        log(`[input] ${client.serial} vuốt bằng trackpad (${x0.toFixed(2)},${y0.toFixed(2)}) → (${x1.toFixed(2)},${y1.toFixed(2)}) · ${duration} ms`);
      } finally {
        client.swiping = false;
      }
      break;
    }
    case 'scroll':
      session.write(scrollMessage(session, message.x, message.y, message.dx, message.dy));
      break;
    case 'key':
      if (Number.isInteger(message.code) && message.code > 0 && message.code < 400) pressKey(session, message.code, message.meta | 0);
      break;
    case 'text': {
      const text = String(message.text || '').slice(0, 2_000);
      if (!text) return;
      // Single keys typed on the screen: plain ASCII goes straight in as key events, the rest is pasted.
      if (!message.paste && /^[\x20-\x7e]{1,300}$/.test(text)) session.write(textMessage(text));
      else await pasteText(client.serial, session, text).catch(error => client.send({ type: 'error', message: error.message }));
      break;
    }
    case 'command': {
      const name = String(message.name);
      if (name === 'back') { session.write(Buffer.from([4, 0])); session.write(Buffer.from([4, 1])); }
      else if (KEYS[name] && name !== 'paste') pressKey(session, KEYS[name]);
      else if (name === 'rotate') session.write(Buffer.from([11]));
      else if (name === 'notifications') session.write(Buffer.from([5]));
      else if (name === 'quick_settings') session.write(Buffer.from([6]));
      else if (name === 'collapse') session.write(Buffer.from([7]));
      else if (name === 'refresh_video') session.requestKeyFrame();
      break;
    }
    default:
      break;
  }
}

// ---------------------------------------------------------------- screen off while running
//
// "Tắt màn hình" turns only the display panel off (DisplayPower helper, the call scrcpy uses for its
// turn-screen-off): Android stays awake (the phone keeps "stay awake while plugged in" on), so the run, the
// web stream and input keep working. scrcpy turns the panel back on whenever one of its sessions ends, and a
// user switch can too, so the wanted state is kept here (and on disk) and applied again every 45 seconds.

const screenOff = new Set(); // serials whose panel should stay off
function loadScreenOff() {
  try { for (const serial of JSON.parse(fs.readFileSync(authFile('screen-off.json'), 'utf8'))) screenOff.add(serial); } catch { /* none */ }
}
function saveScreenOff() {
  fs.mkdirSync(CONFIG.authDir, { recursive: true, mode: 0o700 });
  fs.writeFileSync(authFile('screen-off.json'), JSON.stringify([...screenOff]), { mode: 0o600 });
}

const displayBusy = new Set();
async function setDisplay(serial, on) {
  if (displayBusy.has(serial) || devices.get(serial)?.state !== 'device') return false;
  displayBusy.add(serial);
  try {
    await ensurePushed(serial, CONFIG.helperDex, REMOTE_HELPER);
    const result = await adb(['-s', serial, 'shell', `CLASSPATH=${REMOTE_HELPER} app_process / DisplayPower ${on ? 'on' : 'off'}`], { timeout: 20_000 });
    const ok = result.stdout.includes(`"display":"${on ? 'on' : 'off'}"`);
    if (!ok) log(`[screen] ${serial} chưa ${on ? 'bật' : 'tắt'} được màn hình: ${(result.stdout + result.stderr).trim().slice(0, 200)}`);
    return ok;
  } finally {
    displayBusy.delete(serial);
  }
}

async function changeScreen(serial, off) {
  if (off) screenOff.add(serial); else screenOff.delete(serial);
  saveScreenOff();
  log(`[screen] ${serial} ${off ? 'tắt màn hình (máy vẫn chạy)' : 'bật màn hình'}`);
  const ok = await setDisplay(serial, !off);
  if (!off) await adb(['-s', serial, 'shell', 'input', 'keyevent', 'KEYCODE_WAKEUP'], { timeout: 8_000 });
  return ok;
}

setInterval(() => {
  for (const serial of screenOff) if (devices.get(serial)?.state === 'device') setDisplay(serial, false);
}, 45_000).unref();

// ---------------------------------------------------------------- run control

// The app password, once given and checked, stays in this process's memory only (never on disk), so the
// avatar button and starting the run need no prompt. A restart forgets it; the page asks once again.
let appPassword = null;

/** The password to use: the one sent with the request (checked, then remembered) or the remembered one. */
async function usableAppPassword(sent) {
  if (sent) {
    if (!(await verifyAppPassword(sent))) return null;
    appPassword = sent;
    return sent;
  }
  return appPassword;
}

async function verifyAppPassword(password) {
  const file = JSON.parse(fs.readFileSync(CONFIG.keyFile, 'utf8'));
  const salt = Buffer.from(file.salt, 'base64');
  const sealed = Buffer.from(file.sealed, 'base64');
  const key = await new Promise((resolve, reject) =>
    crypto.pbkdf2(String(password), salt, file.iterations, 32, 'sha256', (error, derived) => error ? reject(error) : resolve(derived)));
  try {
    const decipher = crypto.createDecipheriv('aes-256-gcm', key, sealed.subarray(0, 12));
    decipher.setAuthTag(sealed.subarray(sealed.length - 16));
    decipher.update(sealed.subarray(12, sealed.length - 16));
    decipher.final();
    return true;
  } catch { return false; }
}

async function runnerState() {
  const app = await run('pgrep', ['-f', 'PhoneFarm --rotate-profiles'], { timeout: 5_000 });
  const supervisor = await run('pgrep', ['-f', 'phone-farm-supervise\\.sh'], { timeout: 5_000 });
  return { app: app.code === 0, supervisor: supervisor.code === 0, stopFile: fs.existsSync(CONFIG.stopFile) };
}

/// Set while a stop waits for the comment being typed or sent to finish (then the run stops by itself).
let pendingStop = null;

async function stopRun() {
  const status = runStatus();
  fs.writeFileSync(CONFIG.stopFile, ''); // From now on the supervisor never starts PhoneFarm again.
  if (status?.alive && lockFor(status.serial, status).level === 'hard') {
    pendingStop = { at: Date.now(), pid: status.pid };
    log(`[run] dừng sau khi xong thao tác đang làm: ${status.progress}`);
    return { status: 202, body: { ok: true, pending: true, message: 'Điện thoại đang gõ hoặc đăng một bình luận. Vòng chạy sẽ tự dừng ngay khi xong bình luận này (không cần bấm lại).' } };
  }
  pendingStop = null;
  if (status?.alive) process.kill(status.pid, 'SIGINT');
  // Between two runs the supervisor only sleeps before starting PhoneFarm again: close it.
  else if ((await runnerState()).supervisor) await run('tmux', ['kill-session', '-t', CONFIG.runTmux], { timeout: 5_000 });
  log('[run] dừng vòng chạy từ trang web');
  return { status: 200, body: { ok: true } };
}

/// "Luân phiên nhiều profile" on the profiles picked in the page: each must exist on that phone, be ready and
/// have its own enforced proxy (PhoneFarm checks the same again before it switches anything).
// A stop that waited for a comment: stop as soon as the phone is only browsing or waiting again.
setInterval(() => {
  if (!pendingStop) return;
  const status = runStatus();
  if (!status?.alive || status.pid !== pendingStop.pid) { pendingStop = null; return; }
  if (lockFor(status.serial, status).level === 'hard') return;
  pendingStop = null;
  process.kill(status.pid, 'SIGINT');
  log('[run] đã xong thao tác, dừng vòng chạy');
}, 2_000);

async function startRun(sent, serial, chosen) {
  const users = Array.isArray(chosen) ? chosen.map(Number) : [];
  if (!users.length || users.length > 16 || users.some(user => !Number.isInteger(user) || user < 0) || new Set(users).size !== users.length) {
    return { status: 400, body: { error: 'Chọn ít nhất 1 profile (tối đa 16), mỗi profile một lần.' } };
  }
  if (devices.get(serial)?.state !== 'device') return { status: 404, body: { error: 'Điện thoại này chưa sẵn sàng.' } };
  const password = await usableAppPassword(sent);
  if (!password) return { status: sent ? 403 : 428, body: { error: sent ? 'Sai mật khẩu mở app.' : 'Cần mật khẩu mở app.', needPassword: true } };
  if ([...romJobs.values()].some(job => job.running)) return { status: 409, body: { error: 'Đang đổi hoặc tạo profile, đợi xong rồi chạy.' } };
  const state = await runnerState();
  if (state.app) return { status: 409, body: { error: 'Vòng tự động đang chạy.' } };
  if (state.supervisor && !state.stopFile) return { status: 409, body: { error: 'Supervisor đang chờ chạy lại PhoneFarm.' } };
  const listed = await romProfiles(serial, true);
  if (!listed?.ok) return { status: 409, body: { error: listed?.error || 'Không đọc được danh sách profile.' } };
  const proxies = new Set();
  for (const user of users) {
    const profile = listed.profiles.find(item => item.userId === user);
    if (!profile) return { status: 400, body: { error: `Máy không có profile user ${user}.` } };
    if (!profile.enforced || profile.state !== 'ready') return { status: 400, body: { error: `User ${user} chưa sẵn sàng hoặc chưa có proxy ép tuyến riêng.` } };
    if (proxies.has(profile.proxy)) return { status: 400, body: { error: `User ${user} dùng chung proxy với profile khác.` } };
    proxies.add(profile.proxy);
  }
  await run('tmux', ['kill-session', '-t', CONFIG.runTmux], { timeout: 5_000 });
  // tmux runs the supervisor with these arguments directly (no shell); every one was checked above.
  const created = await run('tmux', ['new-session', '-d', '-s', CONFIG.runTmux, CONFIG.supervisor, serial, ...users.map(String)], { timeout: 5_000 });
  if (created.code !== 0) return { status: 500, body: { error: `tmux: ${created.stderr.trim()}` } };
  await sleep(1_500);
  // The password reaches the supervisor's prompt through a tmux buffer that is deleted right after pasting.
  const buffer = `pfweb${crypto.randomInt(1e9)}`;
  await run('tmux', ['load-buffer', '-b', buffer, '-'], { input: String(password), timeout: 5_000 });
  await run('tmux', ['paste-buffer', '-d', '-b', buffer, '-t', CONFIG.runTmux], { timeout: 5_000 });
  await run('tmux', ['send-keys', '-t', CONFIG.runTmux, 'Enter'], { timeout: 5_000 });
  log(`[run] luân phiên ${users.length} profile (user ${users.join(', ')}) từ trang web`);
  return { status: 200, body: { ok: true } };
}

// ---------------------------------------------------------------- HTTP

const TYPES = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.svg': 'image/svg+xml' };
const SECURITY_HEADERS = {
  'X-Content-Type-Options': 'nosniff',
  'X-Frame-Options': 'DENY',
  'Referrer-Policy': 'no-referrer',
  'Content-Security-Policy': "default-src 'self'; img-src 'self' data: blob:; style-src 'self'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'",
};

function send(res, status, body, headers = {}) {
  res.writeHead(status, { ...SECURITY_HEADERS, 'Cache-Control': 'no-store', ...headers });
  res.end(body);
}
const json = (res, status, object, headers = {}) => send(res, status, JSON.stringify(object), { 'Content-Type': 'application/json; charset=utf-8', ...headers });

function serveFile(res, name) {
  const file = path.join(HERE, 'public', name);
  if (!file.startsWith(path.join(HERE, 'public'))) return send(res, 404, 'not found');
  fs.readFile(file, (error, data) => {
    if (error) return send(res, 404, 'not found');
    send(res, 200, data, { 'Content-Type': TYPES[path.extname(file)] || 'application/octet-stream' });
  });
}

function readBody(req, limit = 64 << 10) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const parts = [];
    req.on('data', chunk => {
      size += chunk.length;
      if (size > limit) { reject(new Error('body too large')); req.destroy(); return; }
      parts.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(parts).toString('utf8')));
    req.on('error', reject);
  });
}

async function readJSON(req) {
  if (!String(req.headers['content-type'] || '').startsWith('application/json')) throw new Error('JSON body expected');
  return JSON.parse(await readBody(req) || '{}');
}

function secureRequest(req) {
  return req.headers['x-forwarded-proto'] === 'https' || Boolean(req.headers['cf-ray']);
}

function stateBody() {
  const run = runStatus();
  const list = [...devices.values()].sort((a, b) => a.serial.localeCompare(b.serial));
  return {
    now: new Date().toISOString(),
    run,
    devices: list.map((device, index) => {
      const entry = viewersFor(device.serial);
      const stored = farmData.names[device.serial];
      return {
        serial: device.serial, number: index + 1, state: device.state, model: device.model,
        name: stored && stored !== device.serial ? stored : '', user: device.user,
        account: accountFor(device, run), lock: lockFor(device.serial, run),
        controlled: entry.full.size > 0, viewers: entry.thumb.size + entry.full.size, job: romJobSummary(device.serial),
        screenOff: screenOff.has(device.serial),
        session: entry.session && !entry.session.closed ? entry.session.mode : null,
      };
    }),
  };
}

async function tailLog(lines) {
  try {
    const handle = await fs.promises.open(CONFIG.runLog, 'r');
    const { size } = await handle.stat();
    const length = Math.min(size, 256 << 10);
    const buffer = Buffer.alloc(length);
    await handle.read(buffer, 0, length, size - length);
    await handle.close();
    return buffer.toString('utf8').split('\n').slice(-lines).join('\n');
  } catch (error) { return `Không đọc được ${CONFIG.runLog}: ${error.message}`; }
}

const server = http.createServer(async (req, res) => {
  try {
    const url = new URL(req.url, 'http://local');
    if (url.pathname === '/healthz') return json(res, 200, { ok: true });
    if (url.pathname === '/login' && req.method === 'GET') return serveFile(res, 'login.html');
    if (['/login.css', '/login.js', '/style.css'].includes(url.pathname)) return serveFile(res, url.pathname.slice(1));
    if (url.pathname === '/login' && req.method === 'POST') {
      if (!sameOrigin(req)) return json(res, 403, { error: 'origin' });
      if (tooManyFailures(req)) return json(res, 429, { error: 'Sai quá nhiều lần, thử lại sau 15 phút.' });
      const body = await readJSON(req);
      if (!passwordMatches(body.password)) {
        noteFailure(req);
        await sleep(600);
        return json(res, 401, { error: 'Sai mật khẩu.' });
      }
      const token = crypto.randomBytes(32).toString('base64url');
      sessions.set(tokenHash(token), Date.now() + SESSION_DAYS * 86_400_000);
      saveSessions();
      const cookie = `pf_remote=${token}; Path=/; HttpOnly; SameSite=Strict; Max-Age=${SESSION_DAYS * 86_400}${secureRequest(req) ? '; Secure' : ''}`;
      return json(res, 200, { ok: true }, { 'Set-Cookie': cookie });
    }
    const user = await authenticate(req);
    if (!user) {
      if (url.pathname.startsWith('/api/')) return json(res, 401, { error: 'login' });
      return send(res, 302, '', { Location: '/login' });
    }
    if (url.pathname === '/logout' && req.method === 'POST') {
      if (!sameOrigin(req)) return json(res, 403, { error: 'origin' });
      const token = cookies(req).pf_remote;
      if (token) { sessions.delete(tokenHash(token)); saveSessions(); }
      return json(res, 200, { ok: true }, { 'Set-Cookie': 'pf_remote=; Path=/; Max-Age=0' });
    }
    if (url.pathname === '/' || url.pathname === '/index.html') return serveFile(res, 'index.html');
    if (url.pathname === '/app.js') return serveFile(res, 'app.js');
    if (url.pathname === '/api/state') return json(res, 200, { ...stateBody(), user, appPasswordKnown: Boolean(appPassword) });
    if (url.pathname === '/api/app-password' && req.method === 'POST') {
      if (!sameOrigin(req)) return json(res, 403, { error: 'origin' });
      if (tooManyFailures(req)) return json(res, 429, { error: 'Sai quá nhiều lần, thử lại sau 15 phút.' });
      const body = await readJSON(req);
      if (!(await usableAppPassword(String(body.password || '')))) { noteFailure(req); return json(res, 403, { error: 'Sai mật khẩu mở app.' }); }
      return json(res, 200, { ok: true });
    }
    if (url.pathname === '/api/log') return send(res, 200, await tailLog(Math.min(2_000, Number(url.searchParams.get('lines')) || 300)), { 'Content-Type': 'text/plain; charset=utf-8' });
    if (url.pathname === '/api/screenshot') {
      const serial = url.searchParams.get('serial');
      if (devices.get(serial)?.state !== 'device') return json(res, 404, { error: 'Máy không sẵn sàng.' });
      const shot = await adb(['-s', serial, 'exec-out', 'screencap', '-p'], { encoding: 'buffer', timeout: 20_000 });
      if (shot.code !== 0 || !shot.stdout.length) return json(res, 500, { error: 'Không chụp được màn hình.' });
      const stamp = new Date().toISOString().replace(/[:.]/g, '-');
      return send(res, 200, shot.stdout, { 'Content-Type': 'image/png', 'Content-Disposition': `attachment; filename="phone-${serial}-${stamp}.png"` });
    }
    if (url.pathname === '/api/profiles' && req.method === 'GET') {
      const serial = url.searchParams.get('serial') || '';
      if (!devices.has(serial)) return json(res, 404, { error: 'Không có máy này.' });
      const run = runStatus();
      const cached = profileCache.get(serial)?.data;
      // During a run the engine is the run's: answer from the last read instead of calling it.
      const data = run?.active && run.serial === serial ? cached : await romProfiles(serial, url.searchParams.get('fresh') === '1');
      return json(res, 200, { ...profilesBody(serial, data), job: romJobSummary(serial), runActive: Boolean(run?.active && run.serial === serial) });
    }
    if (url.pathname === '/api/profile-update' && req.method === 'POST') {
      // AI bio + random avatar on the profile in use (the Mac card's "Đổi ảnh đại diện & Bio").
      if (!sameOrigin(req)) return json(res, 403, { error: 'origin' });
      if (tooManyFailures(req)) return json(res, 429, { error: 'Sai quá nhiều lần, thử lại sau 15 phút.' });
      const body = await readJSON(req);
      const serial = String(body.serial || '');
      if (!devices.has(serial)) return json(res, 404, { error: 'Không có máy này.' });
      const sent = String(body.password || '');
      const password = await usableAppPassword(sent);
      if (!password) {
        if (sent) noteFailure(req);
        return json(res, sent ? 403 : 428, { error: sent ? 'Sai mật khẩu mở app.' : 'Cần mật khẩu mở app.', needPassword: true });
      }
      const result = startRomJob(serial, 'avatar', 'Đổi ảnh đại diện & Bio', ['--update-profile', serial], password + '\n');
      return json(res, result.status, result.body);
    }
    if (url.pathname.startsWith('/api/profiles/') && req.method === 'POST') {
      if (!sameOrigin(req)) return json(res, 403, { error: 'origin' });
      const body = await readJSON(req);
      const serial = String(body.serial || '');
      if (!devices.has(serial)) return json(res, 404, { error: 'Không có máy này.' });
      if (url.pathname === '/api/profiles/switch') {
        const user = Number(body.user);
        if (!Number.isInteger(user) || user < 0) return json(res, 400, { error: 'User không hợp lệ.' });
        const listed = profileCache.get(serial)?.data;
        if (listed?.ok && !listed.profiles.some(profile => profile.userId === user)) return json(res, 400, { error: `Máy không có profile user ${user}.` });
        if (listed?.ok && listed.activeUser === user) return json(res, 400, { error: `Máy đang dùng user ${user}.` });
        const result = startRomJob(serial, 'switch', `Chuyển sang user ${user}`, ['--rom-switch', serial, String(user)], '');
        return json(res, result.status, result.body);
      }
      if (url.pathname === '/api/profiles/delete') {
        // Permanent: only an inactive non-owner profile, after typing its user number (as on the Mac).
        const user = Number(body.user);
        if (!Number.isInteger(user) || user <= 0) return json(res, 400, { error: 'Không xoá được máy gốc (user 0).' });
        if (String(body.confirm ?? '').trim() !== String(user)) return json(res, 400, { error: `Nhập đúng số ${user} để xác nhận xoá.` });
        const run = runStatus();
        if (run?.active && run.serial === serial) return json(res, 409, { error: 'Vòng tự động đang chạy trên máy này. Dừng vòng chạy trước.' });
        if (romJobs.get(serial)?.running) return json(res, 409, { error: 'Máy này đang có một thao tác khác chưa xong.' });
        const listed = await romProfiles(serial, true);
        if (!listed?.ok) return json(res, 409, { error: listed?.error || 'Không đọc được danh sách profile.' });
        const target = listed.profiles.find(profile => profile.userId === user);
        if (!target) return json(res, 400, { error: `Máy không có profile user ${user}.` });
        if (listed.activeUser === user) return json(res, 400, { error: `Máy đang dùng user ${user}; chuyển sang profile khác trước khi xoá.` });
        const result = startRomJob(serial, 'delete', `Xoá profile user ${user}`, ['--rom-delete', serial, String(user), target.id], '');
        return json(res, result.status, result.body);
      }
      if (url.pathname === '/api/profiles/proxy') {
        // A new proxy for an existing profile (the Mac sheet's "Thay proxy"): tested over HTTPS before it is saved.
        const user = Number(body.user);
        if (!Number.isInteger(user) || user < 0) return json(res, 400, { error: 'User không hợp lệ.' });
        const proxy = String(body.proxy || '').split(/\r?\n/)[0].trim();
        if (!proxy || proxy.length > 2_000) return json(res, 400, { error: 'Dán proxy dạng host:port:username:password.' });
        const listed = profileCache.get(serial)?.data;
        if (listed?.ok && !listed.profiles.some(profile => profile.userId === user)) return json(res, 400, { error: `Máy không có profile user ${user}.` });
        const result = startRomJob(serial, 'proxy', `Đổi proxy user ${user}`, ['--rom-set-proxy', serial, String(user)], proxy + '\n');
        return json(res, result.status, result.body);
      }
      if (url.pathname === '/api/profiles/install-apps') {
        // The Mac card's "Cài Gboard, Threads & Instagram": APKs from the bundles, into the profile in use.
        const result = startRomJob(serial, 'apps', 'Cài Gboard, Threads & Instagram', ['--install-apps', serial], '');
        return json(res, result.status, result.body);
      }
      if (url.pathname === '/api/profiles/usb') {
        // Only through the USB cable and this computer: the phone's firewall rejects every packet that does not take the cable.
        const user = Number(body.user);
        if (!Number.isInteger(user) || user <= 0) return json(res, 400, { error: 'User không hợp lệ.' });
        if (typeof body.enabled !== 'boolean') return json(res, 400, { error: 'Thiếu trạng thái bật/tắt.' });
        const listed = profileCache.get(serial)?.data;
        if (listed?.ok && !listed.profiles.some(profile => profile.userId === user)) return json(res, 400, { error: `Máy không có profile user ${user}.` });
        const result = startRomJob(serial, 'usb', `${body.enabled ? 'Bật' : 'Tắt'} chế độ chỉ qua cáp USB cho user ${user}`,
          ['--rom-usb', serial, String(user), body.enabled ? 'on' : 'off'], '');
        return json(res, result.status, result.body);
      }
      if (url.pathname === '/api/profiles/create') {
        const proxy = String(body.proxy || '').split(/\r?\n/)[0].trim();
        const name = String(body.name || '').trim().slice(0, 40);
        const label = String(body.label || '').trim().slice(0, 120);
        if (!proxy || proxy.length > 2_000) return json(res, 400, { error: 'Dán proxy dạng host:port:username:password.' });
        const result = startRomJob(serial, 'create', 'Tạo profile mới', ['--rom-create', serial, name, label], proxy + '\n');
        return json(res, result.status, result.body);
      }
    }
    if (url.pathname.startsWith('/api/run/') && req.method === 'POST') {
      if (!sameOrigin(req)) return json(res, 403, { error: 'origin' });
      if (url.pathname === '/api/run/stop') { const result = await stopRun(); return json(res, result.status, result.body); }
      if (url.pathname === '/api/run/start') {
        if (tooManyFailures(req)) return json(res, 429, { error: 'Sai quá nhiều lần, thử lại sau 15 phút.' });
        const body = await readJSON(req);
        const result = await startRun(String(body.password || ''), String(body.serial || ''), body.users);
        if (result.status === 403) noteFailure(req);
        return json(res, result.status, result.body);
      }
    }
    return send(res, 404, 'not found');
  } catch (error) {
    log('[http]', error);
    return json(res, 500, { error: error.message });
  }
});

// ---------------------------------------------------------------- WebSocket (RFC 6455, no extensions)

class WebSocketConnection extends EventEmitter {
  constructor(socket) {
    super();
    this.socket = socket;
    this.buffer = Buffer.alloc(0);
    this.fragments = [];
    this.closed = false;
    socket.setNoDelay(true);
    socket.on('data', data => this.onData(data));
    socket.on('close', () => this.finish());
    socket.on('error', () => this.finish());
  }
  get backlog() { return this.socket.writableLength; }
  onData(data) {
    this.buffer = this.buffer.length ? Buffer.concat([this.buffer, data]) : data;
    for (;;) {
      const b = this.buffer;
      if (b.length < 2) return;
      const fin = (b[0] & 0x80) !== 0;
      const opcode = b[0] & 0x0f;
      if (!(b[1] & 0x80)) return this.close(1002);
      let length = b[1] & 0x7f;
      let offset = 2;
      if (length === 126) { if (b.length < 4) return; length = b.readUInt16BE(2); offset = 4; }
      else if (length === 127) { if (b.length < 10) return; const big = b.readBigUInt64BE(2); if (big > 1_000_000n) return this.close(1009); length = Number(big); offset = 10; }
      if (length > 1_000_000) return this.close(1009);
      if (b.length < offset + 4 + length) return;
      const mask = b.subarray(offset, offset + 4);
      const payload = Buffer.from(b.subarray(offset + 4, offset + 4 + length));
      for (let index = 0; index < payload.length; index++) payload[index] ^= mask[index & 3];
      this.buffer = b.subarray(offset + 4 + length);
      this.onFrame(fin, opcode, payload);
      if (this.closed) return;
    }
  }
  onFrame(fin, opcode, payload) {
    if (opcode === 8) return this.close(1000);
    if (opcode === 9) return this.sendFrame(10, payload);
    if (opcode === 10) return;
    if (opcode === 0) {
      this.fragments.push(payload);
      if (!fin) return;
      payload = Buffer.concat(this.fragments);
      opcode = this.fragmentOpcode;
      this.fragments = [];
    } else if (!fin) {
      this.fragmentOpcode = opcode;
      this.fragments = [payload];
      return;
    }
    if (opcode === 1) this.emit('text', payload.toString('utf8'));
  }
  sendFrame(opcode, payload) {
    if (this.closed || this.socket.destroyed) return false;
    const length = payload.length;
    let header;
    if (length < 126) header = Buffer.from([0x80 | opcode, length]);
    else if (length < 65_536) { header = Buffer.alloc(4); header[0] = 0x80 | opcode; header[1] = 126; header.writeUInt16BE(length, 2); }
    else { header = Buffer.alloc(10); header[0] = 0x80 | opcode; header[1] = 127; header.writeBigUInt64BE(BigInt(length), 2); }
    this.socket.cork();
    this.socket.write(header);
    this.socket.write(payload);
    this.socket.uncork();
    return true;
  }
  sendText(text) { return this.sendFrame(1, Buffer.from(text, 'utf8')); }
  sendBinary(buffer) { return this.sendFrame(2, buffer); }
  close(code = 1000) {
    if (this.closed) return;
    const payload = Buffer.alloc(2);
    payload.writeUInt16BE(code);
    this.sendFrame(8, payload);
    this.closed = true;
    this.socket.end();
    setTimeout(() => this.socket.destroy(), 1_000).unref();
    this.finish();
  }
  finish() {
    if (this.done) return;
    this.done = true;
    this.closed = true;
    this.emit('close');
  }
}

const sockets = new Set();
server.on('upgrade', async (req, socket, head) => {
  const reject = status => { socket.end(`HTTP/1.1 ${status}\r\nConnection: close\r\n\r\n`); };
  try {
    const url = new URL(req.url, 'http://local');
    if (url.pathname !== '/ws' || String(req.headers.upgrade).toLowerCase() !== 'websocket') return reject('404 Not Found');
    if (!sameOrigin(req)) return reject('403 Forbidden');
    if (!(await authenticate(req))) return reject('401 Unauthorized');
    const serial = url.searchParams.get('serial') || '';
    const mode = url.searchParams.get('mode') === 'full' ? 'full' : 'thumb';
    if (!/^[\w.:-]{1,64}$/.test(serial)) return reject('400 Bad Request');
    const key = req.headers['sec-websocket-key'];
    if (!key) return reject('400 Bad Request');
    const accept = crypto.createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`);
    const ws = new WebSocketConnection(socket);
    sockets.add(ws);
    if (head?.length) ws.onData(head);
    const client = new Client(ws, serial, mode);
    const entry = viewersFor(serial);
    entry[mode].add(client);
    ws.on('text', text => {
      let message;
      try { message = JSON.parse(text); } catch { return; }
      handleControl(client, message).catch(error => client.send({ type: 'error', message: error.message }));
    });
    ws.on('close', () => {
      sockets.delete(ws);
      entry[mode].delete(client);
      reconcile(serial);
    });
    const device = devices.get(serial);
    if (device?.state !== 'device') client.send({ type: 'offline', state: device?.state || 'offline' });
    if (mode === 'thumb' && entry.full.size) { client.controlled = true; client.send({ type: 'controlled' }); }
    if (entry.session && !entry.session.closed && entry.session.mode === mode) entry.session.join(client);
    reconcile(serial);
  } catch (error) {
    log('[ws]', error);
    reject('500 Internal Server Error');
  }
});

// Cloudflare closes quiet WebSockets after ~100 s; a thumbnail waiting while another page controls the phone is quiet.
setInterval(() => { for (const ws of sockets) ws.sendFrame(9, Buffer.alloc(0)); }, 30_000).unref();

// ---------------------------------------------------------------- main

async function setPassword() {
  const input = await new Promise(resolve => {
    let data = '';
    process.stdin.setEncoding('utf8');
    process.stdin.on('data', chunk => { data += chunk; });
    process.stdin.on('end', () => resolve(data));
  });
  const password = input.split('\n')[0];
  if (password.length < 10) { console.error('Mật khẩu cần ít nhất 10 ký tự.'); process.exit(1); }
  const salt = crypto.randomBytes(16);
  const hash = crypto.scryptSync(password, salt, 32);
  fs.mkdirSync(CONFIG.authDir, { recursive: true, mode: 0o700 });
  fs.writeFileSync(authFile('password'), `scrypt:${salt.toString('base64')}:${hash.toString('base64')}\n`, { mode: 0o600 });
  fs.rmSync(authFile('sessions.json'), { force: true }); // a new password signs everyone out
  console.log('Đã lưu mật khẩu đăng nhập (chỉ lưu bản băm).');
}

if (process.argv[2] === 'set-password') {
  await setPassword();
  process.exit(0);
}

for (const [name, file] of [['scrcpy-server', CONFIG.scrcpyServer], ['ADB', CONFIG.adb]]) {
  if (!fs.existsSync(file)) { console.error(`Thiếu ${name}: ${file}`); process.exit(1); }
}
if (!fs.existsSync(authFile('password')) && !(CONFIG.accessTeam && CONFIG.accessAud)) {
  console.error('Chưa có mật khẩu đăng nhập: chạy `node server.mjs set-password` trước.');
  process.exit(1);
}
loadSessions();
loadScreenOff();
await pollFarmData();
await pollDevices();
setInterval(() => pollDevices().catch(error => log('[devices]', error.message)), 3_000);
setInterval(() => pollFarmData().catch(error => log('[farm]', error.message)), 30_000);
server.listen(CONFIG.port, CONFIG.host, () => log(`Phone Farm web remote: http://${CONFIG.host}:${CONFIG.port}`));
for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    for (const entry of viewers.values()) entry.session?.close('máy chủ web dừng');
    setTimeout(() => process.exit(0), 300);
  });
}
