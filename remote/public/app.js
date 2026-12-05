// Phone Farm web remote, browser side: a grid of live phone screens (small scrcpy streams), one phone
// controlled in the big screen, and the automatic run's status.

const $ = selector => document.querySelector(selector);
const svg = body => `<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">${body}</svg>`;
const ICONS = {
  close: svg('<path d="M6 6l12 12M18 6L6 18"/>'),
  lock: svg('<rect x="5" y="11" width="14" height="9" rx="2"/><path d="M8 11V8a4 4 0 0 1 8 0v3"/>'),
  moon: svg('<path d="M20 14.5A8 8 0 1 1 9.5 4a6.5 6.5 0 0 0 10.5 10.5z"/>'),
  userCircle: svg('<circle cx="12" cy="12" r="9"/><circle cx="12" cy="10" r="3"/><path d="M6.6 18.4a6.5 6.5 0 0 1 10.8 0"/>'),
  pointer: svg('<path d="M9 3v10l-2.5-2.2a1.6 1.6 0 0 0-2.3 2.2L9 19h8l1.5-6.5a2 2 0 0 0-1.4-2.4L13 9V5a2 2 0 0 0-4 0"/>'),
  phone: svg('<rect x="7" y="2.5" width="10" height="19" rx="2"/><path d="M11 18.5h2"/>'),
  wake: svg('<circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/>'),
  power: svg('<path d="M12 3v8"/><path d="M6.3 7.3a8 8 0 1 0 11.4 0"/>'),
  rotate: svg('<path d="M20 11a8 8 0 1 0-2.3 5.7"/><path d="M20 4v7h-7"/>'),
  bell: svg('<path d="M6 16V11a6 6 0 0 1 12 0v5l1.5 2h-15z"/><path d="M10 20a2 2 0 0 0 4 0"/>'),
  sliders: svg('<path d="M4 7h10M18 7h2M4 17h4M12 17h8"/><circle cx="16" cy="7" r="2"/><circle cx="10" cy="17" r="2"/>'),
  volUp: svg('<path d="M4 10v4h3l5 4V6L7 10z"/><path d="M16 9.5a4 4 0 0 1 0 5M18.5 7a7.5 7.5 0 0 1 0 10"/>'),
  volDown: svg('<path d="M4 10v4h3l5 4V6L7 10z"/><path d="M16 9.5a4 4 0 0 1 0 5"/>'),
  camera: svg('<path d="M4 8h3l2-2.5h6L17 8h3v11H4z"/><circle cx="12" cy="13" r="3.5"/>'),
  refresh: svg('<path d="M4 12a8 8 0 0 1 14-5.3L20 8"/><path d="M20 4v4h-4"/><path d="M20 12a8 8 0 0 1-14 5.3L4 16"/><path d="M4 20v-4h4"/>'),
  keyboard: svg('<rect x="2.5" y="6" width="19" height="12" rx="2"/><path d="M6 10h.01M10 10h.01M14 10h.01M18 10h.01M7 14h10"/>'),
  back: svg('<path d="M15 5l-7 7 7 7"/>'),
  home: svg('<circle cx="12" cy="12" r="6.5"/>'),
  recents: svg('<path d="M5 7h14M5 12h14M5 17h14"/>'),
};

const ui = {
  grid: $('#grid'), count: $('#count'), run: $('#run'), runButton: $('#runButton'),
  control: $('#control'), frame: $('#frame'), screen: $('#screen'), screenStatus: $('#screenStatus'), keys: $('#keys'),
  title: $('#controlTitle'), info: $('#controlInfo'), lockBanner: $('#lockBanner'),
  actions: $('#actions'), nav: $('#nav'), textForm: $('#textForm'), textInput: $('#textInput'),
  logPanel: $('#logPanel'), logText: $('#logText'),
  runBoard: $('#runBoard'), runBoardTitle: $('#runBoardTitle'), runBoardRules: $('#runBoardRules'), runRows: $('#runRows'),
  runDialog: $('#runDialog'), runForm: $('#runForm'), runDevice: $('#runDevice'), runDeviceField: $('#runDeviceField'),
  runChoices: $('#runChoices'), runPassword: $('#runPassword'), runPasswordField: $('#runPasswordField'),
  runError: $('#runError'), runSubmit: $('#runSubmit'),
  profileSelect: $('#profileSelect'), switchProfile: $('#switchProfile'), deleteProfile: $('#deleteProfile'),
  newProfile: $('#newProfile'), profileNote: $('#profileNote'), changeProxy: $('#changeProxy'), usbMode: $('#usbMode'), installApps: $('#installApps'),
  proxyDialog: $('#proxyDialog'), proxyForm: $('#proxyForm'), proxyError: $('#proxyError'), proxyTarget: $('#proxyTarget'),
  createDialog: $('#createDialog'), createForm: $('#createForm'), createError: $('#createError'),
};
const state = { devices: [], run: null, selected: null, control: null, override: false, tiles: new Map(), logTimer: null };
const webCodecs = 'VideoDecoder' in window && 'EncodedVideoChunk' in window;

async function api(path, options = {}) {
  const response = await fetch(path, { credentials: 'same-origin', ...options });
  if (response.status === 401) {
    location.href = '/login';
    throw new Error('login');
  }
  return response;
}
const postJSON = (path, body) => api(path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body || {}) });

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

// ------------------------------------------------------------------ H.264 stream from the server

function avcCodec(bytes) {
  const hex = value => value.toString(16).padStart(2, '0');
  for (let index = 0; index + 6 < bytes.length; index++) {
    if (bytes[index] === 0 && bytes[index + 1] === 0 && bytes[index + 2] === 1 && (bytes[index + 3] & 0x1f) === 7) {
      return `avc1.${hex(bytes[index + 4])}${hex(bytes[index + 5])}${hex(bytes[index + 6])}`;
    }
  }
  return null;
}

class Stream {
  constructor(serial, mode, canvas, onEvent) {
    this.serial = serial;
    this.mode = mode;
    this.canvas = canvas;
    this.context = canvas.getContext('2d', { alpha: false });
    this.onEvent = onEvent;
    this.active = true;
    this.attempt = 0;
    this.config = null;
    this.keyed = false;
    this.connect();
  }

  connect() {
    if (!this.active) return;
    const scheme = location.protocol === 'https:' ? 'wss' : 'ws';
    const socket = new WebSocket(`${scheme}://${location.host}/ws?serial=${encodeURIComponent(this.serial)}&mode=${this.mode}`);
    socket.binaryType = 'arraybuffer';
    this.socket = socket;
    socket.onopen = () => { this.attempt = 0; };
    socket.onmessage = event => {
      if (typeof event.data === 'string') {
        let message;
        try { message = JSON.parse(event.data); } catch { return; }
        if (message.type === 'meta') {
          this.canvas.width = message.width;
          this.canvas.height = message.height;
        }
        this.onEvent(message);
      } else {
        this.packet(new Uint8Array(event.data));
      }
    };
    socket.onclose = () => {
      this.closeDecoder();
      if (!this.active) return;
      this.onEvent({ type: 'disconnected' });
      const delay = Math.min(15_000, 600 * 2 ** this.attempt++);
      setTimeout(() => this.connect(), delay);
    };
  }

