import { cameraAction, cameraListRow } from './cameras.js';
import { cmd, state } from './core.js';
import { watchUpdates } from './live.js';
import { messageLanguage, voiceText } from './localization.js';
import { hintRow } from './widgets.js';

/* ---- Wake word diagnostics ---- */
// The activations and near misses wake word diagnostics saved, as two groups
// under its switch, mirroring the device's page. Clips play here in the
// browser, not on the kiosk: whoever is reading this is usually not in the
// room.

let player = null; // { id, audio, url, stopAt, repaint }
const waveforms = new Set(); // ids whose waveform is open
const clips = new Map(); // id -> Promise<Int16Array>, decoded once
// The open waveform panels by activation id, each with the one call that
// moves its playhead. A panel is rebuilt whenever the list is, so this always
// holds the one on screen.
const panels = new Map();
let playheadFrame = 0;

function stopPlayback() {
  if (!player) return;
  const { id } = player;
  player.audio.pause();
  URL.revokeObjectURL(player.url);
  player = null;
  panels.get(id)?.playhead(null);
}

// Moves the playing clip's playhead once a frame until it stops.
function trackPlayhead() {
  cancelAnimationFrame(playheadFrame);
  const step = () => {
    if (!player) { playheadFrame = 0; return; }
    const ms = player.audio.currentTime * 1000;
    // Playing one part of the clip: stop where it ends.
    if (player.stopAt !== null && ms >= player.stopAt) {
      const { repaint } = player;
      stopPlayback();
      repaint();
      playheadFrame = 0;
      return;
    }
    panels.get(player.id)?.playhead(ms);
    playheadFrame = requestAnimationFrame(step);
  };
  playheadFrame = requestAnimationFrame(step);
}

function db(value) {
  return typeof value === 'number' ? `${value.toFixed(1)} dBFS` : '-∞ dBFS';
}

function stats(a) {
  return [
    typeof a.score === 'number' ? `${voiceText('Score')} ${a.score.toFixed(3)}` : null,
    typeof a.threshold === 'number' ? `${voiceText('Threshold')} ${a.threshold.toFixed(3)}` : null,
    `${voiceText('Peak level')} ${db(a.peakDb)}`,
    `${voiceText('Average level')} ${db(a.rmsDb)}`,
  ].filter(Boolean).join(' · ');
}

function when(a) {
  return new Date(a.at).toLocaleString(messageLanguage(), {
    weekday: 'short', month: 'short', day: 'numeric',
    hour: 'numeric', minute: '2-digit', second: '2-digit',
  });
}

async function clipBytes(a) {
  const r = await cmd('getWakeWordActivationAudio', { id: a.id });
  if (!r.ok) throw new Error(r.error || 'no clip');
  return {
    bytes: Uint8Array.from(atob(r.data.base64), (c) => c.charCodeAt(0)),
    mimeType: r.data.mimeType,
  };
}

async function clipUrl(a) {
  const { bytes, mimeType } = await clipBytes(a);
  return URL.createObjectURL(new Blob([bytes], { type: mimeType }));
}

// The clip's samples: the 16 kHz mono PCM16 behind the 44 byte header the
// device wrote.
function clipSamples(a) {
  if (!clips.has(a.id)) {
    clips.set(a.id, clipBytes(a).then(({ bytes }) => {
      const body = bytes.slice(44);
      return new Int16Array(body.buffer, 0, body.length >> 1);
    }));
  }
  return clips.get(a.id);
}

const seconds = (ms) => `${(ms / 1000).toFixed(2)} s`;

