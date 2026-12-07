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
    entry('http://site.test/wrong-origin.js'),
    entry('https://else.test/cross-origin.js'),
  ]);
  const observed = JSON.parse(JSON.stringify(window.__zcodeLoadDiagnostics()));
  assert.deepEqual(observed.recent.map(r => [r.name, r.status, r.duration]), [
    ['JS 资源', 'jsLocal', 47],
    ['JS 资源', 'jsValidated', 47],
    ['JS 资源', 'jsTransferred', 47],
  ]);
  assert.doesNotMatch(JSON.stringify(observed), /secret|token|plugin|cross-origin/);
  emit(Array.from({length: 50}, (_, i) => entry('https://site.test/a.js?v=' + i)));
  assert.equal(window.__zcodeLoadDiagnostics().recent.length, 40);
});

test('diagnostics can attach to the current WebView and stays above the error overlay', () => {
  const host = read('lib/widgets/browser_view.dart');
  assert.match(host, /_store\.addListener\(_onDiagnosticSettingsChanged\)/);
  assert.match(host, /addUserScript\(userScript: _diagnosticScript\)/);
  assert.match(host, /evaluateJavascript\(\s*source: enabled\s*\? loadDiagnosticsScript/);
  const section = host.slice(host.indexOf('// 主框架加载失败'));
  assert.match(section, /if \(store\.loadDiagnosticsEnabled\)[\s\S]+?DiagnosticToolbar/);
});