  packet(bytes) {
    const kind = bytes[0];
    const timestamp = Number(new DataView(bytes.buffer, bytes.byteOffset + 1, 8).getBigUint64(0));
    const data = bytes.subarray(9);
    if (kind === 1) {
      this.config = data.slice();
      this.configure();
      return;
    }
    if (!this.decoder || this.decoder.state !== 'configured') return;
    if (kind === 2) {
      // Key frames carry the SPS/PPS in front (Annex B), as WebCodecs expects without a description.
      const merged = new Uint8Array(this.config.length + data.length);
      merged.set(this.config);
      merged.set(data, this.config.length);
      this.decode('key', timestamp, merged);
      this.keyed = true;
    } else if (this.keyed) {
      if (this.decoder.decodeQueueSize > 24) {
        // Too far behind (a slow computer): wait for the next key frame instead of piling up latency.
        this.keyed = false;
        this.onEvent({ type: 'behind' });
        return;
      }
      this.decode('delta', timestamp, data);
    }
  }

  decode(type, timestamp, data) {
    try {
      this.decoder.decode(new EncodedVideoChunk({ type, timestamp, data }));
    } catch (error) {
      console.warn('decode', error);
      this.configure();
    }
  }

  configure() {
    this.closeDecoder();
    const codec = this.config && avcCodec(this.config);
    if (!codec || !webCodecs) return;
    this.decoder = new VideoDecoder({
      output: frame => this.draw(frame),
      error: error => { console.warn('decoder', error); setTimeout(() => this.configure(), 0); },
    });
    this.decoder.configure({ codec, optimizeForLatency: true });
    this.keyed = false;
  }

  draw(frame) {
    if (this.canvas.width !== frame.displayWidth || this.canvas.height !== frame.displayHeight) {
      this.canvas.width = frame.displayWidth;
      this.canvas.height = frame.displayHeight;
    }
    this.context.drawImage(frame, 0, 0, this.canvas.width, this.canvas.height);
    frame.close();
    this.onEvent({ type: 'frame' });
  }

  closeDecoder() {
    if (this.decoder && this.decoder.state !== 'closed') {
      try { this.decoder.close(); } catch { /* already closed */ }
    }
    this.decoder = null;
    this.keyed = false;
  }

  send(message) {
    if (this.socket?.readyState === WebSocket.OPEN) this.socket.send(JSON.stringify(message));
  }

  close() {
    this.active = false;
    this.closeDecoder();
    this.socket?.close();
  }
}

// ------------------------------------------------------------------ grid of phones

function stateText(device) {
  if (device.state === 'unauthorized') return 'Chưa cho phép gỡ lỗi USB';
  if (device.state === 'offline') return 'Mất kết nối';
  if (device.state !== 'device') return device.state;
  return '';
}

function makeTile(serial) {
  const tile = element('button', 'tile');
  tile.type = 'button';
  const head = element('span', 'tile-head');
  const number = element('span', 'tile-number');
  const model = element('span', 'tile-model');
  const lock = element('span', 'tile-lock');
  lock.innerHTML = ICONS.lock;
  lock.hidden = true;
  const moon = element('span', 'tile-moon');
  moon.innerHTML = ICONS.moon;
  moon.hidden = true;
  moon.title = 'Màn hình đang tắt, máy vẫn chạy';
  head.append(number, model, moon, lock);
  const screen = element('span', 'tile-screen');
  const canvas = element('canvas');
  const overlay = element('span', 'tile-overlay');
  screen.append(canvas, overlay);
  const caption = element('span', 'tile-caption');
  tile.append(head, screen, caption);
  tile.addEventListener('click', () => select(serial));
  const entry = { serial, tile, number, model, lock, moon, screen, canvas, overlay, caption, stream: null, controlled: false, offline: false, frames: false, error: '' };
  state.tiles.set(serial, entry);
  return entry;
}

function tileEvent(entry, event) {
  switch (event.type) {
    case 'meta': entry.screen.style.aspectRatio = `${event.width} / ${event.height}`; break;
    case 'frame': if (!entry.frames) { entry.frames = true; entry.error = ''; renderOverlay(entry); } return;
    case 'controlled': entry.controlled = true; entry.frames = false; break;
    case 'released': entry.controlled = false; break;
    case 'offline': entry.offline = true; entry.frames = false; break;
    case 'ended': case 'disconnected': entry.frames = false; break;
    case 'error': entry.error = event.message; entry.frames = false; break;
    default: return;
  }
  renderOverlay(entry);
}

function renderOverlay(entry) {
  const device = state.devices.find(item => item.serial === entry.serial);
  const offline = device ? device.state !== 'device' : entry.offline;
  const controlled = entry.controlled || device?.controlled;
  entry.tile.classList.toggle('offline', offline);
  entry.tile.classList.toggle('controlled', Boolean(controlled) && !offline);
  let content = null;
  if (offline) content = [ICONS.phone, stateText(device || { state: 'offline' })];
  else if (controlled) content = [ICONS.pointer, 'Đang điều khiển'];
  else if (!webCodecs) content = [ICONS.phone, 'Trình duyệt chưa hỗ trợ xem hình (cần Chrome, Edge hoặc Safari mới, qua HTTPS)'];
  else if (entry.error) content = [ICONS.phone, entry.error];
  else if (!entry.frames) content = [ICONS.phone, 'Đang tải hình…'];
  entry.overlay.hidden = !content;
  if (content) {
    entry.overlay.innerHTML = content[0];
    entry.overlay.append(element('span', '', content[1]));
  }
}

function renderGrid() {
  const visible = new Set();
  for (const device of state.devices) {
    visible.add(device.serial);
    const entry = state.tiles.get(device.serial) || makeTile(device.serial);
    if (!entry.tile.isConnected || entry.tile.parentElement !== ui.grid) ui.grid.append(entry.tile);
    entry.number.textContent = String(device.number);
    entry.model.textContent = device.name || device.model || device.serial;
    entry.tile.title = `${device.name || device.model} · ${device.serial}`;
    const busy = device.lock?.level === 'hard';
    entry.lock.hidden = !busy && device.lock?.level !== 'soft';
    entry.moon.hidden = !device.screenOff;
    entry.tile.classList.toggle('busy', busy);
    entry.tile.classList.toggle('selected', state.selected === device.serial);
    const profile = device.user != null ? `user ${device.user}` : '';
    entry.caption.textContent = [profile, device.account].filter(Boolean).join(' · ') || stateText(device) || ' ';
    entry.offline = device.state !== 'device';
    if (webCodecs && !document.hidden && !entry.stream) {
      entry.stream = new Stream(device.serial, 'thumb', entry.canvas, event => tileEvent(entry, event));
    }
    renderOverlay(entry);
  }
  for (const [serial, entry] of state.tiles) {
    if (visible.has(serial)) continue;
    entry.stream?.close();
    entry.tile.remove();
    state.tiles.delete(serial);
  }
  for (const node of [...ui.grid.children]) if (!node.classList.contains('tile')) node.remove();
  if (!state.devices.length) ui.grid.append(element('p', 'empty', 'Chưa thấy điện thoại nào qua ADB.'));
  const online = state.devices.filter(device => device.state === 'device').length;
  ui.count.innerHTML = ICONS.phone;
  ui.count.append(document.createTextNode(String(online)));
}