// Who got each stretch of a wake word clip. Mirrors WakeClipMarks.regions on
// the device, so the two pages draw the same picture.
//
// The wake word model heard everything up to where the detector fired.
// Home Assistant was sent everything from sentFromMs on. A stretch both got is where an
// engine that can tell where the wake word ended handed over before
// detecting it. A stretch from the cut (trimMs) to where sending began was
// meant for Home Assistant and never got there: the buffer had already lost
// it, whoever else heard it.
function regionsOf(marks, durationMs) {
  const sent = typeof marks.sentFromMs === 'number' ? marks.sentFromMs : null;
  const fired = typeof marks.firedMs === 'number' ? marks.firedMs : marks.detectedMs;
  const edges = [0, durationMs, fired, marks.trimMs, ...(sent === null ? [] : [sent])]
    .filter((t) => t >= 0 && t <= durationMs);
  const sorted = [...new Set(edges)].sort((a, b) => a - b);
  const out = [];
  for (let i = 0; i + 1 < sorted.length; i++) {
    const from = sorted[i];
    const to = sorted[i + 1];
    const heard = from < fired;
    const got = sent !== null && from >= sent;
    const lost = sent !== null && from >= marks.trimMs && from < sent;
    const kind = lost ? 'dropped' : heard && got ? 'both' : heard ? 'model' : got ? 'sent' : null;
    if (!kind) continue;
    const last = out[out.length - 1];
    if (last && last.kind === kind && last.to === from) last.to = to;
    else out.push({ kind, from, to });
  }
  return out;
}

const REGION_NAMES = {
  model: 'Wake word model only',
  both: 'Both',
  sent: 'Home Assistant only',
  dropped: 'Dropped',
};
// The line for when the app processed the model's detection.
const DETECTION_COLOR = '--error';
// The pointer is on the line when it is within this many pixels of it.
const MARK_REACH = 6;
// What a stretch is filled with, one colour for each who got it. Fixed hues,
// not the theme's: the model's blue and the grey of what was lost have to
// stay apart whatever the theme.
const MODEL_BLUE = '#2f80ed';
const SENT_GREEN = '#27ae60';
const DROPPED_GREY = '#7a7a7a';
const REGION_COLORS = {
  model: [MODEL_BLUE],
  both: [MODEL_BLUE, SENT_GREEN],
  sent: [SENT_GREEN],
  dropped: [DROPPED_GREY],
};

// Diagonal stripes over [x, y, w, h], for a stretch that was lost: told apart
// from the flat tints by pattern as well as by colour.
function hatch(g, x, y, w, h, alpha) {
  g.save();
  g.beginPath();
  g.rect(x, y, w, h);
  g.clip();
  g.strokeStyle = DROPPED_GREY;
  g.globalAlpha = alpha;
  g.lineWidth = 2;
  for (let sx = x - h; sx < x + w; sx += 6) {
    g.beginPath();
    g.moveTo(sx, y + h);
    g.lineTo(sx + h, y);
    g.stroke();
  }
  g.restore();
}

function describeRegion(region, marks) {
  switch (region.kind) {
    case 'model':
      return marks.trimAligned
        ? voiceText('Only the wake word model heard this. It runs up to where the wake word ended.')
        : voiceText("Only the wake word model heard this. This engine can't tell exactly where the wake word ended, so this runs up to the point it was detected.");
    case 'both':
      return voiceText('Heard by the wake word model and sent to Home Assistant.');
    case 'sent':
      return voiceText('Sent to Home Assistant.');
    default:
      return voiceText('This should have been sent to Home Assistant, but never was. The app only keeps a short buffer of recent audio while it connects, and this had already dropped out of it.');
  }
}

// "0.77s": a time or length with no space, for a title.
const secs = (ms) => `${(ms / 1000).toFixed(2)}s`;

// "Wake word model only - 0.77s (0.00s-0.77s)": what it is, how long, and
// where in the clip.
const regionTitle = (r) =>
  `${voiceText(REGION_NAMES[r.kind])} - ${secs(r.to - r.from)} (${secs(r.from)}-${secs(r.to)})`;

const detectionTitle = (marks) =>
  `${voiceText('Processed detection from model')} - ${secs(marks.detectedMs)}`;

const detectionDescription = () => voiceText(
  'The app received the detection from the wake word model. The further this is after '
  + "the end of the model's part, the further behind the microphone the model was running.");

function swatchFor(kind) {
  const swatch = document.createElement('span');
  swatch.style.cssText = 'display:inline-flex;width:12px;height:12px;margin-right:6px;'
    + 'vertical-align:middle;opacity:0.6';
  if (kind === 'dropped') {
    swatch.style.background = `repeating-linear-gradient(45deg, ${DROPPED_GREY} 0 2px, transparent 2px 5px)`;
    return swatch;
  }
  for (const name of REGION_COLORS[kind]) {
    const half = document.createElement('span');
    half.style.cssText = `flex:1;background:${name}`;
    swatch.appendChild(half);
  }
  return swatch;
}

