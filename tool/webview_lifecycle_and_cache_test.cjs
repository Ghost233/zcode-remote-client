// Run locally without a phone: node --test tool/webview_lifecycle_and_cache_test.cjs
const {test} = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const read = name => fs.readFileSync(path.join(__dirname, '..', name), 'utf8');

test('Android uses native lifecycle at document start and after load; iOS keeps its guard', () => {
  const host = read('lib/widgets/browser_view.dart');
  assert.match(host, /if \(Platform\.isIOS\)\s+UserScript\(\s+source: kVisibilityGuardScript/);
  assert.match(host, /if \(Platform\.isIOS\) \{\s+await controller\.evaluateJavascript\(\s+source: kVisibilityGuardScript/);
  const lifecycle = read('lib/pages/home_page.dart').split('case AppLifecycleState.resumed:')[1].split('case AppLifecycleState.detached:')[0];
  assert.doesNotMatch(lifecycle, /\.reload\(|\.loadUrl\(/);
  assert.match(lifecycle, /_suspended\.contains\(id\)\) _wake\(id\)/);
});

test('resource probe reports same-origin JavaScript without recording resource URLs', () => {
  const probe = read('lib/widgets/load_diagnostics.dart').split("r'''")[1].split("'''")[0];
  const window = {};
  window.top = window;
  let emit, observeOptions;
  vm.runInNewContext(probe, {
    window, URL,
    location: new URL('https://site.test/'),
    document: {baseURI: 'https://site.test/'},
    performance: {now: () => 100, timeOrigin: 1},
    PerformanceObserver: class {
      constructor(fn) { emit = rows => fn({getEntries: () => rows}); }
      observe(opts) { observeOptions = opts; }
    },
  });
  assert.equal(observeOptions.buffered, true);
  const entry = (name, extra) => ({name, startTime: 9, duration: 47,
    transferSize: 0, decodedBodySize: 100, ...extra});
  emit([
    entry('https://site.test/assets/secret-name.js?token=private'),
    entry('https://site.test/plugin.mjs', {responseStatus: 304, transferSize: 300}),
    entry('https://site.test/api/app.js', {transferSize: 1500}),
    entry('https://site.test/ambiguous.js', {decodedBodySize: 0}),
    entry('https://site.test/not-js.css'),
    entry('https://site.test/api/session/modelCatalog?secret=private',
      {initiatorType:'fetch', transferSize:150, decodedBodySize:450}),
    entry('http://site.test/wrong-origin.js'),
    entry('https://else.test/cross-origin.js'),
  ]);
  const observed = JSON.parse(JSON.stringify(window.__zcodeLoadDiagnostics()));
  assert.deepEqual(observed.recent.map(r => [r.name, r.status, r.duration]), [
    ['JS 资源', 'jsLocal', 47],
    ['JS 资源', 'jsValidated', 47],
    ['JS 资源', 'jsTransferred', 47],
    ['session/modelCatalog','httpBody',47],
  ]);
  assert.deepEqual(observed.recent.map(r => [r.transferBytes, r.bodyBytes]),
    [[0, 100], [300, 100], [1500, 100], [150, 450]]);
  assert.doesNotMatch(JSON.stringify(observed), /secret|token|plugin|cross-origin/);
  emit(Array.from({length: 50}, (_, i) => entry('https://site.test/a.js?v=' + i)));
  assert.equal(window.__zcodeLoadDiagnostics().recent.length, 40);
});

test('diagnostics can attach to the current WebView and reserves its own layout row', () => {
  const host = read('lib/widgets/browser_view.dart');
  assert.match(host, /_store\.addListener\(_onDiagnosticSettingsChanged\)/);
  assert.match(host, /addUserScript\(userScript: _diagnosticScript\)/);
  assert.match(host, /evaluateJavascript\(\s*source: enabled\s*\? loadDiagnosticsScript/);
  const section = host.slice(host.indexOf('// 主框架加载失败'));
  assert.match(section, /return DiagnosticViewport\(\s*toolbar: store\.loadDiagnosticsEnabled[\s\S]+?DiagnosticToolbar/);
  assert.doesNotMatch(section, /Positioned\(\s*left: 0,\s*right: 0,\s*top: 0,\s*child: DiagnosticToolbar/);
});

test('connection timeline survives request noise and records only approved events', () => {
  const probe = read('lib/widgets/load_diagnostics.dart').split("r'''")[1].split("'''")[0];
  const window = new EventTarget(), document = new EventTarget();
  window.top = window;
  window.WebSocket = class extends EventTarget { send() {} };
  window.__zcodeIsNativeMux = () => true;
  document.baseURI = 'https://site.test/';
  let now = 0, emit;
  vm.runInNewContext(probe, {window, document, URL,
    location: new URL(document.baseURI), performance: {now: () => now, timeOrigin: 8},
    PerformanceObserver: class { constructor(fn) { emit = fn; } observe() {} }});
  const s = new window.WebSocket('wss://site.test/api/remote.mux?token=hidden');
  s.dispatchEvent(new Event('open'));
  now = 10000; document.hidden = true; document.dispatchEvent(new Event('visibilitychange'));
  now = 10100; window.dispatchEvent(new Event('offline'));
  const e = new Event('close'); e.reason = 'private url or text'; s.dispatchEvent(e);
  emit({getEntries: () => Array.from({length: 55}, () => ({
    name: 'https://site.test/app.js', duration: 12, transferSize: 2, decodedBodySize: 5,
  }))});
  const x = JSON.parse(JSON.stringify(window.__zcodeLoadDiagnostics()));
  assert.deepEqual(x.connection.map(y => y.status),
    ['nativeOpening', 'connected', 'pageHidden', 'browserOffline', 'muxClosed']);
  assert.equal(x.connection[3].duration, 10100);
  assert.equal(x.recent.length, 40);
  assert.doesNotMatch(JSON.stringify(x), /token|private url/);
  window.__zcodeLoadDiagnosticsSetEnabled(false);
  assert.equal(window.__zcodeLoadDiagnostics().connection.length, 0);
});

test('session follow reports UTF-8 bytes without storing history and stops when disabled', () => {
  const probe = read('lib/widgets/load_diagnostics.dart').split("r'''")[1].split("'''")[0];
  const window = {WebSocket: class extends EventTarget { send() {} }};
  window.top = window;
  let now = 0;
  const queued = [];
  const context = vm.createContext({window, URL, location: new URL('https://site.test/'),
    document: {baseURI: 'https://site.test/'}, performance: {now: () => now, timeOrigin: 1},
    setTimeout: step => queued.push(step)});
  vm.runInContext(probe, context);
  const socket = new window.WebSocket('wss://site.test/api/remote.mux');
  socket.dispatchEvent(new Event('open'));
  socket.send(JSON.stringify({type: 'open', streamId: 'test', endpoint: 'session/follow'}));
  now = 11900;
  const frame = JSON.stringify({type:'item',streamId:'test',value:{type:'snapshot',body:'private history 中文 🐳'}});
  const emit = data => {const e = new Event('message'); e.data = data; socket.dispatchEvent(e);};
  emit(frame);
  const last = window.__zcodeLoadDiagnostics().recent.at(-1);
  assert.equal(last.frameBytes, Buffer.byteLength(frame));
  assert.equal(last.duration, 11900);
  assert.doesNotMatch(JSON.stringify(last), /private history/);
  window.__zcodeLoadDiagnosticsSetEnabled(false);
  socket.send(JSON.stringify({type: 'open', streamId: 'test', endpoint: 'session/follow'}));
  emit(frame);
  assert.equal(window.__zcodeLoadDiagnostics().recent.length, 0);
  assert.equal(window.__zcodeLoadDiagnostics().pending.length, 0);
  vm.runInContext(probe, context);
  socket.send(JSON.stringify({type: 'open', streamId: 'test', endpoint: 'session/follow'}));
  assert.equal(window.__zcodeLoadDiagnostics().pending.length, 1);
  const large = JSON.stringify({type:'item',streamId:'test',
    value:{type:'snapshot',body:'中文🐳'.repeat(50000)}});
  emit(large);
  const largeResult = window.__zcodeLoadDiagnostics().recent.at(-1);
  assert.equal(largeResult.frameBytes, undefined);
  while (queued.length) queued.shift()();
  assert.equal(largeResult.frameBytes, Buffer.byteLength(large));
  socket.send(JSON.stringify({type: 'open', streamId: 'test', endpoint: 'session/follow'}));
  emit(large);
  assert.equal(queued.length, 1);
  window.__zcodeLoadDiagnosticsSetEnabled(false);
  while (queued.length) queued.shift()();
  assert.equal(window.__zcodeLoadDiagnostics().recent.length, 0);
});