// ------------------------------------------------------------------ run status

const PHASES = { running: ['Đang chạy', 'on'], preparing: ['Đang chuẩn bị', 'warn'], stopped: ['Đã dừng', ''], failed: ['Dừng vì lỗi', 'bad'] };

function clock(iso) {
  const date = new Date(iso);
  if (!iso || Number.isNaN(date.getTime())) return '';
  const time = date.toLocaleTimeString('vi-VN', { hour: '2-digit', minute: '2-digit', hour12: false });
  return date.toDateString() === new Date().toDateString() ? time : `${time} ${date.getDate()}/${date.getMonth() + 1}`;
}

/// One profile's state in words and a tone: running, waiting for its turn, resting until when, or needs a look.
/// A stopped run keeps only what is still true: a rest or a lock that has not ended, and profiles turned off.
function profileState(profile, run) {
  const until = clock(profile.until);
  const ahead = profile.until && Date.parse(profile.until) > Date.now();
  if (!run.active) {
    if (profile.phase === 'resting' && ahead) return [`Nghỉ đến ${until}`, 'rest'];
    if (profile.phase === 'locked') return [ahead ? `Cần kiểm tra · khoá đến ${until}` : 'Cần kiểm tra · lỗi ở lần chạy trước', 'bad'];
    if (profile.phase === 'disabled') return ['Cần kiểm tra · đã tắt sau nhiều lần lỗi', 'bad'];
    return ['Đã dừng', ''];
  }
  switch (profile.phase) {
    case 'active': return [run.turnEndsAt ? `Đang chạy · hết lượt ${clock(run.turnEndsAt)}` : 'Đang chạy', 'on'];
    case 'preparing': return ['Đang chuẩn bị (đổi profile, kiểm tra proxy)', 'warn'];
    case 'ready': return ['Chờ lượt · đã đến hạn', ''];
    case 'waiting': return [`Chờ lượt · bình luận tiếp lúc ${until}`, ''];
    case 'resting': return [`Nghỉ đến ${until}`, 'rest'];
    case 'locked': return [`Cần kiểm tra · thử lại lúc ${until}`, 'bad'];
    case 'disabled': return ['Cần kiểm tra · đã tắt sau nhiều lần lỗi', 'bad'];
    default: return [profile.status || profile.phase || '', ''];
  }
}

function renderRun() {
  const run = state.run;
  ui.run.replaceChildren();
  const waitingAdb = run?.supervisor?.state === 'waiting_adb' && !run.stopPending && !run.active;
  const [label, tone] = waitingAdb ? [`Chờ ADB kết nối lại từ ${clock(run.supervisor.since)}, tự chạy tiếp`, 'warn']
    : PHASES[run?.phase] || ['Chưa chạy', ''];
  const phase = element('span', 'run-phase');
  const dot = element('span', `dot ${tone}`);
  phase.append(dot, document.createTextNode(`Vòng tự động: ${label}`));
  ui.run.append(phase);
  if (run?.progress) {
    const progress = element('span', 'run-progress', run.progress);
    progress.title = run.progress;
    ui.run.append(progress);
  }
  ui.runButton.hidden = !state.devices.some(device => device.state === 'device') && !run?.active;
  ui.runButton.textContent = run?.stopPending ? 'Đang dừng sau bình luận này…' : run?.active ? 'Dừng vòng chạy' : 'Luân phiên profile…';
  ui.runButton.classList.toggle('danger', Boolean(run?.active));
  ui.runButton.disabled = Boolean(run?.stopPending);
  renderRunBoard(run);
}

function renderRunBoard(run) {
  const profiles = run?.profiles || [];
  ui.runBoard.hidden = !profiles.length;
  if (!profiles.length) return;
  ui.runBoardTitle.textContent = run.active ? 'Luân phiên nhiều profile · đang chạy' : 'Luân phiên nhiều profile · đã dừng (lịch nghỉ vẫn giữ)';
  const rules = [];
  if (run.turnLabel) rules.push(`Mỗi lượt ${run.turnLabel}`);
  if (run.maxComments) rules.push(`mỗi profile tối đa ${run.maxComments} bình luận và ${Math.round(run.maxBrowseSeconds / 60)} phút lướt trong khung ${Math.round(run.windowSeconds / 3600)} giờ`);
  ui.runBoardRules.textContent = rules.join(' · ');
  const header = element('div', 'run-row head');
  header.setAttribute('role', 'row');
  for (const text of ['Profile', 'Trạng thái', 'Khung hiện tại', 'Hôm nay']) {
    const cell = element('span', '', text);
    cell.setAttribute('role', 'columnheader');
    header.append(cell);
  }
  const rows = [header];
  for (const profile of profiles) {
    const row = element('div', 'run-row');
    row.setAttribute('role', 'row');
    const name = element('span', 'run-name');
    name.append(element('strong', '', `user ${profile.user}`));
    if (profile.account) name.append(element('span', 'run-account', profile.account));
    const [text, tone] = profileState(profile, run);
    const status = element('span', 'run-status');
    status.append(element('span', `badge ${tone}`, text));
    if (profile.reason && ['locked', 'disabled'].includes(profile.phase)) status.append(element('span', 'run-reason', profile.reason));
    const total = profile.promotions + profile.ordinary;
    const parts = [`${total}${run.maxComments ? `/${run.maxComments}` : ''} bình luận`];
    if (run.maxBrowseSeconds) parts.push(`${Math.floor(profile.browsedSeconds / 60)}/${Math.round(run.maxBrowseSeconds / 60)} phút lướt`);
    if (profile.windowEnds && profile.phase !== 'resting') parts.push(`hết khung ${clock(profile.windowEnds)}`);
    const windowCell = element('span', 'run-window', profile.phase === 'resting' && Date.parse(profile.until) > Date.now() ? '—' : parts.join(' · '));
    const today = element('span', 'run-today', `${profile.commentsToday} bình luận`);
    for (const [cell, label] of [[name, 'Profile'], [status, 'Trạng thái'], [windowCell, 'Khung hiện tại'], [today, 'Hôm nay']]) {
      cell.setAttribute('role', 'cell');
      cell.dataset.label = label;
      row.append(cell);
    }
    rows.push(row);
  }
  ui.runRows.replaceChildren(...rows);
}