function drawWaveform(canvas, samples, a, regions) {
  const marks = a.marks;
  const ratio = window.devicePixelRatio || 1;
  const width = canvas.clientWidth;
  const height = canvas.clientHeight;
  if (!width || !height) return;
  canvas.width = Math.round(width * ratio);
  canvas.height = Math.round(height * ratio);
  const g = canvas.getContext('2d');
  g.scale(ratio, ratio);
  const css = getComputedStyle(canvas);
  const color = (name) => css.getPropertyValue(name).trim() || '#888';
  const mid = height / 2;
  const total = samples.length / 16 || a.durationMs || 1;
  const x = (ms) => Math.min(1, Math.max(0, ms / total)) * width;

  // The tint under the waveform: a stretch both got is both colours.
  for (const r of regions) {
    if (r.kind === 'dropped') {
      g.globalAlpha = 0.12;
      g.fillStyle = DROPPED_GREY;
      g.fillRect(x(r.from), 0, x(r.to) - x(r.from), height);
      hatch(g, x(r.from), 0, x(r.to) - x(r.from), height, 0.4);
      continue;
    }
    g.globalAlpha = 0.3;
    for (const name of REGION_COLORS[r.kind]) {
      g.fillStyle = name;
      g.fillRect(x(r.from), 0, x(r.to) - x(r.from), height);
    }
  }
  g.globalAlpha = 1;

  g.strokeStyle = color('--border');
  g.beginPath();
  g.moveTo(0, mid);
  g.lineTo(width, mid);
  g.stroke();

  g.strokeStyle = color('--text');
  for (let px = 0; px < width; px++) {
    const from = Math.floor((samples.length * px) / width);
    const to = Math.max(from + 1, Math.floor((samples.length * (px + 1)) / width));
    let peak = 0;
    for (let i = from; i < to && i < samples.length; i++) {
      const s = Math.abs(samples[i]);
      if (s > peak) peak = s;
    }
    // Square root: speech sits low on a linear scale and would vanish.
    const h = Math.sqrt(Math.min(1, peak / 32768)) * (mid - 2);
    g.beginPath();
    g.moveTo(px + 0.5, mid - h);
    g.lineTo(px + 0.5, mid + h + 1);
    g.stroke();
  }

  // When the app processed the model's detection.
  if (marks) {
    g.strokeStyle = color(DETECTION_COLOR);
    g.lineWidth = 2;
    g.setLineDash([4, 4]);
    g.beginPath();
    g.moveTo(x(marks.detectedMs), 0);
    g.lineTo(x(marks.detectedMs), height);
    g.stroke();
    g.setLineDash([]);
  }
}

