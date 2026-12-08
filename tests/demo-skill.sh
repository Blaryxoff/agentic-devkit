#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RENDER="$ROOT/plugins/core/skills/demo/scripts/render.py"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/devkit-demo-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

python3 - "$TMP" <<'PY'
import json, struct, sys, zlib
from pathlib import Path

tmp = Path(sys.argv[1])

def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

def write_png(path, width, height):
    raw = b"".join(b"\x00" + b"\x30\x60\x90\xff" * width for _ in range(height))
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    data = b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", ihdr) + png_chunk(b"IDAT", zlib.compress(raw)) + png_chunk(b"IEND", b"")
    path.write_bytes(data)

write_png(tmp / "shot.png", 2000, 1200)
manifest = {
    "title": "Demo Zoom Test",
    "intro": "Behavioral check for lightbox pinch zoom.",
    "environment": "Local · 1440 × 900",
    "date": "2026-12-08",
    "items": [
        {
            "id": "1",
            "title": "Dashboard",
            "summary": "High-res screenshot.",
            "images": [{"path": "shot.png", "caption": "Main view"}],
        }
    ],
}
(tmp / "manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
PY

python3 "$RENDER" "$TMP/manifest.json" --output "$TMP/report.html" >/dev/null

if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: node not installed"
  exit 0
fi

node - "$TMP/report.html" <<'NODE'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const html = fs.readFileSync(process.argv[2], 'utf8');
assert.ok(!/@@[A-Z_]+@@/.test(html), 'unreplaced template placeholder found');

const scriptMatch = html.match(/<script>([\s\S]*?)<\/script>/);
assert.ok(scriptMatch, 'inline script block missing');
const scriptCode = scriptMatch[1];

class EventTargetStub {
  constructor() {
    this._listeners = new Map();
  }
  addEventListener(type, fn) {
    if (!this._listeners.has(type)) this._listeners.set(type, []);
    this._listeners.get(type).push(fn);
  }
  dispatch(type, props = {}) {
    let prevented = false;
    const event = {
      type,
      target: this,
      clientX: 400,
      clientY: 300,
      ctrlKey: false,
      metaKey: false,
      deltaY: 0,
      deltaMode: 0,
      scale: 1,
      button: 0,
      pointerId: 1,
      preventDefault() { prevented = true; },
      ...props,
    };
    const list = this._listeners.get(type) || [];
    for (const fn of list) fn(event);
    return { event, prevented };
  }
}

class ElementStub extends EventTargetStub {
  constructor(tag, { id = '', className = '', parent = null } = {}) {
    super();
    this.tagName = tag.toUpperCase();
    this.id = id;
    this.className = className;
    this.parentElement = parent;
    this.children = [];
    this.style = {};
    this.dataset = {};
    this.textContent = '';
    this.src = '';
    this.alt = '';
    this.naturalWidth = 0;
    this.naturalHeight = 0;
    this.clientWidth = 1000;
    this.clientHeight = 700;
    this.scrollLeft = 0;
    this.scrollTop = 0;
    this.focused = false;
    this._rect = { left: 0, top: 0, width: 1000, height: 700, right: 1000, bottom: 700 };
    if (parent) parent.children.push(this);
  }
  focus() { this.focused = true; }
  setPointerCapture() {}
  releasePointerCapture() {}
  getBoundingClientRect() {
    if (this.tagName === 'IMG') {
      const parsed = parseFloat(this.style.width);
      const width = Number.isFinite(parsed) ? parsed : Math.min(this.naturalWidth || 1000, 1000);
      const height = width * 0.6;
      const baseLeft = width < 1000 ? (1000 - width) / 2 : 0;
      const left = baseLeft - (this.parentElement?.scrollLeft || 0);
      const top = -(this.parentElement?.scrollTop || 0);
      return { left, top, width, height, right: left + width, bottom: top + height };
    }
    return { ...this._rect };
  }
  closest(selector) {
    let cur = this;
    while (cur) {
      if (selector === '.shot' && cur.className.split(' ').includes('shot')) return cur;
      if (selector === 'figure' && cur.tagName === 'FIGURE') return cur;
      cur = cur.parentElement;
    }
    return null;
  }
  querySelector(selector) {
    const stack = [...this.children];
    while (stack.length) {
      const node = stack.shift();
      if (selector === 'img' && node.tagName === 'IMG') return node;
      if (selector === '.image' && node.className.split(' ').includes('image')) return node;
      if (selector === '.shot' && node.className.split(' ').includes('shot')) return node;
      stack.push(...node.children);
    }
    return null;
  }
}

const figure = new ElementStub('figure');
const shotButton = new ElementStub('button', { className: 'shot', parent: figure });
const thumbImg = new ElementStub('img', { parent: shotButton });
thumbImg.src = 'data:image/png;base64,abc';
thumbImg.alt = 'Main view';
thumbImg.naturalWidth = 2000;
thumbImg.naturalHeight = 1200;

const dialog = new ElementStub('dialog', { id: 'zoom' });
dialog.open = false;
dialog.showModal = () => { dialog.open = true; };
dialog.close = () => {
  if (!dialog.open) return;
  dialog.open = false;
  dialog.dispatch('close');
};

const bar = new ElementStub('div', { className: 'bar', parent: dialog });
const caption = new ElementStub('strong', { id: 'caption', parent: bar });
const zoomOutBtn = new ElementStub('button', { id: 'zoom-out', parent: bar });
const zoomResetBtn = new ElementStub('button', { id: 'zoom-reset', parent: bar });
zoomResetBtn.textContent = '100%';
const zoomInBtn = new ElementStub('button', { id: 'zoom-in', parent: bar });
const closeBtn = new ElementStub('button', { id: 'close', parent: bar });
const stage = new ElementStub('div', { className: 'image', parent: dialog });
const full = new ElementStub('img', { id: 'full', parent: stage });
full.naturalWidth = 2000;
full.naturalHeight = 1200;

const byId = new Map([
  ['zoom', dialog],
  ['caption', caption],
  ['zoom-out', zoomOutBtn],
  ['zoom-reset', zoomResetBtn],
  ['zoom-in', zoomInBtn],
  ['close', closeBtn],
  ['full', full],
]);

assert.ok(html.includes('id="zoom-in"'), 'expected #zoom-in button in gallery.html');
assert.ok(html.includes('id="zoom-out"'), 'expected #zoom-out button in gallery.html');
assert.ok(html.includes('id="zoom-reset"'), 'expected #zoom-reset button in gallery.html');

const win = new EventTargetStub();
const doc = new EventTargetStub();
doc.getElementById = id => byId.get(id) || null;
doc.querySelectorAll = sel => (sel === '.shot' ? [shotButton] : []);

const sandbox = {
  window: win,
  document: doc,
  getComputedStyle: () => ({ paddingLeft: '0px', paddingRight: '0px' }),
  Math,
  Date,
  Number,
  parseFloat,
};
vm.runInNewContext(scriptCode, sandbox);

// 1. Open dialog via click -> 100%, close focuses opener
shotButton.dispatch('click');
assert.equal(dialog.open, true, 'dialog should open on shot click');
assert.equal(closeBtn.focused, true, 'close button should receive focus');
assert.equal(zoomResetBtn.textContent, '100%', 'initial zoom readout should be 100%');

// 2. Plain wheel does not hijack native scroll
const plainWheel = win.dispatch('wheel', { target: full, ctrlKey: false, deltaY: -40 });
assert.equal(plainWheel.prevented, false, 'plain wheel must not call preventDefault');
assert.equal(zoomResetBtn.textContent, '100%', 'plain wheel must not change zoom');

// 3. Trackpad pinch via ctrl+wheel zooms in and enlarges image width
const ctrlWheelIn = win.dispatch('wheel', { target: full, ctrlKey: true, deltaY: -50, clientX: 500, clientY: 300 });
assert.equal(ctrlWheelIn.prevented, true, 'ctrl+wheel inside open dialog must preventDefault');
const zoomedWidth = parseFloat(full.style.width);
assert.ok(zoomedWidth > 1000, `expected zoomed width > 1000, got ${full.style.width}`);
assert.equal(full.style.maxWidth, 'none', 'zoomed image must allow width > 100%');
assert.notEqual(zoomResetBtn.textContent, '100%', 'zoom readout should reflect zoomed scale');

// 4. Reset button returns to 100%
zoomResetBtn.dispatch('click');
assert.equal(zoomResetBtn.textContent, '100%', 'reset button should restore 100%');
assert.equal(full.style.width, '', 'reset should clear inline width');

// 5. WebKit gesturestart/gesturechange scales and suppresses concurrent ctrl+wheel double zoom
win.dispatch('gesturestart', { target: full, scale: 1, clientX: 500, clientY: 300 });
const gChange = win.dispatch('gesturechange', { target: full, scale: 2, clientX: 500, clientY: 300 });
assert.equal(gChange.prevented, true, 'gesturechange should preventDefault');
assert.equal(zoomResetBtn.textContent, '200%', 'gesturechange scale=2 should set 200%');
const concurrentWheel = win.dispatch('wheel', { target: full, ctrlKey: true, deltaY: -50, clientX: 500, clientY: 300 });
assert.equal(concurrentWheel.prevented, true, 'concurrent ctrl+wheel should still preventDefault');
assert.equal(zoomResetBtn.textContent, '200%', 'concurrent ctrl+wheel must not double-zoom during active gesture');
win.dispatch('gestureend', { target: full, scale: 2 });

// 6. Keyboard + / - / 0 work; metaKey is ignored
win.dispatch('keydown', { key: '0' });
assert.equal(zoomResetBtn.textContent, '100%', '0 key should reset zoom');
win.dispatch('keydown', { key: '+' });
assert.equal(zoomResetBtn.textContent, '125%', '+ key should step zoom in');
win.dispatch('keydown', { key: '+', metaKey: true });
assert.equal(zoomResetBtn.textContent, '125%', 'Cmd++ must be left to browser/agterm');
win.dispatch('keydown', { key: '-' });
assert.equal(zoomResetBtn.textContent, '100%', '- key should step zoom out');

// 7. Double-click toggles 100% <-> 200%
full.dispatch('dblclick', { clientX: 500, clientY: 300 });
assert.equal(zoomResetBtn.textContent, '200%', 'dblclick at 100% should zoom to 200%');
full.dispatch('dblclick', { clientX: 500, clientY: 300 });
assert.equal(zoomResetBtn.textContent, '100%', 'dblclick while zoomed should reset to 100%');

// 8. Close restores focus and resets zoom
zoomInBtn.dispatch('click');
assert.notEqual(zoomResetBtn.textContent, '100%');
closeBtn.dispatch('click');
assert.equal(dialog.open, false);
assert.equal(shotButton.focused, true);

// 9. Pinch-in over closed thumbnail does NOT open dialog; pinch-out DOES open and zoom
const pinchInClosed = win.dispatch('wheel', { target: thumbImg, ctrlKey: true, deltaY: 20 });
assert.equal(dialog.open, false, 'pinch-in on closed thumbnail must not open dialog');
assert.equal(pinchInClosed.prevented, false);

const pinchOutClosed = win.dispatch('wheel', { target: thumbImg, ctrlKey: true, deltaY: -30, clientX: 400, clientY: 300 });
assert.equal(pinchOutClosed.prevented, true, 'pinch-out on thumbnail should be handled');
assert.equal(dialog.open, true, 'pinch-out on thumbnail should open dialog');
assert.ok(parseFloat(full.style.width) > 1000, 'pinch-out on thumbnail should immediately zoom in');

dialog.close();

// 10. WebKit gesture pinch-out over closed thumbnail opens dialog cleanly
win.dispatch('gesturestart', { target: thumbImg, scale: 1 });
win.dispatch('gesturechange', { target: thumbImg, scale: 1.02 });
assert.equal(dialog.open, false, 'tiny gesture jitter should not open dialog');
win.dispatch('gesturechange', { target: thumbImg, scale: 1.3 });
assert.equal(dialog.open, true, 'pinch-out gesture on thumbnail should open dialog');
assert.ok(parseFloat(full.style.width) > 1000, 'pinch-out gesture should zoom opened image');
win.dispatch('gestureend', { target: thumbImg, scale: 1.3 });

console.log('demo-skill: lightbox zoom and pinch behavior passed');
NODE