ui.runButton.addEventListener('click', async () => {
  if (!state.run?.active) return openRunDialog();
  if (!confirm('Dừng vòng chạy tự động? Supervisor sẽ không tự chạy lại.')) return;
  ui.runButton.disabled = true;
  try {
    const response = await postJSON('/api/run/stop');
    const body = await response.json();
    if (!response.ok) alert(body.error || 'Không dừng được.');
    else if (body.pending) alert(body.message);
  } finally {
    await refresh();
    ui.runButton.disabled = Boolean(state.run?.stopPending);
  }
});

// "Luân phiên nhiều profile": pick the phone and its profiles, then run.
const runDialog = { serial: null, profiles: null, loading: 0 };

function runnablePhones() {
  return state.devices.filter(device => device.state === 'device');
}

function openRunDialog() {
  const phones = runnablePhones();
  if (!phones.length) return alert('Chưa có điện thoại nào sẵn sàng.');
  const preferred = [state.run?.serial, state.selected].find(serial => phones.some(device => device.serial === serial));
  ui.runDevice.replaceChildren(...phones.map(device => {
    const option = element('option', '', [`#${device.number}`, device.name || device.model || device.serial].join(' · '));
    option.value = device.serial;
    return option;
  }));
  ui.runDevice.value = preferred || phones[0].serial;
  ui.runDeviceField.hidden = phones.length < 2;
  ui.runPasswordField.hidden = Boolean(state.appPasswordKnown);
  ui.runPassword.value = '';
  ui.runError.hidden = true;
  ui.runDialog.showModal();
  loadRunChoices(ui.runDevice.value);
}

async function loadRunChoices(serial) {
  runDialog.serial = serial;
  runDialog.profiles = null;
  const ticket = ++runDialog.loading;
  renderRunChoices();
  try {
    const response = await api(`/api/profiles?serial=${encodeURIComponent(serial)}&fresh=1`);
    const body = await response.json();
    if (ticket !== runDialog.loading) return;
    runDialog.profiles = body;
  } catch (error) {
    if (error.message === 'login') return;
    runDialog.profiles = { ok: false, error: 'Không đọc được danh sách profile.' };
  }
  renderRunChoices();
}

function renderRunChoices() {
  const data = runDialog.profiles;
  ui.runChoices.replaceChildren();
  if (!data) { ui.runChoices.append(element('p', 'run-choices-note', 'Đang đọc profile trên máy…')); updateRunSubmit(); return; }
  if (!data.ok) { ui.runChoices.append(element('p', 'form-error', data.error || 'Không đọc được danh sách profile.')); updateRunSubmit(); return; }
  const last = state.run?.serial === runDialog.serial ? new Set(state.run.users || []) : new Set();
  const lastRun = new Map((state.run?.serial === runDialog.serial ? state.run.profiles : []).map(profile => [profile.user, profile]));
  for (const profile of [...data.profiles].sort((a, b) => a.userId - b.userId)) {
    const usable = profile.enforced && profile.state === 'ready';
    const label = element('label', `run-choice${usable ? '' : ' off'}`);
    const box = element('input');
    box.type = 'checkbox';
    box.value = String(profile.userId);
    box.disabled = !usable;
    box.checked = usable && (last.size ? last.has(profile.userId) : true);
    box.addEventListener('change', updateRunSubmit);
    const text = element('span', 'run-choice-text');
    text.append(element('strong', '', [`user ${profile.userId}`, profile.account || profile.name].filter(Boolean).join(' · ')));
    let detail = !profile.enforced ? 'Chưa có proxy ép tuyến riêng' : profile.state !== 'ready' ? profile.state : profile.proxy;
    const previous = lastRun.get(profile.userId);
    const [note, noteTone] = previous ? profileState(previous, { active: false }) : ['', ''];
    if (usable && noteTone) detail += ` · ${note}`;
    text.append(element('span', 'run-choice-detail', detail));
    label.append(box, text);
    ui.runChoices.append(label);
  }
  updateRunSubmit();
}

function chosenUsers() {
  return [...ui.runChoices.querySelectorAll('input[type=checkbox]:checked')].map(box => Number(box.value));
}

function updateRunSubmit() {
  const count = chosenUsers().length;
  ui.runSubmit.disabled = !count;
  ui.runSubmit.textContent = count ? `Chạy luân phiên ${count} profile` : 'Chọn ít nhất 1 profile';
}

ui.runDevice.addEventListener('change', () => loadRunChoices(ui.runDevice.value));
$('#cancelRun').addEventListener('click', () => ui.runDialog.close());
ui.runForm.addEventListener('submit', async event => {
  event.preventDefault();
  const users = chosenUsers();
  if (!users.length) return;
  ui.runSubmit.disabled = true;
  ui.runError.hidden = true;
  try {
    const response = await postJSON('/api/run/start', { serial: runDialog.serial, users, password: ui.runPassword.value });
    const body = await response.json().catch(() => ({}));
    if (!response.ok) {
      if (body.needPassword) { ui.runPasswordField.hidden = false; ui.runPassword.focus(); }
      ui.runError.textContent = body.error || 'Không chạy được.';
      ui.runError.hidden = false;
      return;
    }
    ui.runPassword.value = '';
    ui.runDialog.close();
  } finally {
    updateRunSubmit();
    refresh();
  }
});

// ------------------------------------------------------------------ controlling one phone

function selectedDevice() {
  return state.devices.find(device => device.serial === state.selected);
}

function select(serial) {
  if (state.selected === serial) return;
  closeControl();
  state.selected = serial;
  state.override = false;
  ui.control.hidden = false;
  ui.screenStatus.textContent = 'Đang kết nối…';
  const entry = state.tiles.get(serial);
  if (entry) { entry.controlled = true; entry.frames = false; renderOverlay(entry); }
  state.control = new Stream(serial, 'full', ui.screen, controlEvent);
  state.profiles = null;
  loadProfiles(serial);
  renderControl();
  renderGrid();
  ui.keys.focus({ preventScroll: true });
}

function closeControl() {
  if (!state.selected) return;
  state.control?.close();
  state.control = null;
  const entry = state.tiles.get(state.selected);
  if (entry) { entry.controlled = false; renderOverlay(entry); }
  state.selected = null;
  ui.control.hidden = true;
  renderGrid();
}

let lockedNotice = 0;
function controlEvent(event) {
  switch (event.type) {
    case 'meta':
      ui.frame.style.setProperty('--ratio', String(event.width / event.height));
      break;
    case 'frame':
      if (ui.screenStatus.textContent) ui.screenStatus.textContent = '';
      break;
    case 'offline': ui.screenStatus.textContent = 'Điện thoại mất kết nối ADB'; break;
    case 'ended': case 'disconnected': ui.screenStatus.textContent = 'Đang kết nối lại…'; break;
    case 'error': ui.screenStatus.textContent = event.message; break;
    case 'override': state.override = event.on; renderControl(); break;
    case 'screen': refresh(); break;
    case 'locked':
      lockedNotice = Date.now();
      renderControl(event);
      break;
    default: break;
  }
}