// The waveform panel under a row: the canvas tinted by who got each stretch,
// its time axis, and a key. Pointing at a stretch says what it is, clicking
// it plays the clip from where it starts, and while the clip plays a
// playhead runs along the waveform with the time.
function waveformPanel(a, repaint) {
  const panel = document.createElement('div');
  panel.className = 'wake-waveform';
  panel.style.padding = '4px 16px 12px';
  const regions = a.marks ? regionsOf(a.marks, a.durationMs) : [];

  const stage = document.createElement('div');
  stage.style.cssText = 'position:relative;height:96px';
  const canvas = document.createElement('canvas');
  canvas.style.cssText = 'width:100%;height:100%;display:block';
  // Over the waveform: the stretch under the pointer, the pointer's own line
  // and the playhead. Redrawn on every pointer move and frame of playback,
  // so it is kept apart from the waveform, which is drawn once per size.
  const overlay = document.createElement('canvas');
  overlay.style.cssText = 'position:absolute;inset:0;width:100%;height:100%;pointer-events:none';
  const tip = document.createElement('div');
  tip.style.cssText = 'position:absolute;top:4px;display:none;z-index:2;pointer-events:none;'
    + 'max-width:300px;padding:8px 10px;border:1px solid var(--border);border-radius:8px;'
    + 'background:var(--surface-high);box-shadow:var(--shadow);font-size:12px;line-height:1.4';
  stage.append(canvas, overlay, tip);

  const axis = document.createElement('div');
  axis.style.cssText = 'display:flex;justify-content:space-between;'
    + 'font-size:12px;color:var(--muted);margin-top:4px';
  const readout = document.createElement('span');
  readout.style.color = 'var(--text)';
  axis.append(Object.assign(document.createElement('span'), { textContent: '0 s' }),
    readout,
    Object.assign(document.createElement('span'), { textContent: seconds(a.durationMs) }));
  panel.append(stage, axis);

  let total = a.durationMs || 1; // ms; the samples' own length once decoded
  let hover = null; // the part under the pointer or key entry
  let onLine = false; // ... when that is the detection line, not a stretch
  let pointerMs = null; // where the pointer is, in ms
  let playMs = null; // where playback is, in ms

  const x = (ms, width) => Math.min(1, Math.max(0, ms / total)) * width;

  const showReadout = () => {
    readout.textContent = playMs !== null ? `${seconds(playMs)} / ${seconds(total)}`
      : pointerMs !== null ? seconds(pointerMs) : '';
  };

  const paintOverlay = () => {
    const width = overlay.clientWidth;
    const height = overlay.clientHeight;
    if (!width || !height) return;
    const ratio = window.devicePixelRatio || 1;
    if (overlay.width !== Math.round(width * ratio)) {
      overlay.width = Math.round(width * ratio);
      overlay.height = Math.round(height * ratio);
    }
    const g = overlay.getContext('2d');
    g.setTransform(ratio, 0, 0, ratio, 0, 0);
    g.clearRect(0, 0, width, height);
    const css = getComputedStyle(overlay);
    const color = (name) => css.getPropertyValue(name).trim() || '#888';
    const line = (ms, style, lineWidth, alpha = 1) => {
      g.globalAlpha = alpha;
      g.strokeStyle = style;
      g.lineWidth = lineWidth;
      g.beginPath();
      g.moveTo(x(ms, width), 0);
      g.lineTo(x(ms, width), height);
      g.stroke();
    };
    if (hover && !onLine) {
      g.globalAlpha = 0.18;
      for (const name of REGION_COLORS[hover.kind]) {
        g.fillStyle = name;
        g.fillRect(x(hover.from, width), 0, x(hover.to, width) - x(hover.from, width), height);
      }
    }
    if (pointerMs !== null) line(pointerMs, color('--muted'), 1, 0.6);
    if (playMs !== null) line(playMs, color('--text'), 2);
    g.globalAlpha = 1;
  };

  const showTip = (px, width) => {
    tip.replaceChildren();
    const head = document.createElement('div');
    head.style.cssText = 'display:flex;align-items:center;font-weight:600';
    if (onLine) {
      const swatch = document.createElement('span');
      swatch.style.cssText = `display:inline-block;width:12px;height:3px;margin-right:6px;background:var(${DETECTION_COLOR})`;
      head.append(swatch, detectionTitle(a.marks));
    } else {
      head.append(swatchFor(hover.kind), regionTitle(hover));
    }
    const body = document.createElement('div');
    body.style.cssText = 'color:var(--muted);margin:2px 0 6px';
    body.textContent = onLine ? detectionDescription() : describeRegion(hover, a.marks);
    const hint = document.createElement('div');
    hint.textContent = voiceText(onLine ? 'Click to play from here.' : 'Click to play this part.');
    hint.style.fontStyle = 'italic';
    tip.append(head, body, hint);
    tip.style.display = 'block';
    const left = px + 14 + tip.offsetWidth > width ? px - 14 - tip.offsetWidth : px + 14;
    tip.style.left = `${Math.max(0, left)}px`;
  };

  const point = (event) => {
    const box = stage.getBoundingClientRect();
    const px = event.clientX - box.left;
    pointerMs = Math.min(1, Math.max(0, px / box.width)) * total;
    // The line wins where it crosses a stretch.
    onLine = !!a.marks && Math.abs(x(a.marks.detectedMs, box.width) - px) <= MARK_REACH;
    hover = onLine ? { from: a.marks.detectedMs, to: null }
      : regions.find((r) => pointerMs >= r.from && pointerMs < r.to) || null;
    stage.style.cursor = hover ? 'pointer' : 'default';
    if (hover) showTip(px, box.width);
    else tip.style.display = 'none';
    showReadout();
    paintOverlay();
  };
  const leave = () => {
    hover = null;
    onLine = false;
    pointerMs = null;
    tip.style.display = 'none';
    showReadout();
    paintOverlay();
  };
  stage.addEventListener('pointermove', point);
  stage.addEventListener('pointerleave', leave);
  stage.addEventListener('click', (event) => {
    point(event);
    if (hover) play(a, repaint, hover.from, hover.to);
  });

  panels.set(a.id, {
    playhead(ms) {
      playMs = ms;
      showReadout();
      paintOverlay();
    },
  });

  if (a.marks) {
    const legend = document.createElement('div');
    legend.style.cssText = 'display:flex;flex-wrap:wrap;gap:4px 16px;margin-top:8px;font-size:13px';
    for (const r of regions) {
      const item = document.createElement('span');
      item.title = describeRegion(r, a.marks);
      item.style.cursor = 'pointer';
      item.append(swatchFor(r.kind), regionTitle(r));
      item.addEventListener('pointerenter', () => { hover = r; onLine = false; paintOverlay(); });
      item.addEventListener('pointerleave', () => { hover = null; paintOverlay(); });
      item.addEventListener('click', () => play(a, repaint, r.from, r.to));
      legend.appendChild(item);
    }
    const detection = document.createElement('span');
    detection.title = detectionDescription();
    detection.style.cursor = 'pointer';
    const line = document.createElement('span');
    line.style.cssText = `display:inline-block;width:12px;height:3px;margin-right:6px;vertical-align:middle;background:var(${DETECTION_COLOR})`;
    detection.append(line, detectionTitle(a.marks));
    detection.addEventListener('click', () => play(a, repaint, a.marks.detectedMs, null));
    legend.appendChild(detection);
    panel.appendChild(legend);
    if (typeof a.marks.sentFromMs !== 'number') {
      const note = document.createElement('div');
      note.style.cssText = 'margin-top:4px;font-size:12px;color:var(--muted)';
      note.textContent = voiceText('The voice request never started, so nothing was sent to Home Assistant.');
      panel.appendChild(note);
    }
  }
  clipSamples(a).then((samples) => {
    total = samples.length / 16 || total;
    const paint = () => { drawWaveform(canvas, samples, a, regions); paintOverlay(); };
    paint();
    new ResizeObserver(paint).observe(canvas);
  }, () => {
    panel.replaceChildren(Object.assign(document.createElement('div'), {
      textContent: voiceText('The clip is gone.'),
    }));
  });
  return panel;
}

