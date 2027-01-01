// Execute the production embedded page with synthetic public media events.
// This checks its handoff/timeout protocol, not WebKit or system PiP support.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');

const swift = fs.readFileSync(path.join(__dirname,
  '../NoxKit/Sources/NoxKeepAlive/AuxiliaryPiPPage.swift'), 'utf8');
const source = swift.match(/<script>([\s\S]*?)<\/script>/)[1];

function page({ standard = false, throwsOnRequest = false } = {}) {
  let now = 0;
  let sequence = 0;
  let stoppedTracks = 0;
  const messages = [];
  const requests = [];
  const timers = new Map();
  const frames = new Map();
  const events = new Map();
  const track = { stop() { stoppedTracks++; }, getSettings() { return {}; } };
  const canvas = {
    width: 0, height: 0,
    getContext() { return {}; },
    captureStream() { return { getVideoTracks() { return [track]; }, getTracks() { return [track]; } }; }
  };
  let resolveStandardRequest;
  const video = {
    readyState: 2, networkState: 1, paused: false, error: null,
    webkitPresentationMode: 'inline',
    get videoWidth() { return canvas.width; },
    get videoHeight() { return canvas.height; },
    play() { return Promise.resolve(); },
    addEventListener(event, callback) {
      if (!events.has(event)) events.set(event, []);
      events.get(event).push(callback);
    },
    webkitSupportsPresentationMode() { return true; },
    webkitSetPresentationMode(mode) {
      requests.push(mode);
      if (throwsOnRequest) throw new Error('synthetic rejection');
    }
  };
  const document = {
    visibilityState: 'visible',
    getElementById(id) { return id === 'source' ? canvas : video; },
    addEventListener() {}
  };
  if (standard) {
    document.pictureInPictureElement = null;
    delete video.webkitSetPresentationMode;
    video.requestPictureInPicture = () => {
      requests.push('standard-request');
      return new Promise(resolve => { resolveStandardRequest = resolve; });
    };
    document.exitPictureInPicture = () => {
      requests.push('standard-exit');
      return Promise.resolve();
    };
  }
  const window = {
    webkit: { messageHandlers: { islandPiP: { postMessage(value) { messages.push(value); } } } },
    addEventListener() {}
  };
  const context = {
    window, document,
    performance: { now() { return now; } },
    setTimeout(callback, delay) {
      const id = ++sequence;
      timers.set(id, { at: now + delay, callback });
      return id;
    },
    clearTimeout(id) { timers.delete(id); },
    requestAnimationFrame(callback) { const id = ++sequence; frames.set(id, callback); return id; },
    cancelAnimationFrame(id) { frames.delete(id); }
  };
  vm.runInNewContext(source, context, { filename: 'AuxiliaryPiPPage.embedded.js' });
  function advance(milliseconds) {
    const end = now + milliseconds;
    for (let i = 0; i < 1000; i++) {
      const next = [...timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
      if (!next) { now = end; return; }
      now = next[1].at;
      timers.delete(next[0]);
      next[1].callback();
    }
    throw new Error('unbounded timer loop');
  }
  return {
    window, document, video, canvas, requests, timers, frames, messages, advance,
    emit(event) { for (const callback of events.get(event) || []) callback({}); },
    events(name) { return messages.filter(value => value && value.event === name); },
    resolveRequest() { resolveStandardRequest(); },
    get stoppedTracks() { return stoppedTracks; }
  };
}

test('WebKit request remains pending until an actual presentation event', () => {
  const p = page();
  p.window.configurePiP(320, 180, -1);
  assert.equal(p.window.isPiPVideoReady(), true);
  p.window.startPiP();
  p.window.startPiP();
  assert.equal(p.requests.length, 1);
  assert.equal(p.events('started').length, 0);
  p.video.webkitPresentationMode = 'picture-in-picture';
  p.emit('webkitpresentationmodechanged');
  p.emit('webkitpresentationmodechanged');
  assert.equal(p.events('started').length, 1);
  p.video.webkitPresentationMode = 'inline';
  p.emit('webkitpresentationmodechanged');
  assert.equal(p.events('closed').length, 1);
});

test('standard request resolution alone is not displayed evidence', async () => {
  const p = page({ standard: true });
  p.window.configurePiP(320, 180, -1);
  p.window.startPiP();
  p.resolveRequest();
  await Promise.resolve();
  assert.equal(p.events('started').length, 0);
  p.document.pictureInPictureElement = p.video;
  p.emit('enterpictureinpicture');
  assert.equal(p.events('started').length, 1);
});

test('a provider with no presentation callback has a finite failed attempt', () => {
  const p = page();
  p.window.startPiP();
  p.advance(8000);
  assert.equal(p.events('started').length, 0);
  assert.equal(p.events('closed').length, 1);
  assert.equal(p.timers.size, 0);
});

test('a rejected public request never reports started', () => {
  const p = page({ throwsOnRequest: true });
  p.window.startPiP();
  p.advance(20000);
  assert.equal(p.events('started').length, 0);
  assert.equal(p.timers.size, 0);
  assert.ok(p.messages.some(v => typeof v === 'string' && v.includes('synthetic rejection')));
});

test('close retries are bounded and do not claim an unconfirmed closure', () => {
  const p = page();
  p.window.configurePiP(320, 180, 0);
  p.window.startPiP();
  p.video.webkitPresentationMode = 'picture-in-picture';
  p.emit('webkitpresentationmodechanged');
  p.advance(20000);
  assert.equal(p.events('started').length, 1);
  assert.equal(p.events('closed').length, 0);
  assert.equal(p.requests.filter(mode => mode === 'inline').length, 100);
  assert.equal(p.timers.size, 0);
});

test('dispose cancels drawing, stops source tracks, and rejects new or late entry', () => {
  const p = page();
  p.window.startPiP();
  p.window.dispose();
  assert.equal(p.frames.size, 0);
  assert.equal(p.stoppedTracks, 1);
  assert.equal(p.window.isPiPVideoReady(), false);
  p.window.startPiP();
  assert.equal(p.requests.filter(mode => mode === 'picture-in-picture').length, 1);
  p.video.webkitPresentationMode = 'picture-in-picture';
  p.emit('webkitpresentationmodechanged');
  assert.equal(p.events('started').length, 0);
  p.advance(20000);
  assert.equal(p.timers.size, 0);
});