function renderControl(locked) {
  const device = selectedDevice();
  if (!device) return;
  ui.title.textContent = `${device.number} · ${device.name || device.model || device.serial}`;
  if (ui.screenButton) {
    ui.screenButton.innerHTML = ICONS[device.screenOff ? 'wake' : 'moon'];
    ui.screenButton.append(element('span', '', device.screenOff ? 'Bật màn hình' : 'Tắt màn hình (máy vẫn chạy)'));
  }
  ui.info.replaceChildren();
  const lines = [
    ['Profile', device.user != null ? `user ${device.user}` : '—'],
    ['Threads', device.account || '—'],
    ['Serial', device.serial],
  ];
  for (const [label, value] of lines) {
    const row = element('div');
    row.append(element('span', '', `${label}: `), element('strong', '', value));
    ui.info.append(row);
  }
  const lock = locked?.level ? locked : device.lock;
  const level = lock?.level || 'free';
  ui.frame.classList.toggle('locked', level === 'hard' || (level === 'soft' && !state.override));
  ui.lockBanner.className = `banner ${level}`;
  ui.lockBanner.hidden = level === 'free' || (level === 'soft' && state.override && !locked);
  ui.lockBanner.replaceChildren();
  if (level === 'hard') {
    ui.lockBanner.append(element('div', '', `Điện thoại đang gõ, đăng hoặc đổi profile nên tạm khoá điều khiển. ${lock.reason || ''}`));
  } else if (level === 'soft') {
    // Every profile of the run resting: the phone is idle until the earliest rest ends.
    const run = state.run?.serial === device.serial ? state.run : null;
    const rests = (run?.profiles || []).map(profile => profile.phase === 'resting' ? Date.parse(profile.until) : NaN);
    const wake = rests.length && rests.every(time => time > Date.now()) ? new Date(Math.min(...rests)).toISOString() : '';
    ui.lockBanner.append(element('div', '', wake
      ? `Vòng tự động đang nghỉ theo luật (đã chạm giới hạn của khung 2 giờ), máy để yên đến ${clock(wake)} rồi tự chạy tiếp. Có thể dùng máy tạm, nhớ để máy về như cũ trước ${clock(wake)}.`
      : `Vòng tự động đang chạy (${lock.reason || 'chờ lượt'}). Thao tác tay có thể làm lỡ lượt.`));
    if (!state.override) {
      const button = element('button', 'button', 'Vẫn điều khiển');
      button.type = 'button';
      button.addEventListener('click', () => state.control?.send({ type: 'override', on: true }));
      ui.lockBanner.append(button);
    }
  }
}

function addAction(container, icon, label, run) {
  const button = element('button', 'action');
  button.type = 'button';
  button.innerHTML = ICONS[icon];
  button.append(element('span', '', label));
  button.addEventListener('click', () => { run(); ui.keys.focus({ preventScroll: true }); });
  container.append(button);
  return button;
}
const command = name => () => state.control?.send({ type: 'command', name });

function buildTools() {
  $('#closeControl').innerHTML = ICONS.close;
  $('#closeControl').addEventListener('click', closeControl);
  ui.avatarButton = addAction(ui.actions, 'userCircle', 'Đổi ảnh đại diện & Bio', updateAvatarNow);
  // Panel off while everything keeps running (not the power key, which puts the phone to sleep and locks it).
  ui.screenButton = addAction(ui.actions, 'moon', 'Tắt màn hình (máy vẫn chạy)', () => {
    state.control?.send({ type: 'command', name: selectedDevice()?.screenOff ? 'screen_on' : 'screen_off' });
  });
  addAction(ui.actions, 'power', 'Nút nguồn (khoá máy)', () => {
    if (confirm('Bấm nút nguồn thật: máy đi ngủ và khoá màn hình, vòng tự động không thao tác được cho tới khi mở lại.\nMuốn tắt màn hình mà máy vẫn chạy thì dùng "Tắt màn hình (máy vẫn chạy)".\n\nVẫn bấm nút nguồn?')) command('power')();
  });
  addAction(ui.actions, 'rotate', 'Xoay màn hình', command('rotate'));
  addAction(ui.actions, 'bell', 'Mở thông báo', command('notifications'));
  addAction(ui.actions, 'sliders', 'Cài đặt nhanh', command('quick_settings'));
  addAction(ui.actions, 'volUp', 'Tăng âm lượng', command('volup'));
  addAction(ui.actions, 'volDown', 'Giảm âm lượng', command('voldown'));
  addAction(ui.actions, 'camera', 'Chụp màn hình', () => {
    const link = element('a');
    link.href = `/api/screenshot?serial=${encodeURIComponent(state.selected)}`;
    link.download = '';
    link.click();
  });
  addAction(ui.actions, 'refresh', 'Làm mới hình', command('refresh_video'));
  addAction(ui.actions, 'keyboard', 'Gõ bằng bàn phím', () => {
    ui.screenStatus.textContent = 'Bấm vào ô nhập trên điện thoại rồi gõ phím. Gboard trên máy tự bỏ dấu kiểu Telex (camr → cảm); dán hoặc dùng ô Gửi cho đoạn dài';
    setTimeout(() => { if (ui.screenStatus.textContent.startsWith('Bấm vào ô nhập')) ui.screenStatus.textContent = ''; }, 4_000);
  });
  for (const [icon, name, label] of [['recents', 'recents', 'Đa nhiệm'], ['home', 'home', 'Trang chủ'], ['back', 'back', 'Quay lại']]) {
    const button = element('button', 'icon-button');
    button.type = 'button';
    button.innerHTML = ICONS[icon];
    button.setAttribute('aria-label', label);
    button.title = label;
    button.addEventListener('click', () => { command(name)(); ui.keys.focus({ preventScroll: true }); });
    ui.nav.append(button);
  }
}

// Touches and mouse on the big screen become touches on the phone (pointer ids are kept for multi-touch).
// Every event carries the time it happened here: the server replays a gesture with the same rhythm, so a
// network hiccup does not change how fast Android thinks the finger moved (pagers snap on that speed).
const pointers = new Map();

function point(event) {
  const rect = ui.screen.getBoundingClientRect();
  return { x: (event.clientX - rect.left) / rect.width, y: (event.clientY - rect.top) / rect.height };
}
function controlLocked() {
  const level = selectedDevice()?.lock?.level || 'free';
  return level === 'hard' || (level === 'soft' && !state.override);
}
function notifyLocked() {
  if (Date.now() - lockedNotice > 1_500) renderControl({ ...(selectedDevice()?.lock || {}) });
}
function sendTouch(action, id, event) {
  state.control?.send({ type: 'touch', action, id, t: event.timeStamp, ...point(event) });
}