// "office-tablet-hey-luna-20260926-124512.wav", "...-near-miss.wav" for a
// near miss: sorts by device, then word, then time in a downloads folder.
// The stop word's phrase ("ok-stop") already sets its clips apart.
function clipName(a) {
  const slug = (s) => String(s || '').toLowerCase()
    .replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
  const at = new Date(a.at);
  const pad = (n) => String(n).padStart(2, '0');
  const stamp = `${at.getFullYear()}${pad(at.getMonth() + 1)}${pad(at.getDate())}-`
    + `${pad(at.getHours())}${pad(at.getMinutes())}${pad(at.getSeconds())}`;
  return [slug(state.device?.name) || 'kiosk', slug(a.wakeWord || a.engine), stamp,
    a.nearMiss ? 'near-miss' : ''].filter(Boolean).join('-') + '.wav';
}

async function download(a) {
  try {
    const url = await clipUrl(a);
    const link = document.createElement('a');
    link.href = url;
    link.download = clipName(a);
    document.body.appendChild(link);
    link.click();
    link.remove();
    setTimeout(() => URL.revokeObjectURL(url), 10000);
  } catch (_) {
    alert(voiceText('Download failed'));
  }
}

// Play [a] from the start, or from [fromMs] when given, up to [toMs] or to
// the end. Without [fromMs], playing the clip that is already playing stops
// it; with it, the clip carries on from there.
async function play(a, repaint, fromMs = null, toMs = null) {
  const same = player && player.id === a.id;
  if (same && fromMs !== null) {
    player.audio.currentTime = fromMs / 1000;
    player.stopAt = toMs;
    if (player.audio.paused) await player.audio.play();
    return;
  }
  stopPlayback();
  repaint();
  if (same) return;
  try {
    const url = await clipUrl(a);
    const audio = new Audio(url);
    // Before the metadata is in, this sets where playback starts.
    if (fromMs) audio.currentTime = fromMs / 1000;
    player = { id: a.id, audio, url, stopAt: toMs, repaint };
    audio.addEventListener('ended', () => {
      if (player && player.audio === audio) { stopPlayback(); repaint(); }
    });
    repaint();
    trackPlayhead();
    await audio.play();
  } catch (_) {
    stopPlayback();
    repaint();
    alert(voiceText('Could not play the sound.'));
  }
}

