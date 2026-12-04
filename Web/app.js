/*
 * Screenmigo web client: shows one of your Mac's displays in this browser, and sends touch, pen
 * and mouse input back to the Mac.
 *
 * Video: H.264 through WebCodecs where the browser allows it (secure contexts: localhost over USB,
 * or HTTPS "HD mode"), JPEG frames everywhere else, so any reasonably modern browser works.
 *
 * Wire protocol (see ScreenSession.swift):
 *   binary  [kind u8: 1 h264, 2 jpeg][flags u8: bit0 keyframe, bit1 refine][frame id u32 LE][send time u32 LE][payload]
 *   JSON    server → client: welcome, status, config, stats, ping, notice, size, bye
 *           client → server: hello, ack, keyframe, input, resize, size, bye, pong
 *
 * Written to run on older tablets too: no optional chaining, no object spread.
 */
(function () {
  'use strict';

  // ------------------------------------------------------------------ elements & options

  const $ = (id) => document.getElementById(id);
  const canvas = $('screen');
  const ui = {
    overlay: $('overlay'), status: $('status'), start: $('start'), later: $('later'), retry: $('retry'),
    hd: $('hd'), hdLink: $('hdLink'), fallback: $('fallback'), pill: $('pill'), stats: $('stats'),
    toast: $('toast'), menuButton: $('menuButton'), menu: $('menu'), menuTitle: $('menuTitle'),
    menuSub: $('menuSub'), sizeSeg: $('sizeSeg'), fsBtn: $('fsBtn'), statsBtn: $('statsBtn'),
    hideBtn: $('hideBtn'), disconnectBtn: $('disconnectBtn'), menuHd: $('menuHd'),
  };

  const params = new URLSearchParams(location.search);
  const TEST = params.get('test') === '1';
  const LOCAL = /^(localhost|127\.0\.0\.1|\[::1\])$/.test(location.hostname);
  const ctx = canvas.getContext('2d', { alpha: false, desynchronized: params.get('desync') !== '0' }) ||
    canvas.getContext('2d');

  const round5 = (v) => Math.round(v * 1e5) / 1e5;
  const round3 = (v) => Math.round(v * 1e3) / 1e3;
  const now = () => performance.now();

  function withTimeout(promise, ms) {
    return Promise.race([promise, new Promise((resolve, reject) => setTimeout(() => reject(new Error('timeout')), ms))]);
  }

  // ------------------------------------------------------------------ storage & identity

  const store = {
    get(key) {
      try { return localStorage.getItem('screenmigo.' + key); } catch (e) { return null; }
    },
    set(key, value) {
      try {
        if (value === null || value === undefined) localStorage.removeItem('screenmigo.' + key);
        else localStorage.setItem('screenmigo.' + key, String(value));
      } catch (e) { /* storage disabled (private mode) */ }
    },
  };
  const ID_RE = /^[A-Za-z0-9_-]{8,64}$/;

  function randomId() {
    const bytes = new Uint8Array(16);
    if (window.crypto && crypto.getRandomValues) crypto.getRandomValues(bytes);
    else for (let i = 0; i < bytes.length; i++) bytes[i] = Math.floor(Math.random() * 256);
    return Array.prototype.map.call(bytes, (b) => (b < 16 ? '0' : '') + b.toString(16)).join('');
  }

  // Links from the Mac carry the pairing key, and when switching modes this screen's id:
  // #k=KEY&id=ID. Adopt them, then remove them from the address bar.
  (function adoptLinkParams() {
    if (location.hash.length < 2) return;
    const hash = new URLSearchParams(location.hash.slice(1));
    const key = hash.get('k');
    const id = hash.get('id');
    if (key && /^[A-Za-z0-9_-]{8,128}$/.test(key)) store.set('key', key);
    if (id && ID_RE.test(id)) store.set('clientId', id);
    try { history.replaceState(null, '', location.pathname + location.search); } catch (e) { /* ignore */ }
  })();

  let clientId = store.get('clientId');
  if (!clientId || !ID_RE.test(clientId)) {
    clientId = randomId();
    store.set('clientId', clientId);
  }
  // The test pattern uses its own id so it never takes over this browser's real screen.
  const sessionId = TEST ? clientId.slice(0, 56) + '-test' : clientId;

  // ------------------------------------------------------------------ device description

  // Samsung tablets by model prefix (SM- + letter + first two digits).
  const GALAXY_TABS = {
    T82: 'Galaxy Tab S3', T72: 'Galaxy Tab S5e', T86: 'Galaxy Tab S6', P61: 'Galaxy Tab S6 Lite',
    P62: 'Galaxy Tab S6 Lite', T87: 'Galaxy Tab S7', T97: 'Galaxy Tab S7+', T73: 'Galaxy Tab S7 FE',
    X70: 'Galaxy Tab S8', X80: 'Galaxy Tab S8+', X90: 'Galaxy Tab S8 Ultra', X71: 'Galaxy Tab S9',
    X81: 'Galaxy Tab S9+', X91: 'Galaxy Tab S9 Ultra', X51: 'Galaxy Tab S9 FE', X61: 'Galaxy Tab S9 FE+',
    X82: 'Galaxy Tab S10+', X92: 'Galaxy Tab S10 Ultra', X52: 'Galaxy Tab S10 FE', X62: 'Galaxy Tab S10 FE+',
    T50: 'Galaxy Tab A7', T22: 'Galaxy Tab A7 Lite', X20: 'Galaxy Tab A8', X11: 'Galaxy Tab A9',
    X21: 'Galaxy Tab A9+',
  };

  function browserName(ua) {
    if (/SamsungBrowser\//.test(ua)) return 'Samsung Internet';
    if (/EdgA?\/|EdgiOS\//.test(ua)) return 'Edge';
    if (/OPR\/|Opera/.test(ua)) return 'Opera';
    if (/Firefox\/|FxiOS\//.test(ua)) return 'Firefox';
    if (/Silk\//.test(ua)) return 'Silk';
    if (/CriOS\/|Chrome\//.test(ua)) return 'Chrome';
    if (/Safari\//.test(ua)) return 'Safari';
    return '';
  }

  function androidModel(ua) {
    const match = ua.match(/Android[^;)]*;\s*([^;)]+)/);
    if (!match) return '';
    const model = match[1].replace(/\s+Build\/.*$/, '').trim();
    return model === 'K' || model === 'wv' ? '' : model; // Chrome's reduced UA says "K"
  }

  function describeDevice(model) {
    const ua = navigator.userAgent || '';
    const small = Math.min(screen.width, screen.height) < 600;
    if (/Android/i.test(ua)) {
      if (/Silk\/|\bKF[A-Z]{2,5}\b/.test(ua + ' ' + model)) return 'Fire tablet';
      const samsung = /^SM-([A-Z])(\d\d)\d/i.exec(model);
      if (samsung) {
        return GALAXY_TABS[(samsung[1] + samsung[2]).toUpperCase()] ||
          (small ? 'Galaxy phone' : 'Galaxy tablet') + ' (' + model + ')';
      }
      if (model) return model.slice(0, 32);
      return small ? 'Android phone' : 'Android tablet';
    }
    if (/iPad/.test(ua) || (/Macintosh/.test(ua) && navigator.maxTouchPoints > 1)) return 'iPad';
    if (/iPhone|iPod/.test(ua)) return 'iPhone';
    if (/CrOS/.test(ua)) return 'Chromebook';
    if (/Windows/.test(ua)) return 'Windows PC';
    if (/Macintosh/.test(ua)) return 'Mac';
    if (/Linux/.test(ua)) return 'Linux computer';
    return 'Screen';
  }

  let deviceCache = null;
  async function getDevice() {
    if (deviceCache) return deviceCache;
    const ua = navigator.userAgent || '';
    let model = androidModel(ua);
    const uaData = navigator.userAgentData;
    if (!model && /Android/i.test(ua) && uaData && uaData.getHighEntropyValues) {
      try {
        const values = await withTimeout(uaData.getHighEntropyValues(['model']), 500);
        if (values && values.model) model = String(values.model);
      } catch (e) { /* not available */ }
    }
    deviceCache = { name: describeDevice(model), browser: browserName(ua) };
    return deviceCache;
  }

  // ------------------------------------------------------------------ screen geometry

  function fullscreenSupported() {
    return !!(document.fullscreenEnabled || document.webkitFullscreenEnabled);
  }
  function isFullscreen() {
    return !!(document.fullscreenElement || document.webkitFullscreenElement);
  }
  function isStandalone() {
    const mm = window.matchMedia;
    return !!(navigator.standalone || (mm && (mm('(display-mode: fullscreen)').matches ||
      mm('(display-mode: standalone)').matches)));
  }

  // Without a fullscreen API (iPhone) the display is sized to the visible page instead.
  const useWindowSize = params.get('fit') === 'window' || !fullscreenSupported();

  /** The screen in CSS pixels, in the current orientation. */
  function screenInfo() {
    const dpr = window.devicePixelRatio || 1;
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    let w = vw;
    let h = vh;
    if (!useWindowSize) {
      w = screen.width;
      h = screen.height;
      // Some browsers (iOS) always report portrait dimensions.
      if (vw !== vh && (vw > vh) !== (w > h)) {
        const t = w; w = h; h = t;
      }
    }
    return { w: Math.max(120, Math.round(w)), h: Math.max(120, Math.round(h)), dpr: round3(dpr) };
  }
  const screenKey = (s) => s.w + 'x' + s.h + '@' + s.dpr;

  /** Fits the canvas inside the window, centred, keeping its aspect ratio. */
  function layout() {
    const vw = window.innerWidth || document.documentElement.clientWidth;
    const vh = window.innerHeight || document.documentElement.clientHeight;
    const cw = canvas.width;
    const ch = canvas.height;
    if (!vw || !vh || !cw || !ch) return;
    const scale = Math.min(vw / cw, vh / ch);
    const w = Math.round(cw * scale);
    const h = Math.round(ch * scale);
    canvas.style.width = w + 'px';
    canvas.style.height = h + 'px';
    canvas.style.left = Math.floor((vw - w) / 2) + 'px';
    canvas.style.top = Math.floor((vh - h) / 2) + 'px';
  }

  // ------------------------------------------------------------------ connection

  let ws = null;
  let connecting = false;
  let attempts = 0;
  let reconnectTimer = 0;
  let stopped = false;      // the user or the Mac ended the session: don't reconnect on our own
  let streaming = false;    // frames are arriving on the current socket
  let everStreamed = false; // this page has shown the Mac's screen at least once
  let welcomed = false;
  let lastMessageAt = 0;
  let codecs = null;
  let serverName = '';
  let httpsPort = 0;
  let httpPort = 0;
  let lastScreenKey = '';

  function send(message) {
    if (!ws || ws.readyState !== 1) return;
    try { ws.send(JSON.stringify(message)); } catch (e) { /* closing */ }
  }

  function forcedJpeg() {
    if (params.get('codec') === 'jpeg') return true;
    try { return sessionStorage.getItem('screenmigo.jpeg') === '1'; } catch (e) { return false; }
  }

  async function detectCodecs() {
    if (forcedJpeg() || typeof VideoDecoder !== 'function' || typeof EncodedVideoChunk !== 'function') return ['jpeg'];
    const candidates = ['avc1.42C033', 'avc1.42E01F'];
    for (let i = 0; i < candidates.length; i++) {
      try {
        const result = await withTimeout(
          VideoDecoder.isConfigSupported({ codec: candidates[i], optimizeForLatency: true }), 1500);
        if (result && result.supported) return ['h264', 'jpeg'];
      } catch (e) { /* try the next one */ }
    }
    return ['jpeg'];
  }

  async function connect() {
    if (connecting || ws) return;
    connecting = true;
    clearTimeout(reconnectTimer);
    try {
      if (!codecs) codecs = await detectCodecs();
      const device = await getDevice();
      if (stopped) return;
      const socket = new WebSocket((location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/ws');
      socket.binaryType = 'arraybuffer';
      ws = socket;
      welcomed = false;
      socket.onopen = () => {
        if (ws !== socket) return;
        lastMessageAt = now();
        const info = screenInfo();
        lastScreenKey = screenKey(info);
        send({
          type: 'hello', clientId: sessionId, name: device.name, browser: device.browser, screen: info,
          codecs: codecs, key: store.get('key') || undefined, test: TEST, size: store.get('size') || undefined,
        });
      };
      socket.onmessage = (event) => {
        if (ws !== socket) return;
        lastMessageAt = now();
        if (typeof event.data === 'string') onText(event.data);
        else onBinary(event.data);
      };
      socket.onclose = () => {
        if (ws === socket) socketGone();
      };
      socket.onerror = () => { /* onclose follows */ };
    } catch (e) {
      console.warn('Screenmigo: connection failed', e);
      ws = null;
      socketGone();
    } finally {
      connecting = false;
    }
  }

  /** Closes the current socket without triggering the reconnect logic. */
  function dropSocket() {
    const socket = ws;
    ws = null;
    if (socket) {
      socket.onclose = null;
      socket.onmessage = null;
      try { socket.close(); } catch (e) { /* ignore */ }
    }
    streaming = false;
    welcomed = false;
    resetMedia();
  }

  function socketGone() {
    ws = null;
    streaming = false;
    welcomed = false;
    resetMedia();
    if (stopped) return;
    attempts++;
    const lost = "Can't reach Screenmigo on your Mac. Make sure the app is open and both devices are on the same network. Retrying…";
    if (!everStreamed) {
      if (attempts >= 3) showPanel('connecting', lost, { retry: 'Retry now' });
    } else if (attempts >= 6) {
      hidePill();
      showPanel('connecting', lost, { retry: 'Retry now' });
    } else {
      showPill('Reconnecting…');
    }
    scheduleReconnect();
  }

  function scheduleReconnect() {
    clearTimeout(reconnectTimer);
    const delay = Math.min(5000, 300 * Math.pow(1.6, Math.min(attempts, 10)));
    reconnectTimer = setTimeout(connect, delay);
  }

  function reconnectNow() {
    dropSocket();
    stopped = false;
    attempts = 0;
    connect();
  }

  // ------------------------------------------------------------------ messages

  function onText(text) {
    let msg;
    try { msg = JSON.parse(text); } catch (e) { return; }
    switch (msg.type) {
      case 'welcome': onWelcome(msg); break;
      case 'status': onStatus(msg); break;
      case 'config': onConfig(msg); break;
      case 'stats': serverStats = msg; renderStats(); break;
      case 'ping': send({ type: 'pong', t: msg.t }); break;
      case 'notice': if (msg.message) toast(msg.message, 6000); break;
      case 'size':
        if (msg.size) { store.set('size', msg.size); markSize(msg.size); }
        break;
      case 'bye': onBye(msg); break;
      default: break;
    }
  }

  function onWelcome(msg) {
    welcomed = true;
    attempts = 0;
    if (msg.server) serverName = msg.server;
    if (msg.key) store.set('key', msg.key);
    if (msg.httpsPort) httpsPort = msg.httpsPort;
    if (msg.size) markSize(msg.size);
    if (!everStreamed) showPanel('connecting', 'Connected to ' + (serverName || 'your Mac') + '. Starting the display…');
    syncScreen(); // the tablet may have rotated while we waited
    refreshMenu();
  }

  function onStatus(msg) {
    hidePill();
    if (msg.state === 'error') showPanel('error', msg.message || 'Something went wrong on the Mac.', { retry: 'Try again' });
    else showPanel('waiting', msg.message || 'Waiting for your Mac…');
  }

  function onBye(msg) {
    stopped = true;
    clearTimeout(reconnectTimer);
    dropSocket();
    hidePill();
    toggleMenu(false);
    stopKeepAwake();
    showPanel('bye', msg.message || 'Disconnected.', { retry: msg.reason === 'replaced' ? 'Use this window instead' : 'Reconnect' });
  }

  function onBinary(buffer) {
    if (!(buffer instanceof ArrayBuffer) || buffer.byteLength < 10) return;
    const view = new DataView(buffer);
    const kind = view.getUint8(0);
    const flags = view.getUint8(1);
    const id = view.getUint32(2, true);
    const sentAt = view.getUint32(6, true);
    const payload = new Uint8Array(buffer, 10);
    rxBytes += buffer.byteLength;
    streaming = true;
    if (kind === 1) onH264(id, sentAt, (flags & 1) !== 0, payload);
    else if (kind === 2) onJpeg(id, sentAt, payload);
    else ack(id, sentAt);
  }

  /** Tells the Mac a frame arrived; it keeps only a few frames in flight, so latency stays low. */
  function ack(id, sentAt) {
    send({ type: 'ack', id: id, t: sentAt });
  }

  function syncScreen() {
    const info = screenInfo();
    const key = screenKey(info);
    if (key === lastScreenKey || !welcomed) return;
    lastScreenKey = key;
    send({ type: 'resize', screen: info });
  }

  // ------------------------------------------------------------------ video: shared

  let currentCodec = '';
  let framesShown = 0;
  let decodeMs = 0;

  function onConfig(msg) {
    const width = msg.width | 0;
    const height = msg.height | 0;
    if (width > 0 && height > 0 && (canvas.width !== width || canvas.height !== height)) {
      canvas.width = width;
      canvas.height = height;
      layout();
    }
    currentCodec = msg.codec === 'h264' ? 'h264' : 'jpeg';
    if (currentCodec === 'h264') {
      configureH264(msg);
    } else {
      decoderConfig = null;
      closeDecoder();
    }
    refreshMenu();
  }

  function drawFrame(source, width, height) {
    if (width > 0 && height > 0 && (canvas.width !== width || canvas.height !== height)) {
      canvas.width = width;
      canvas.height = height;
      layout();
    }
    ctx.drawImage(source, 0, 0, canvas.width, canvas.height);
    framesShown++;
    if (!ui.pill.hidden) hidePill();
    if (!everStreamed) {
      everStreamed = true;
      firstFrame();
    } else if (panelState === 'connecting' || panelState === 'waiting' || panelState === 'error') {
      hidePanel();
    }
  }

  function noteDecodeTime(ms) {
    decodeMs = decodeMs ? decodeMs * 0.9 + ms * 0.1 : ms;
  }

  function resetMedia() {
    closeDecoder();
    jpegNext = null;
    deferredAcks = [];
    serverStats = null; // the Mac's numbers are stale once the connection is gone
  }

  // ------------------------------------------------------------------ video: H.264 (WebCodecs)

  let decoder = null;
  let decoderConfig = null;
  let waitingForKey = true;
  let lastKeyRequest = 0;
  let deferredAcks = [];
  let decoderFailures = [];
  const decodeStarts = new Map();

  function base64ToBytes(text) {
    const binary = atob(text);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return bytes;
  }

  function configureH264(msg) {
    const config = {
      codec: msg.codecString || 'avc1.42C033',
      codedWidth: msg.width,
      codedHeight: msg.height,
      optimizeForLatency: true,
    };
    if (msg.description) {
      try { config.description = base64ToBytes(msg.description); } catch (e) { /* malformed */ }
    }
    decoderConfig = config;
    createDecoder();
  }

  function createDecoder() {
    closeDecoder();
    if (!decoderConfig || typeof VideoDecoder !== 'function') return;
    let created = null;
    try {
      created = new VideoDecoder({
        output: (frame) => onDecodedFrame(created, frame),
        error: (error) => onDecoderError(created, error),
      });
      if (created.addEventListener) {
        created.addEventListener('dequeue', () => {
          if (decoder === created) flushAcks(false);
        });
      }
      created.configure(decoderConfig);
    } catch (e) {
      decoder = created;
      onDecoderError(created, e);
      return;
    }
    decoder = created;
    waitingForKey = true;
  }

  function closeDecoder() {
    const old = decoder;
    decoder = null;
    flushAcks(true);
    decodeStarts.clear();
    if (old && old.state !== 'closed') {
      try { old.close(); } catch (e) { /* ignore */ }
    }
  }

  function onH264(id, sentAt, isKey, data) {
    if ((!decoder || decoder.state === 'closed') && decoderConfig) createDecoder();
    if (!decoder || decoder.state !== 'configured') {
      ack(id, sentAt);
      return;
    }
    if (waitingForKey) {
      if (!isKey) {
        ack(id, sentAt);
        requestKeyframe(false);
        return;
      }
      waitingForKey = false;
    }
    const timestamp = id * 1000; // µs; only has to increase
    try {
      decoder.decode(new EncodedVideoChunk({ type: isKey ? 'key' : 'delta', timestamp: timestamp, data: data }));
    } catch (e) {
      ack(id, sentAt);
      onDecoderError(decoder, e);
      return;
    }
    decodeStarts.set(timestamp, now());
    if (decodeStarts.size > 240) decodeStarts.clear();
    // Ack right away, unless the decoder is falling behind: then hold the acks so the Mac
    // stops sending until we catch up.
    if (decoder.decodeQueueSize > 2) deferredAcks.push([id, sentAt]);
    else ack(id, sentAt);
  }

  function flushAcks(force) {
    if (!deferredAcks.length) return;
    if (!force && decoder && decoder.decodeQueueSize > 2) return;
    const pending = deferredAcks;
    deferredAcks = [];
    for (let i = 0; i < pending.length; i++) ack(pending[i][0], pending[i][1]);
  }

  function onDecodedFrame(owner, frame) {
    if (owner !== decoder) {
      frame.close();
      return;
    }
    const started = decodeStarts.get(frame.timestamp);
    if (started !== undefined) {
      decodeStarts.delete(frame.timestamp);
      noteDecodeTime(now() - started);
    }
    try {
      drawFrame(frame, frame.displayWidth, frame.displayHeight);
    } finally {
      frame.close();
    }
    flushAcks(false);
  }

  function onDecoderError(owner, error) {
    if (owner && owner !== decoder) return;
    console.warn('Screenmigo: video decoder error', error);
    closeDecoder();
    const t = now();
    decoderFailures = decoderFailures.filter((at) => t - at < 15000);
    decoderFailures.push(t);
    if ((error && error.name === 'NotSupportedError') || decoderFailures.length >= 3) {
      switchToJpeg();
      return;
    }
    // Start over with a fresh decoder and a fresh keyframe.
    setTimeout(() => {
      if (!decoder && decoderConfig && ws && currentCodec === 'h264') {
        createDecoder();
        requestKeyframe(true);
      }
    }, 50);
  }

  function requestKeyframe(reset) {
    const t = now();
    if (!reset && t - lastKeyRequest < 500) return;
    lastKeyRequest = t;
    send({ type: 'keyframe', reset: !!reset });
  }

  /** This browser's H.264 decoder isn't coping: reconnect asking for JPEG frames instead. */
  function switchToJpeg() {
    if (codecs && codecs.length === 1 && codecs[0] === 'jpeg') return;
    codecs = ['jpeg'];
    try { sessionStorage.setItem('screenmigo.jpeg', '1'); } catch (e) { /* ignore */ }
    decoderConfig = null;
    toast('Switched to compatibility mode: this browser had trouble decoding the video.', 6000);
    reconnectNow();
  }

  // ------------------------------------------------------------------ video: JPEG

  let jpegNext = null;
  let jpegBusy = false;

  function onJpeg(id, sentAt, data) {
    // Only the newest frame matters: one still waiting to be decoded is skipped.
    if (jpegNext) ack(jpegNext.id, jpegNext.sentAt);
    jpegNext = { id: id, sentAt: sentAt, data: data, socket: ws };
    if (!jpegBusy) pumpJpeg();
  }

  async function pumpJpeg() {
    jpegBusy = true;
    while (jpegNext) {
      const job = jpegNext;
      jpegNext = null;
      const started = now();
      try {
        const image = await decodeJpeg(job.data);
        if (job.socket === ws) {
          drawFrame(image, image.naturalWidth || image.width, image.naturalHeight || image.height);
          noteDecodeTime(now() - started);
        }
        if (image.close) image.close();
      } catch (e) {
        console.warn('Screenmigo: JPEG decode failed', e);
      }
      if (job.socket === ws) ack(job.id, job.sentAt);
    }
    jpegBusy = false;
  }

  function decodeJpeg(bytes) {
    const blob = new Blob([bytes], { type: 'image/jpeg' });
    if (window.createImageBitmap) return createImageBitmap(blob);
    return new Promise((resolve, reject) => {
      const url = URL.createObjectURL(blob);
      const image = new Image();
      image.onload = () => { URL.revokeObjectURL(url); resolve(image); };
      image.onerror = (e) => { URL.revokeObjectURL(url); reject(e); };
      image.src = url;
    });
  }

  // ------------------------------------------------------------------ input

  const SLOP = 10;            // CSS px a finger may wander and still count as a tap
  const LONG_PRESS_MS = 550;  // hold this long for a right-click
  const touches = new Map();  // pointerId → { x, y } in client coordinates
  const swallowed = {};       // pointers whose gesture only closed the menu
  let gesture = null;
  let lastTap = null;
  let inertia = null;
  let mouseButtons = 0;
  let penButton = -1;

  function sendInput(message) {
    if (!streaming) return;
    message.type = 'input';
    send(message);
  }

  /** Client coordinates → 0…1 across the Mac's display. */
  function norm(clientX, clientY) {
    const rect = canvas.getBoundingClientRect();
    const x = Math.min(Math.max((clientX - rect.left) / rect.width, 0), 1);
    const y = Math.min(Math.max((clientY - rect.top) / rect.height, 0), 1);
    return { x: round5(x), y: round5(y) };
  }

  function onPointerDown(e) {
    if (e.cancelable) e.preventDefault();
    if (!ui.menu.hidden) {
      toggleMenu(false);
      swallowed[e.pointerId] = true;
      return;
    }
    if (keepAwakeWanted) startKeepAwake(); // re-arm with a fresh user gesture if it lapsed
    if (canvas.setPointerCapture) {
      try { canvas.setPointerCapture(e.pointerId); } catch (err) { /* ignore */ }
    }
    route(e);
  }

  function onPointerMove(e) {
    if (swallowed[e.pointerId]) return;
    route(e);
  }

  function onPointerEnd(e) {
    if (swallowed[e.pointerId]) {
      delete swallowed[e.pointerId];
      return;
    }
    route(e);
  }

  function route(e) {
    if (e.pointerType === 'touch') {
      if (e.type === 'pointerdown') touchDown(e);
      else if (e.type === 'pointermove') touchMove(e);
      else touchEnd(e, e.type === 'pointercancel');
    } else if (e.pointerType === 'pen') {
      pen(e);
    } else {
      mouse(e);
    }
  }

  // Mouse: buttons map directly (DOM bit → protocol button: left 0, right 1, middle 2).
  const MOUSE_BITS = [[1, 0], [2, 1], [4, 2]];
  function mouse(e) {
    const p = norm(e.clientX, e.clientY);
    const buttons = e.type === 'pointercancel' ? 0 : (e.buttons & 7);
    const changed = buttons ^ mouseButtons;
    if (!changed) {
      if (e.type === 'pointermove') sendInput({ e: 'move', x: p.x, y: p.y });
      return;
    }
    for (let i = 0; i < MOUSE_BITS.length; i++) {
      const bit = MOUSE_BITS[i][0];
      if (changed & bit) sendInput({ e: (buttons & bit) ? 'down' : 'up', x: p.x, y: p.y, b: MOUSE_BITS[i][1] });
    }
    mouseButtons = buttons;
  }

  // Pen: the tip clicks (with pressure), the barrel button makes it a right-click, hovering moves the pointer.
  function pen(e) {
    const ending = e.type === 'pointerup' || e.type === 'pointercancel';
    const contact = !ending && (e.buttons & (1 | 32)) !== 0;
    const pressure = round3(e.pressure > 0 ? e.pressure : 0.5);
    const p = norm(e.clientX, e.clientY);
    if (contact && penButton < 0) {
      penButton = (e.buttons & 2) ? 1 : 0;
      sendInput({ e: 'down', x: p.x, y: p.y, b: penButton, p: pressure });
    } else if (!contact && penButton >= 0) {
      sendInput({ e: 'up', x: p.x, y: p.y, b: penButton });
      penButton = -1;
    } else if (e.type === 'pointermove') {
      const points = penButton >= 0 && e.getCoalescedEvents ? e.getCoalescedEvents() : [];
      if (points.length > 1) {
        for (let i = 0; i < points.length; i++) {
          const q = norm(points[i].clientX, points[i].clientY);
          sendInput({ e: 'move', x: q.x, y: q.y, p: round3(points[i].pressure > 0 ? points[i].pressure : 0.5) });
        }
      } else {
        const message = { e: 'move', x: p.x, y: p.y };
        if (penButton >= 0) message.p = pressure;
        sendInput(message);
      }
    }
  }

  // Touch: tap = click, drag = drag, long-press or two-finger tap = right-click,
  // two-finger drag = scroll (with momentum), three-finger tap = menu.
  function centroid() {
    let x = 0;
    let y = 0;
    touches.forEach((t) => { x += t.x; y += t.y; });
    const n = touches.size || 1;
    return { x: x / n, y: y / n };
  }

  function touchDown(e) {
    stopInertia();
    touches.set(e.pointerId, { x: e.clientX, y: e.clientY });
    const count = touches.size;
    if (count === 1) {
      gesture = { kind: 'pending', id: e.pointerId, sx: e.clientX, sy: e.clientY, t0: now(), fingers: 1 };
      gesture.timer = setTimeout(longPress, LONG_PRESS_MS);
      return;
    }
    if (!gesture) {
      gesture = { kind: 'ignore', fingers: count };
      return;
    }
    gesture.fingers = Math.max(gesture.fingers || 0, count);
    const c = centroid();
    if (gesture.kind === 'pending' && count === 2) {
      clearTimeout(gesture.timer);
      gesture.kind = 'two';
      gesture.sx = c.x;
      gesture.sy = c.y;
      gesture.lx = c.x;
      gesture.ly = c.y;
      gesture.moved = false;
      gesture.samples = [{ t: now(), x: c.x, y: c.y }];
      const p = norm(c.x, c.y);
      sendInput({ e: 'move', x: p.x, y: p.y }); // the Mac scrolls whatever is under the pointer
    } else if (gesture.kind === 'two' && count === 3 && !gesture.moved) {
      gesture.kind = 'three';
      gesture.sx = c.x;
      gesture.sy = c.y;
    } else if (gesture.kind === 'two') {
      gesture.lx = c.x; // avoid a jump when the centroid shifts
      gesture.ly = c.y;
    }
  }

  function touchMove(e) {
    const t = touches.get(e.pointerId);
    if (!t || !gesture) return;
    t.x = e.clientX;
    t.y = e.clientY;
    if (gesture.kind === 'pending') {
      if (Math.hypot(t.x - gesture.sx, t.y - gesture.sy) <= SLOP) return;
      clearTimeout(gesture.timer);
      gesture.kind = 'drag';
      const s = norm(gesture.sx, gesture.sy);
      sendInput({ e: 'move', x: s.x, y: s.y });
      sendInput({ e: 'down', x: s.x, y: s.y, b: 0 });
      const p = norm(t.x, t.y);
      sendInput({ e: 'move', x: p.x, y: p.y });
    } else if (gesture.kind === 'drag') {
      if (e.pointerId !== gesture.id) return;
      const p = norm(t.x, t.y);
      sendInput({ e: 'move', x: p.x, y: p.y });
    } else if (gesture.kind === 'two') {
      const c = centroid();
      if (!gesture.moved) {
        if (Math.hypot(c.x - gesture.sx, c.y - gesture.sy) <= SLOP) return;
        gesture.moved = true;
      }
      scrollBy(c.x - gesture.lx, c.y - gesture.ly);
      gesture.lx = c.x;
      gesture.ly = c.y;
      const t0 = now();
      gesture.samples.push({ t: t0, x: c.x, y: c.y });
      while (gesture.samples.length > 2 && t0 - gesture.samples[0].t > 120) gesture.samples.shift();
    } else if (gesture.kind === 'three') {
      const c = centroid();
      if (Math.hypot(c.x - gesture.sx, c.y - gesture.sy) > SLOP * 3) gesture.kind = 'ignore';
    }
  }

  function touchEnd(e, cancelled) {
    const t = touches.get(e.pointerId);
    touches.delete(e.pointerId);
    if (!gesture) return;
    if (gesture.kind === 'pending') {
      clearTimeout(gesture.timer);
      if (!cancelled) tap(gesture.sx, gesture.sy);
      gesture.kind = 'ignore';
    } else if (gesture.kind === 'drag') {
      if (e.pointerId === gesture.id) {
        const p = t ? norm(t.x, t.y) : null;
        sendInput(p ? { e: 'up', x: p.x, y: p.y, b: 0 } : { e: 'up', b: 0 });
        gesture.kind = 'ignore';
      }
    } else if (gesture.kind === 'two') {
      if (touches.size < 2) {
        if (!cancelled && !gesture.moved && gesture.fingers === 2 && now() - gesture.t0 < 450) {
          const p = norm(gesture.sx, gesture.sy);
          sendInput({ e: 'click', x: p.x, y: p.y, b: 1 });
        } else if (!cancelled && gesture.moved) {
          startInertia(gesture.samples);
        }
        gesture.kind = 'ignore';
      }
    } else if (gesture.kind === 'three') {
      if (touches.size === 0 && !cancelled && now() - gesture.t0 < 700) toggleMenu();
    }
    if (touches.size === 0) gesture = null;
  }

  function longPress() {
    if (!gesture || gesture.kind !== 'pending' || touches.size !== 1) return;
    gesture.kind = 'press';
    const p = norm(gesture.sx, gesture.sy);
    sendInput({ e: 'click', x: p.x, y: p.y, b: 1 });
    if (navigator.vibrate) {
      try { navigator.vibrate(12); } catch (e) { /* ignore */ }
    }
  }

  function tap(clientX, clientY) {
    const t = now();
    let p = norm(clientX, clientY);
    // Fingers land in slightly different spots: snap a quick second tap onto the first so the
    // Mac sees a double-click.
    if (lastTap && t - lastTap.t < 500 && Math.hypot(clientX - lastTap.cx, clientY - lastTap.cy) < 28) p = lastTap.p;
    lastTap = { t: t, cx: clientX, cy: clientY, p: p };
    sendInput({ e: 'click', x: p.x, y: p.y, b: 0 });
  }

  /** Scrolls by a finger movement in CSS pixels; the content follows the fingers. */
  function scrollBy(dx, dy) {
    const rect = canvas.getBoundingClientRect();
    if (!rect.width || !rect.height || (!dx && !dy)) return;
    sendInput({ e: 'scroll', dx: round5(dx / rect.width), dy: round5(dy / rect.height) });
  }

  function startInertia(samples) {
    if (!samples || samples.length < 2) return;
    const last = samples[samples.length - 1];
    if (now() - last.t > 80) return; // the fingers rested before lifting
    const first = samples[0];
    const dt = last.t - first.t;
    if (dt <= 0) return;
    const vx = (last.x - first.x) / dt;
    const vy = (last.y - first.y) / dt;
    if (Math.hypot(vx, vy) < 0.3) return; // px per ms
    inertia = { vx: vx, vy: vy, last: now(), raf: 0 };
    inertia.raf = requestAnimationFrame(stepInertia);
  }

  function stepInertia(timestamp) {
    if (!inertia) return;
    const dt = Math.max(0, Math.min(50, timestamp - inertia.last));
    inertia.last = timestamp;
    const decay = Math.pow(0.9965, dt);
    inertia.vx *= decay;
    inertia.vy *= decay;
    scrollBy(inertia.vx * dt, inertia.vy * dt);
    if (Math.hypot(inertia.vx, inertia.vy) < 0.02) {
      inertia = null;
      return;
    }
    inertia.raf = requestAnimationFrame(stepInertia);
  }

  function stopInertia() {
    if (!inertia) return;
    cancelAnimationFrame(inertia.raf);
    inertia = null;
  }

  function onWheel(e) {
    e.preventDefault();
    const rect = canvas.getBoundingClientRect();
    let dx = e.deltaX;
    let dy = e.deltaY;
    if (e.deltaMode === 1) { dx *= 18; dy *= 18; } else if (e.deltaMode === 2) { dx *= rect.width; dy *= rect.height; }
    scrollBy(-dx, -dy); // wheel deltas say where the view goes; the Mac wants where the content goes
  }

  canvas.addEventListener('pointerdown', onPointerDown);
  canvas.addEventListener('pointermove', onPointerMove);
  canvas.addEventListener('pointerup', onPointerEnd);
  canvas.addEventListener('pointercancel', onPointerEnd);
  canvas.addEventListener('wheel', onWheel, { passive: false });
  canvas.addEventListener('contextmenu', (e) => e.preventDefault());
  // Stop the browser from zooming, scrolling or pulling to refresh.
  document.addEventListener('touchmove', (e) => { if (e.target === canvas) e.preventDefault(); }, { passive: false });
  document.addEventListener('gesturestart', (e) => e.preventDefault());
  document.addEventListener('dblclick', (e) => e.preventDefault());

  // ------------------------------------------------------------------ fullscreen & keeping awake

  async function enterFullscreen() {
    const root = document.documentElement;
    try {
      if (root.requestFullscreen) await root.requestFullscreen({ navigationUI: 'hide' });
      else if (root.webkitRequestFullscreen) root.webkitRequestFullscreen();
    } catch (e) {
      console.warn('Screenmigo: full screen refused', e);
    }
  }

  async function exitFullscreen() {
    try {
      if (document.exitFullscreen) await document.exitFullscreen();
      else if (document.webkitExitFullscreen) document.webkitExitFullscreen();
    } catch (e) { /* ignore */ }
  }

  let keepAwakeWanted = false;
  let wakeLock = null;
  let wakeLockPending = false;
  let awakeVideo = null;

  /** Stops the tablet from dimming: Wake Lock where allowed, otherwise a tiny silent video. */
  async function startKeepAwake() {
    keepAwakeWanted = true;
    if (document.hidden) return;
    if (navigator.wakeLock && window.isSecureContext) {
      if (wakeLock || wakeLockPending) return;
      wakeLockPending = true;
      try {
        const lock = await navigator.wakeLock.request('screen');
        wakeLock = lock;
        lock.addEventListener('release', () => { if (wakeLock === lock) wakeLock = null; });
        return;
      } catch (e) {
        console.warn('Screenmigo: wake lock refused', e);
      } finally {
        wakeLockPending = false;
      }
    }
    startVideoKeepAwake();
  }

  function startVideoKeepAwake() {
    if (awakeVideo) {
      if (awakeVideo.paused) awakeVideo.play().catch(() => {});
      return;
    }
    const source = document.createElement('canvas');
    if (!source.captureStream) return;
    source.width = 16;
    source.height = 16;
    const g = source.getContext('2d');
    let tick = 0;
    const paint = () => {
      g.fillStyle = (tick++ % 2) ? '#010101' : '#000000';
      g.fillRect(0, 0, 16, 16);
    };
    paint();
    setInterval(paint, 1000);
    const video = document.createElement('video');
    video.muted = true;
    video.setAttribute('muted', '');
    video.setAttribute('playsinline', '');
    video.className = 'keep-awake';
    video.srcObject = source.captureStream(2);
    document.body.appendChild(video);
    video.play().catch(() => {});
    awakeVideo = video;
  }

  function stopKeepAwake() {
    keepAwakeWanted = false;
    if (wakeLock) {
      wakeLock.release().catch(() => {});
      wakeLock = null;
    }
    if (awakeVideo) awakeVideo.pause();
  }

  // ------------------------------------------------------------------ overlay, menu, stats

  let panelState = 'connecting';
  let promptDismissed = false;
  let statsVisible = store.get('stats') === '1';
  let serverStats = null;
  let lastFramesShown = 0;
  let fpsShown = 0;
  let rxBytes = 0;
  let rxMbps = 0;
  let toastTimer = 0;
  let menuWakeTimer = 0;

  function setButton(button, label) {
    if (!label) {
      button.hidden = true;
      return;
    }
    if (typeof label === 'string') button.textContent = label;
    button.hidden = false;
  }

  function showPanel(state, text, options) {
    const o = options || {};
    panelState = state;
    ui.status.textContent = text;
    setButton(ui.start, o.start);
    setButton(ui.later, o.later);
    setButton(ui.retry, o.retry);
    ui.overlay.hidden = false;
    updateLinks();
  }

  function hidePanel() {
    panelState = 'hidden';
    ui.overlay.hidden = true;
  }

  function firstFrame() {
    ui.menuButton.hidden = false;
    wakeMenuButton();
    if (TEST) toast('Test pattern: no display was added to your Mac.');
    if (promptDismissed || isFullscreen() || isStandalone()) {
      hidePanel();
      startKeepAwake();
      return;
    }
    const canFullscreen = fullscreenSupported();
    showPanel('prompt', 'Connected to ' + (serverName || 'your Mac') + '.', {
      start: canFullscreen ? 'Start full screen' : 'Start',
      later: canFullscreen,
    });
  }

  function showPill(text) {
    ui.pill.textContent = text;
    ui.pill.hidden = false;
  }

  function hidePill() {
    ui.pill.hidden = true;
  }

  function toast(text, ms) {
    ui.toast.textContent = text;
    ui.toast.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { ui.toast.hidden = true; }, ms || 4000);
  }

  function wakeMenuButton() {
    ui.menuButton.classList.add('awake');
    clearTimeout(menuWakeTimer);
    menuWakeTimer = setTimeout(() => ui.menuButton.classList.remove('awake'), 2500);
  }

  function transportLabel() {
    if (LOCAL) return 'USB / local';
    return location.protocol === 'https:' ? 'Wi-Fi · HD' : 'Wi-Fi';
  }

  function linkFragment() {
    const key = store.get('key');
    return '#' + (key ? 'k=' + encodeURIComponent(key) + '&' : '') + 'id=' + encodeURIComponent(clientId);
  }

  /** HD mode: the same page over HTTPS, where the browser allows hardware video decoding. */
  function hdUrl() {
    if (!httpsPort || !store.get('key') || window.isSecureContext || LOCAL) return '';
    return 'https://' + location.hostname + ':' + httpsPort + '/' + (TEST ? '?test=1' : '') + linkFragment();
  }

  function updateLinks() {
    const hd = hdUrl();
    ui.hd.hidden = !hd || !(panelState === 'prompt' || (panelState === 'connecting' && welcomed));
    ui.menuHd.hidden = !hd;
    if (hd) {
      ui.hdLink.href = hd;
      ui.menuHd.href = hd;
    }
    // In HD mode, offer the plain connection if this one never worked.
    const fallback = location.protocol === 'https:' && !LOCAL && !everStreamed && attempts >= 3;
    ui.fallback.hidden = !fallback;
    if (fallback) {
      const port = httpPort || (Number(location.port) - 1);
      ui.fallback.href = 'http://' + location.hostname + ':' + port + '/' + (TEST ? '?test=1' : '') + linkFragment();
    }
  }

  function markSize(size) {
    const buttons = ui.sizeSeg.querySelectorAll('button[data-size]');
    for (let i = 0; i < buttons.length; i++) {
      buttons[i].classList.toggle('on', buttons[i].getAttribute('data-size') === size);
    }
  }

  function toggleMenu(open) {
    const show = open === undefined ? ui.menu.hidden : open;
    ui.menu.hidden = !show;
    if (show) refreshMenu();
    else wakeMenuButton();
  }

  function refreshMenu() {
    ui.menuTitle.textContent = serverName ? 'Connected to ' + serverName : 'Screenmigo';
    const parts = [];
    if (currentCodec) parts.push(currentCodec === 'h264' ? 'H.264' : 'JPEG');
    if (canvas.width > 16) parts.push(canvas.width + '×' + canvas.height);
    parts.push(transportLabel());
    ui.menuSub.textContent = parts.join(' · ');
    ui.fsBtn.hidden = !fullscreenSupported();
    ui.fsBtn.textContent = isFullscreen() ? 'Exit full screen' : 'Full screen';
    ui.statsBtn.textContent = statsVisible ? 'Hide stats' : 'Show stats';
    updateLinks();
  }

  function renderStats() {
    ui.stats.hidden = !statsVisible;
    if (!statsVisible) return;
    const s = serverStats || {};
    const codec = s.codec || (currentCodec === 'jpeg' ? 'JPEG' : currentCodec ? 'H.264' : '–');
    ui.stats.textContent = [
      codec + '  ' + canvas.width + '×' + canvas.height + '  ' + transportLabel(),
      fpsShown + ' fps shown · ' + (s.fps !== undefined ? s.fps : '–') + ' sent · ' + rxMbps.toFixed(1) + ' Mbps',
      'latency ' + (s.latency >= 0 ? Math.round(s.latency) + ' ms' : '–') + ' · decode ' + decodeMs.toFixed(1) + ' ms',
    ].join('\n');
  }

  ui.start.addEventListener('click', () => {
    promptDismissed = true;
    hidePanel();
    if (fullscreenSupported()) enterFullscreen();
    startKeepAwake();
  });

  ui.later.addEventListener('click', () => {
    promptDismissed = true;
    hidePanel();
    startKeepAwake();
  });

  ui.retry.addEventListener('click', () => {
    showPanel('connecting', 'Connecting to ' + (serverName || 'your Mac') + '…');
    reconnectNow();
  });

  ui.menuButton.addEventListener('click', (e) => {
    e.stopPropagation();
    toggleMenu();
  });

  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && !ui.menu.hidden) toggleMenu(false);
  });

  ui.sizeSeg.addEventListener('click', (e) => {
    const button = e.target.closest ? e.target.closest('button[data-size]') : null;
    if (!button) return;
    const size = button.getAttribute('data-size');
    markSize(size);
    store.set('size', size);
    send({ type: 'size', size: size });
  });

  ui.fsBtn.addEventListener('click', () => {
    toggleMenu(false);
    if (isFullscreen()) exitFullscreen();
    else enterFullscreen();
    startKeepAwake();
  });

  ui.statsBtn.addEventListener('click', () => {
    statsVisible = !statsVisible;
    store.set('stats', statsVisible ? '1' : null);
    renderStats();
    refreshMenu();
  });

  ui.hideBtn.addEventListener('click', () => {
    toggleMenu(false);
    ui.menuButton.hidden = true;
    toast('Menu button hidden. Tap with three fingers to open the menu.', 5000);
  });

  ui.disconnectBtn.addEventListener('click', () => {
    toggleMenu(false);
    stopped = true;
    clearTimeout(reconnectTimer);
    send({ type: 'bye' });
    // Give the goodbye a moment to leave before closing.
    const socket = ws;
    ws = null;
    if (socket) {
      socket.onclose = null;
      socket.onmessage = null;
      setTimeout(() => { try { socket.close(); } catch (e) { /* ignore */ } }, 150);
    }
    streaming = false;
    resetMedia();
    hidePill();
    stopKeepAwake();
    if (isFullscreen()) exitFullscreen();
    showPanel('bye', 'Disconnected. The extra display was removed from your Mac.', { retry: 'Connect again' });
  });

  // ------------------------------------------------------------------ lifecycle

  let resizeTimer = 0;
  function onViewportChange() {
    layout();
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(syncScreen, 350);
  }
  window.addEventListener('resize', onViewportChange);
  if (screen.orientation && screen.orientation.addEventListener) {
    screen.orientation.addEventListener('change', onViewportChange);
  }
  const onFullscreenChange = () => {
    onViewportChange();
    refreshMenu();
  };
  document.addEventListener('fullscreenchange', onFullscreenChange);
  document.addEventListener('webkitfullscreenchange', onFullscreenChange);

  document.addEventListener('visibilitychange', () => {
    if (document.hidden) return;
    if (keepAwakeWanted) startKeepAwake();
    if (ws && streaming) {
      requestKeyframe(true); // refresh the picture after being in the background
    } else if (!ws && !stopped && !connecting) {
      attempts = 0;
      connect();
    }
  });

  window.addEventListener('online', () => {
    if (!ws && !stopped && !connecting) {
      attempts = 0;
      connect();
    }
  });

  setInterval(() => {
    fpsShown = framesShown - lastFramesShown;
    lastFramesShown = framesShown;
    rxMbps = (rxBytes * 8) / 1e6;
    rxBytes = 0;
    renderStats();
    // The Mac sends something at least every 2 s while streaming. Silence means the link died
    // without closing (Wi-Fi dropped, Mac asleep): start over rather than wait for TCP to notice.
    if (ws && streaming && !document.hidden && now() - lastMessageAt > 7000) {
      console.warn('Screenmigo: connection went quiet; reconnecting');
      dropSocket();
      socketGone();
    }
  }, 1000);

  function fetchInfo() {
    if (!window.fetch) return;
    fetch('/api/info', { cache: 'no-store' })
      .then((response) => (response.ok ? response.json() : null))
      .then((info) => {
        if (!info) return;
        if (!serverName && info.name) serverName = info.name;
        if (info.httpsPort) httpsPort = info.httpsPort;
        if (info.httpPort) httpPort = info.httpPort;
        if (panelState === 'connecting' && !welcomed && !everStreamed && attempts < 3 && serverName) {
          ui.status.textContent = 'Connecting to ' + serverName + '…';
        }
        refreshMenu();
      })
      .catch(() => { /* the WebSocket reports problems */ });
  }

  markSize(store.get('size') || 'standard');
  renderStats();
  layout();
  fetchInfo();
  connect();
})();