ui.screen.addEventListener('pointerdown', event => {
  event.preventDefault();
  ui.keys.focus({ preventScroll: true });
  if (event.button === 2) return;
  if (event.button === 1) { command('home')(); return; }
  if (controlLocked()) { notifyLocked(); return; }
  ui.screen.setPointerCapture(event.pointerId);
  const id = event.pointerType === 'mouse' ? -2 : event.pointerId % 1000;
  pointers.set(event.pointerId, id);
  sendTouch('down', id, event);
});
ui.screen.addEventListener('pointermove', event => {
  if (!pointers.has(event.pointerId)) return;
  const id = pointers.get(event.pointerId);
  const events = event.getCoalescedEvents ? event.getCoalescedEvents() : [];
  for (const move of events.length ? events : [event]) sendTouch('move', id, move);
});
for (const [name, action] of [['pointerup', 'up'], ['pointercancel', 'cancel']]) {
  ui.screen.addEventListener(name, event => {
    if (!pointers.has(event.pointerId)) return;
    sendTouch(action, pointers.get(event.pointerId), event);
    pointers.delete(event.pointerId);
  });
}
ui.screen.addEventListener('contextmenu', event => {
  event.preventDefault();
  if (controlLocked()) return notifyLocked();
  command('back')();
});

// Trackpad and wheel: an up/down gesture scrolls like a mouse wheel. A mostly sideways gesture becomes one
// real swipe (played by the server), because tabs and photo carousels only snap to a page after a swipe;
// scrolling them sideways leaves them stuck between two pages. The rest of that gesture (macOS keeps
// sending momentum events) is ignored.
let wheelGesture = null;
ui.screen.addEventListener('wheel', event => {
  event.preventDefault();
  if (controlLocked()) return;
  const unit = event.deltaMode === 1 ? 33 : event.deltaMode === 2 ? 400 : 1;
  const dx = event.deltaX * unit;
  const dy = event.deltaY * unit;
  if (!wheelGesture) wheelGesture = { start: point(event), dx: 0, dy: 0, kind: '', fired: false, timer: 0 };
  const gesture = wheelGesture;
  gesture.dx += dx;
  gesture.dy += dy;
  if (!gesture.kind && Math.hypot(gesture.dx, gesture.dy) > 12) {
    gesture.kind = Math.abs(gesture.dx) > Math.abs(gesture.dy) * 1.5 ? 'swipe' : 'scroll';
  }
  if (gesture.kind === 'scroll' && dy) {
    state.control?.send({ type: 'scroll', ...point(event), dx: 0, dy: -dy / 100 });
  } else if (gesture.kind === 'swipe' && !gesture.fired && Math.abs(gesture.dx) > 40) {
    gesture.fired = true;
    // Content moving right (deltaX > 0) is what a finger moving left does on a touch screen.
    const direction = gesture.dx > 0 ? -1 : 1;
    const x0 = Math.min(0.78, Math.max(0.22, gesture.start.x));
    const y = Math.min(0.9, Math.max(0.1, gesture.start.y));
    state.control?.send({ type: 'swipe', x0, y0: y, x1: x0 + direction * 0.45, y1: y, duration: 200 });
  }
  clearTimeout(gesture.timer);
  gesture.timer = setTimeout(() => { if (wheelGesture === gesture) wheelGesture = null; }, 350);
}, { passive: false });

// Keyboard: special keys as Android key codes, characters as text. An IME on the computer (Vietnamese
// Telex) composes first; the finished word is sent when composition ends.
const KEYCODES = {
  Backspace: 67, Enter: 66, Tab: 61, ArrowUp: 19, ArrowDown: 20, ArrowLeft: 21, ArrowRight: 22,
  Delete: 112, Home: 122, End: 123, PageUp: 92, PageDown: 93,
};
ui.keys.addEventListener('keydown', event => {
  if (event.isComposing || event.keyCode === 229) return;
  if (event.metaKey || event.ctrlKey) return; // copy/paste shortcuts go to the paste handler
  if (controlLocked()) { event.preventDefault(); notifyLocked(); return; }
  if (event.key === 'Escape') { event.preventDefault(); command('back')(); return; }
  if (KEYCODES[event.key]) {
    event.preventDefault();
    state.control?.send({ type: 'key', code: KEYCODES[event.key] });
  } else if (event.key.length === 1) {
    event.preventDefault();
    state.control?.send({ type: 'text', text: event.key });
  }
});
ui.keys.addEventListener('compositionend', event => {
  if (event.data && !controlLocked()) state.control?.send({ type: 'text', text: event.data, paste: true });
  ui.keys.value = '';
});
ui.keys.addEventListener('input', event => { if (!event.isComposing) ui.keys.value = ''; });
ui.keys.addEventListener('paste', event => {
  event.preventDefault();
  const text = event.clipboardData.getData('text/plain');
  if (text && !controlLocked()) state.control?.send({ type: 'text', text, paste: true });
});
ui.textForm.addEventListener('submit', event => {
  event.preventDefault();
  const text = ui.textInput.value;
  if (!text) return;
  if (controlLocked()) return notifyLocked();
  state.control?.send({ type: 'text', text, paste: true });
  ui.textInput.value = '';
});
ui.textInput.addEventListener('keydown', event => {
  if (event.key === 'Enter' && !event.shiftKey && !event.isComposing) {
    event.preventDefault();
    ui.textForm.requestSubmit();
  }
});

// ------------------------------------------------------------------ ROM profiles of the controlled phone

async function loadProfiles(serial, fresh = false) {
  try {
    const response = await api(`/api/profiles?serial=${encodeURIComponent(serial)}${fresh ? '&fresh=1' : ''}`);
    const body = await response.json();
    if (state.selected === serial) { state.profiles = body; renderProfiles(); }
  } catch (error) {
    if (error.message !== 'login') console.warn(error);
  }
}