function row(a, repaint) {
  const playing = player && player.id === a.id;
  const shown = waveforms.has(a.id);
  const action = cameraAction(voiceText(playing ? 'Stop' : 'Play'),
    () => play(a, repaint), false, playing ? 'stop' : 'play');
  const wave = cameraAction(voiceText(shown ? 'Hide waveform' : 'Waveform'), () => {
    if (waveforms.delete(a.id)) panels.delete(a.id);
    else waveforms.add(a.id);
    repaint();
  }, false, 'waveform');
  const save = cameraAction(voiceText('Download'), () => download(a), false, 'download');
  const r = cameraListRow(a.wakeWord || a.engine, '', [action, wave, save],
    { onClick: () => play(a, repaint) });
  // Date, then the numbers, then what vsWakeWord heard: one fact a line,
  // the same three lines the device shows.
  const desc = r.querySelector('.desc');
  desc.append(a.stop ? `${voiceText('Stop word')} · ${when(a)}` : when(a),
    document.createElement('br'), stats(a));
  if (a.clipped > 0) {
    const clipped = document.createElement('strong');
    clipped.style.color = 'var(--error)';
    clipped.textContent = '  ' + voiceText('Clipped');
    desc.append(clipped);
  }
  if (a.decoded) {
    const heard = document.createElement('span');
    heard.style.fontFamily = 'monospace';
    heard.textContent = `${voiceText('Heard')} [${a.decoded}]`;
    desc.append(document.createElement('br'), heard);
  }
  const out = document.createDocumentFragment();
  out.appendChild(r);
  if (shown) out.appendChild(waveformPanel(a, repaint));
  return out;
}

// Hung under the switch after every settings render. Follows the device: a
// new activation or near miss, the switch flipping, a clear.
export function mountWakeActivations(root) {
  const toggle = root.querySelector('[data-key="wake_word.diagnostics"]');
  const card = toggle?.closest('.card');
  if (!card) return;
  card.parentNode.querySelector(':scope > #wakeActivations')?.remove();
  const list = document.createElement('div');
  list.id = 'wakeActivations';
  card.after(list);

  let last = null;
  const group = (title, entries, empty, repaint) => {
    const h = document.createElement('h2');
    h.className = 'card-title';
    h.textContent = voiceText(title);
    const c = document.createElement('div');
    c.className = 'card';
    if (!entries.length) c.appendChild(hintRow(voiceText(empty)));
    for (const a of entries) c.appendChild(row(a, repaint));
    list.append(h, c);
  };
  const render = () => {
    list.innerHTML = '';
    if (!last || !last.enabled) return;
    group('Activations', last.activations || [],
      'No wake word activations recorded yet.', render);
    group('Near misses', last.nearMisses || [],
      'No near misses recorded yet.', render);
  };
  const refresh = async () => {
    const r = await cmd('getWakeWordActivations');
    if (!r.ok) return;
    last = r.data;
    // The clip playing may have been pushed out of the ten.
    const kept = [...(last.activations || []), ...(last.nearMisses || [])];
    if (player && !kept.some((a) => a.id === player.id)) stopPlayback();
    render();
  };
  watchUpdates(['wakeword-activations'], refresh, { owner: list });
}
