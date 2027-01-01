'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const path = require('node:path');
const root = path.resolve(__dirname, '..');
function rawSwift(file) {
  const source = fs.readFileSync(path.join(root, file), 'utf8');
  const match = source.match(/#"""\n([\s\S]*?)\n"""#/);
  assert.ok(match, 'Production Swift raw JavaScript must be present');
  return match[1];
}
const identityScript = rawSwift('NoxKit/Sources/NoxParsing/PageDocumentScript.swift');
const youtubeScript = rawSwift('NoxKit/Sources/NoxBrowser/Scripts/YouTubeMediaScript.swift');
function pageURLSwift() {
  const source = fs.readFileSync(path.join(root, 'NoxKit/Sources/NoxBrowser/Scripts/PageURLScript.swift'), 'utf8');
  const lines = source.slice(source.indexOf('let source = [') + 'let source = ['.length,
                             source.indexOf('].joined(separator:'));
  return lines.split('\n').map(line => line.trim()).filter(Boolean).map(line => {
    const value = line.replace(/,$/, '').replace(/\\\(PageURLBridge\.handlerName\)/g, 'noxPageURL')
      .replace(/\\\(PageLoadingBridge\.handlerName\)/g, 'noxPageLoading');
    return JSON.parse(value);
  }).join('\n');
}
const pageURLScript = pageURLSwift();
const snifferScript = fs.readFileSync(path.join(root, 'Nox/Resources/MediaSniffer.js'), 'utf8');
function fixture() {
  const listeners = new Map();
  let href = 'https://allowed.test/a';
  let clock = 10;
  let responseResolve;
  const posted = [];
  const timers = [];
  const resources = [];
  const location = {};
  for (const key of ['href', 'pathname', 'search', 'hostname', 'origin']) {
    Object.defineProperty(location, key, { get: () => new URL(href)[key] });
  }
  const context = {
    URL, console, Map, Set, Promise, Date, Math, JSON,
    location, performance: { now: () => ++clock, getEntriesByType: () => resources },
    Event: class { constructor(type) { this.type = type; } },
    addEventListener(name, listener) {
      const list = listeners.get(name) || []; list.push(listener); listeners.set(name, list);
    },
    dispatchEvent(event) { for (const listener of listeners.get(event.type) || []) listener(event); },
    setTimeout(fn) { timers.push(fn); return timers.length; },
    clearTimeout() {}, setInterval() { return 1; }, clearInterval() {},
    fetch() { return new Promise(resolve => { responseResolve = resolve; }); },
    XMLHttpRequest: function () {},
    MutationObserver: class { observe() {} },
    document: {
      readyState: 'loading', title: 'Synthetic fixture', body: null, documentElement: {},
      querySelectorAll() { return []; }, querySelector() { return null; },
      addEventListener() {}, createElement() { return { style: {}, setAttribute() {} }; }
    },
    webkit: { messageHandlers: { noxSniffer: { postMessage(value) { posted.push(value); } } } }
  };
  context.history = Object.fromEntries(['pushState', 'replaceState'].map(name => [name, function (_, __, target) {
    href = new URL(target, href).href;
  }]));
  context.XMLHttpRequest.prototype.open = function () {};
  context.window = context; context.top = context; context.self = context;
  vm.createContext(context);
  vm.runInContext(identityScript, context);
  return { context, posted, timers, resources, navigate(target) { context.history.pushState({}, '', target); },
    resolveResponse(url) { responseResolve({ url }); }, advance() { clock += 100; } };
}
const media = 'https://media.googlevideo.com/videoplayback?itag=18&id=synthetic&mime=video%2Fmp4';

test('actual producer identity distinguishes A → B → A and resets synchronously', () => {
  const f = fixture();
  const a = f.context.__noxPageState();
  f.navigate('/b'); const b = f.context.__noxPageState();
  f.navigate('/a'); const returned = f.context.__noxPageState();
  assert.equal(a.url, returned.url);
  assert.equal(a.document, returned.document);
  assert.notEqual(a.route, b.route);
  assert.notEqual(a.route, returned.route);
  const reset = f.context.__noxInvalidateCapture();
  assert.equal(reset.url, returned.url);
  assert.notEqual(reset.route, returned.route);
});

test('actual capture list rejects a slow response from an earlier SPA route', async () => {
  const f = fixture();
  vm.runInContext(youtubeScript, f.context);
  f.context.fetch(media);
  assert.equal(f.context.__noxYTMedia.length, 1);
  f.navigate('/b');
  assert.equal(f.context.__noxYTMedia.length, 0);
  f.resolveResponse(media);
  await Promise.resolve(); await Promise.resolve();
  assert.equal(f.context.__noxYTMedia.length, 0);
});

test('actual capture reader excludes performance entries from prior routes', () => {
  const f = fixture();
  vm.runInContext(youtubeScript, f.context);
  f.resources.push({ name: media, startTime: 0 });
  f.context.__noxYTMediaRead();
  assert.equal(f.context.__noxYTMedia.length, 1);
  f.navigate('/b');
  assert.equal(f.context.__noxYTMediaRead().length, 0);
  f.resources.push({ name: media + '&id=new', startTime: 1000 });
  assert.equal(f.context.__noxYTMediaRead().length, 1);
});

test('actual plugin-rule reset rejects late capture callbacks with unchanged URL', async () => {
  const f = fixture();
  vm.runInContext(youtubeScript, f.context);
  f.context.fetch(media);
  f.context.__noxInvalidateCapture();
  f.resolveResponse(media);
  await Promise.resolve(); await Promise.resolve();
  assert.equal(f.context.__noxYTMedia.length, 0);
});

test('actual sniffer drops pending previous-route items and labels new batches', () => {
  const f = fixture();
  vm.runInContext(snifferScript, f.context);
  new f.context.XMLHttpRequest().open('GET', 'https://allowed.test/already-posted.mp4');
  f.posted.length = 0;
  new f.context.XMLHttpRequest().open('GET', 'https://allowed.test/old-pending.mp4');
  f.navigate('/b');
  f.context.__MS_SNIFF__(false);
  assert.equal(f.posted.length, 0, 'No old queued item may be relabeled with the new route');
  new f.context.XMLHttpRequest().open('GET', 'https://allowed.test/new.mp4');
  f.context.__MS_SNIFF__(false);
  assert.equal(f.posted.length, 1);
  assert.equal(f.posted[0].items.length, 1);
  assert.equal(f.posted[0].items[0].url, 'https://allowed.test/new.mp4');
  assert.equal(f.posted[0].state.route, f.context.__noxPageState().route);
  assert.equal(f.posted[0].state.url, 'https://allowed.test/b');
});

test('production injected scripts are syntactically valid JavaScript', () => {
  for (const script of [identityScript, pageURLScript, youtubeScript, snifferScript]) assert.doesNotThrow(() => new vm.Script(script));
  const source = fs.readFileSync(path.join(root, 'NoxKit/Sources/NoxParsing/Plugins/PluginRuntime.swift'), 'utf8');
  const harness = source.match(/static let harnessHTML = #"""([\s\S]*?)"""#/)[1];
  const script = harness.match(/<script>([\s\S]*?)<\/script>/)[1];
  assert.doesNotThrow(() => new vm.Script(script));
});


test('actual SPA bridge emits the current document and route rather than an unbound URL string', () => {
  const f = fixture();
  const states = [];
  f.context.webkit.messageHandlers.noxPageURL = { postMessage(value) { states.push(value); } };
  f.context.webkit.messageHandlers.noxPageLoading = { postMessage() {} };
  vm.runInContext(pageURLScript, f.context);
  f.navigate('/b');
  f.navigate('/a');
  assert.equal(states.length, 2);
  assert.equal(states[0].url, 'https://allowed.test/b');
  assert.equal(states[1].url, 'https://allowed.test/a');
  assert.equal(states[0].document, states[1].document);
  assert.notEqual(states[0].route, states[1].route);
});