function renderProfiles() {
  const device = selectedDevice();
  const data = state.profiles;
  const job = device?.job;
  const runActive = Boolean(state.run?.active && state.run.serial === state.selected);
  const previous = ui.profileSelect.value;
  ui.profileSelect.replaceChildren();
  if (data?.ok) {
    for (const profile of [...data.profiles].sort((a, b) => a.userId - b.userId)) {
      const active = profile.userId === data.activeUser;
      // The account says which profile it is; engine names repeat ("m1") so they only stand in for it.
      const parts = [`user ${profile.userId}`, profile.account || profile.name];
      if (!profile.enforced) parts.push('chưa có proxy ép tuyến');
      else if (profile.state !== 'ready') parts.push(profile.state);
      const option = element('option', '', parts.filter(Boolean).join(' · ') + (active ? ' (đang dùng)' : ''));
      option.value = String(profile.userId);
      ui.profileSelect.append(option);
    }
    const keep = [...ui.profileSelect.options].some(option => option.value === previous);
    ui.profileSelect.value = keep ? previous : String(data.activeUser);
  } else {
    ui.profileSelect.append(element('option', '', data ? 'Không đọc được profile' : 'Đang đọc profile…'));
  }
  const busy = Boolean(job?.running);
  const selectedUser = Number(ui.profileSelect.value);
  const chosen = data?.ok ? data.profiles.find(profile => profile.userId === selectedUser) : null;
  const isActive = chosen?.userId === data?.activeUser;
  ui.profileSelect.disabled = busy || !data?.ok;
  // Switching needs the profile's own enforced proxy; deleting is for an inactive profile other than the owner.
  ui.switchProfile.disabled = busy || runActive || !chosen || isActive || !chosen.enforced || chosen.state !== 'ready';
  ui.deleteProfile.disabled = busy || runActive || !chosen || isActive || chosen.userId === 0 || chosen.state === 'deleting';
  ui.deleteProfile.title = !chosen ? '' : chosen.userId === 0 ? 'Không xoá được máy gốc' : isActive ? 'Chuyển sang profile khác trước khi xoá' : '';
  ui.newProfile.disabled = busy || runActive || !data?.ok || data.profiles.length >= data.maxProfiles;
  ui.changeProxy.disabled = busy || runActive || !chosen || chosen.state === 'deleting';
  const missing = data?.ok ? data.missingApps || [] : [];
  ui.installApps.hidden = !missing.length;
  ui.installApps.disabled = busy || runActive;
  ui.installApps.textContent = `Cài ${missing.join(', ')}`;
  ui.installApps.title = runActive ? 'Dừng vòng tự động trước' : `Máy chưa có: ${missing.join(', ')}`;
  ui.usbMode.disabled = busy || runActive || !chosen || chosen.userId === 0 || chosen.state === 'deleting';
  ui.usbMode.textContent = chosen?.usb ? 'Tắt chế độ chỉ qua cáp USB' : 'Chỉ qua cáp USB';
  ui.usbMode.title = runActive ? 'Dừng vòng tự động trước' : chosen?.userId === 0 ? 'Máy gốc không có chế độ này'
    : chosen?.usb ? 'Profile này chỉ ra mạng qua cáp USB và máy tính; rút cáp là mất mạng' : 'Bắt buộc mọi mạng của profile đi qua cáp USB và máy tính';
  ui.changeProxy.title = runActive ? 'Dừng vòng tự động trước' : chosen ? `Gán proxy mới cho user ${chosen.userId}` : '';
  if (ui.avatarButton) {
    ui.avatarButton.disabled = busy || runActive;
    ui.avatarButton.title = runActive ? 'Dừng vòng tự động trước' : busy ? 'Đang có thao tác khác' : '';
  }
  let note = '';
  let tone = '';
  if (job) {
    note = job.running ? `${job.title} · ${job.message}` : job.message;
    tone = job.running ? 'working' : job.ok ? 'ok' : 'bad';
  } else if (runActive) {
    note = 'Vòng tự động đang bật trên máy này (kể cả lúc đang nghỉ), nên Chuyển/Xoá/Đổi proxy/Tạo bị khoá: đổi profile lúc này làm vòng chạy dừng vì sai user. Bấm "Dừng vòng chạy" ở trên trước; đổi xong thì chạy lại, lịch nghỉ của từng profile vẫn được giữ.';
  } else if (data && !data.ok) {
    note = data.error;
    tone = 'bad';
  } else if (data?.ok && data.profiles.length >= data.maxProfiles) {
    note = `Đã đủ ${data.maxProfiles} profile, máy không tạo thêm được.`;
  }
  ui.profileNote.textContent = note;
  ui.profileNote.className = `profile-note ${tone}`;
}

// One click when the server already has the app password; otherwise ask for it once.
async function updateAvatarNow() {
  if (!state.appPasswordKnown) return openAvatarDialog();
  ui.avatarButton.disabled = true;
  try {
    const response = await postJSON('/api/profile-update', { serial: state.selected });
    const body = await response.json().catch(() => ({}));
    if (response.status === 428) openAvatarDialog();
    else if (!response.ok) alert(body.error || 'Không bắt đầu được.');
  } finally {
    refresh();
  }
}

function openAvatarDialog() {
  const device = selectedDevice();
  if (!device) return;
  $('#avatarForm').reset();
  $('#avatarError').hidden = true;
  $('#avatarTarget').textContent = `Máy ${device.number} · ${device.user != null ? `user ${device.user}` : 'profile đang mở'}${device.account ? ` · ${device.account}` : ''}`;
  $('#avatarDialog').showModal();
  $('#avatarPassword').focus();
}
$('#cancelAvatar').addEventListener('click', () => { $('#avatarForm').reset(); $('#avatarDialog').close(); });
$('#avatarForm').addEventListener('submit', async event => {
  event.preventDefault();
  const button = $('#avatarForm').querySelector('button[type=submit]');
  button.disabled = true;
  $('#avatarError').hidden = true;
  try {
    const response = await postJSON('/api/profile-update', { serial: state.selected, password: $('#avatarPassword').value });
    const body = await response.json().catch(() => ({}));
    if (!response.ok) {
      $('#avatarError').textContent = body.error || 'Không bắt đầu được.';
      $('#avatarError').hidden = false;
      return;
    }
    $('#avatarForm').reset();
    $('#avatarDialog').close();
  } finally {
    button.disabled = false;
    refresh();
  }
});

ui.profileSelect.addEventListener('change', renderProfiles);
ui.switchProfile.addEventListener('click', async () => {
  const user = Number(ui.profileSelect.value);
  const option = ui.profileSelect.selectedOptions[0];
  if (!confirm(`Chuyển máy sang ${option?.textContent || `user ${user}`}?\nProfile đang dùng được sao lưu trước, sau đó app kiểm tra lại proxy và chặn mạng.`)) return;
  ui.switchProfile.disabled = true;
  const response = await postJSON('/api/profiles/switch', { serial: state.selected, user });
  const body = await response.json().catch(() => ({}));
  if (!response.ok) alert(body.error || 'Không chuyển được profile.');
  refresh();
});
ui.installApps.addEventListener('click', async () => {
  const missing = state.profiles?.ok ? state.profiles.missingApps || [] : [];
  if (!missing.length || !confirm(`Cài ${missing.join(', ')} vào profile đang dùng?\nApp tải gói cài một lần, cài vào máy rồi đặt Gboard làm bàn phím.`)) return;
  ui.installApps.disabled = true;
  const response = await postJSON('/api/profiles/install-apps', { serial: state.selected });
  const body = await response.json().catch(() => ({}));
  if (!response.ok) alert(body.error || 'Không cài được app.');
  refresh();
});
ui.usbMode.addEventListener('click', async () => {
  const user = Number(ui.profileSelect.value);
  const chosen = state.profiles?.ok ? state.profiles.profiles.find(profile => profile.userId === user) : null;
  if (!chosen) return;
  const enable = !chosen.usb;
  const question = enable
    ? `Bắt buộc user ${user} chỉ ra mạng qua cáp USB và máy tính này?\nRút cáp hoặc tắt máy tính là điện thoại mất mạng (Wi-Fi/SIM vẫn phải bật để phân giải tên miền).`
    : `Tắt chế độ chỉ qua cáp USB cho user ${user}? Điện thoại sẽ tự nối proxy của profile.`;
  if (!confirm(question)) return;
  ui.usbMode.disabled = true;
  const response = await postJSON('/api/profiles/usb', { serial: state.selected, user, enabled: enable });
  const body = await response.json().catch(() => ({}));
  if (!response.ok) alert(body.error || 'Không đổi được chế độ USB.');
  refresh();
});
ui.deleteProfile.addEventListener('click', async () => {
  const user = Number(ui.profileSelect.value);
  const label = ui.profileSelect.selectedOptions[0]?.textContent || `user ${user}`;
  const typed = prompt(`Xoá vĩnh viễn profile ${label}?\n\nAndroid sẽ xoá ứng dụng, dữ liệu và phiên đăng nhập riêng của profile này. Engine sao lưu trước khi xoá, nhưng bản sao lưu không bảo đảm khôi phục được phiên đăng nhập. Các profile khác được giữ lại.\n\nNhập số ${user} để xác nhận:`);
  if (typed === null) return;
  ui.deleteProfile.disabled = true;
  const response = await postJSON('/api/profiles/delete', { serial: state.selected, user, confirm: typed });
  const body = await response.json().catch(() => ({}));
  if (!response.ok) alert(body.error || 'Không xoá được profile.');
  refresh();
});
ui.changeProxy.addEventListener('click', () => {
  const user = Number(ui.profileSelect.value);
  const chosen = state.profiles?.ok ? state.profiles.profiles.find(profile => profile.userId === user) : null;
  if (!chosen) return;
  ui.proxyForm.reset();
  ui.proxyError.hidden = true;
  ui.proxyTarget.textContent = [`user ${chosen.userId}`, chosen.account || chosen.name].filter(Boolean).join(' · ')
    + ` · proxy hiện tại: ${chosen.proxy || 'chưa có'}`;
  ui.proxyForm.dataset.user = String(user);
  $('#proxyWarn').hidden = user !== state.profiles.activeUser;
  ui.proxyDialog.showModal();
  $('#proxyLine').focus();
});
$('#cancelProxy').addEventListener('click', () => { ui.proxyForm.reset(); ui.proxyDialog.close(); });
ui.proxyForm.addEventListener('submit', async event => {
  event.preventDefault();
  const button = ui.proxyForm.querySelector('button[type=submit]');
  button.disabled = true;
  ui.proxyError.hidden = true;
  try {
    const response = await postJSON('/api/profiles/proxy', {
      serial: state.selected, user: Number(ui.proxyForm.dataset.user), proxy: $('#proxyLine').value,
    });
    const body = await response.json().catch(() => ({}));
    if (!response.ok) {
      ui.proxyError.textContent = body.error || 'Không đổi được proxy.';
      ui.proxyError.hidden = false;
      return;
    }
    ui.proxyForm.reset();
    ui.proxyDialog.close();
  } finally {
    button.disabled = false;
    refresh();
  }
});
ui.newProfile.addEventListener('click', () => {
  ui.createForm.reset();
  ui.createError.hidden = true;
  ui.createDialog.showModal();
  $('#newName').focus();
});
$('#cancelCreate').addEventListener('click', () => { ui.createForm.reset(); ui.createDialog.close(); });
ui.createForm.addEventListener('submit', async event => {
  event.preventDefault();
  const button = ui.createForm.querySelector('button[type=submit]');
  button.disabled = true;
  ui.createError.hidden = true;
  try {
    const response = await postJSON('/api/profiles/create', {
      serial: state.selected, name: $('#newName').value, label: $('#newLabel').value, proxy: $('#newProxy').value,
    });
    const body = await response.json().catch(() => ({}));
    if (!response.ok) {
      ui.createError.textContent = body.error || 'Không tạo được profile.';
      ui.createError.hidden = false;
      return;
    }
    ui.createForm.reset();
    ui.createDialog.close();
  } finally {
    button.disabled = false;
    refresh();
  }
});

// ------------------------------------------------------------------ log drawer, logout, polling

async function loadLog() {
  const response = await api('/api/log?lines=400');
  const atBottom = ui.logText.scrollTop + ui.logText.clientHeight >= ui.logText.scrollHeight - 30;
  ui.logText.textContent = await response.text();
  if (atBottom) ui.logText.scrollTop = ui.logText.scrollHeight;
}
$('#logButton').addEventListener('click', () => {
  ui.logPanel.hidden = !ui.logPanel.hidden;
  clearInterval(state.logTimer);
  if (!ui.logPanel.hidden) {
    loadLog().then(() => { ui.logText.scrollTop = ui.logText.scrollHeight; });
    state.logTimer = setInterval(loadLog, 5_000);
  }
});
$('#closeLog').innerHTML = ICONS.close;
$('#closeLog').addEventListener('click', () => { ui.logPanel.hidden = true; clearInterval(state.logTimer); });
$('#logoutButton').addEventListener('click', async () => {
  await postJSON('/logout');
  location.href = '/login';
});

async function refresh() {
  try {
    const response = await api('/api/state');
    if (!response.ok) return;
    const body = await response.json();
    state.devices = body.devices;
    state.run = body.run;
    state.appPasswordKnown = body.appPasswordKnown;
    renderGrid();
    renderRun();
    if (state.selected) {
      if (!selectedDevice()) closeControl();
      else {
        renderControl();
        // A profile job that just finished changes the list: read it again once.
        const job = selectedDevice().job;
        const finished = job && !job.running ? `${job.kind}:${job.message}` : '';
        if (finished && finished !== state.lastJob) { loadProfiles(state.selected, true); state.profilesAt = Date.now(); }
        else if (Date.now() - (state.profilesAt || 0) > 30_000) { loadProfiles(state.selected); state.profilesAt = Date.now(); }
        state.lastJob = finished;
        renderProfiles();
      }
    }
  } catch (error) {
    if (error.message !== 'login') console.warn(error);
  }
}

// A hidden tab stops the small streams (bandwidth, phone encoder); the controlled phone keeps its stream.
document.addEventListener('visibilitychange', () => {
  for (const entry of state.tiles.values()) {
    if (document.hidden) { entry.stream?.close(); entry.stream = null; entry.frames = false; }
  }
  if (!document.hidden) renderGrid();
});

buildTools();
refresh();
setInterval(refresh, 2_500);
