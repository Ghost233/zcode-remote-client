const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const {test} = require('node:test');

const dart = fs.readFileSync('lib/widgets/android_remote_mux.dart', 'utf8');
const script = dart.match(/const kAndroidRemoteMuxScript = r'''([\s\S]*?)'''/)[1];
function fixture({isIframe = false, installed = true} = {}) {
  const commands = [];
  const timers = new Map();
  let seq = 0;
  const doc = new EventTarget();
  doc.hidden = false;
  const location = new URL('https://station.test:33080/');
  const bridge = {postMessage: raw => commands.push(JSON.parse(raw))};
  class BrowserSocket { constructor(url) { this.url = url; } }
  class CloseEvent extends Event { constructor(type, fields) { super(type); Object.assign(this, fields); } }
  const window = new EventTarget();
  window.top = isIframe ? {} : window;
  window.WebSocket = BrowserSocket;
  if (installed) window.__zcodeRemoteMux = bridge;
  vm.runInNewContext(script, {
    window, document: doc, URL, EventTarget, Event, MessageEvent, CloseEvent,
    TextEncoder, DOMException, location, performance: {now: () => 0}, crypto: require('node:crypto').webcrypto,
    setTimeout: fn => {timers.set(++seq, fn); return seq;},
    clearTimeout: id => timers.delete(id),
  });
  return {
    window, doc, BrowserSocket, commands,
    receive: (id, events) => bridge.onmessage({data: JSON.stringify({id, events})}),
    hide: value => { doc.hidden = value; doc.dispatchEvent(new Event('visibilitychange')); },
    tick: () => {const pending = [...timers]; for (const [id, run] of pending) if (timers.delete(id)) run();},
  };
}

test('hidden WebView continues delivering on the same connection when timers run', () => {
  const f = fixture();
  const s = new f.window.WebSocket('wss://station.test:33080/api/remote.mux?x=1');
  const received = [];
  s.addEventListener('message', e => received.push(e.data));
  assert.deepEqual(f.commands.map(x => x.op), ['open', 'poll']);
  assert.equal(f.commands[0].url, 'https://station.test:33080/api/remote.mux?x=1');
  f.receive(s.id, [{t: 'open'}]);
  assert.equal(s.readyState, 1);
  f.hide(true);
  f.tick();
  assert.deepEqual(f.commands.map(x => x.op), ['open', 'poll', 'poll']);
  f.receive(s.id, [{t: 'message', data: '复用'}, {t: 'message', data: '不重放'}]);
  f.hide(false);
  assert.deepEqual(received, ['复用', '不重放']);
  assert.equal(f.commands.filter(x => x.op === 'open').length, 1);
});
test('only main-frame same-origin exact mux without subprotocols is intercepted', () => {
  const f = fixture();
  for (const [url, protocols] of [
    ['wss://station.test:33080/api/else'],
    ['wss://else.test:33080/api/remote.mux'],
    ['ws://station.test:33080/api/remote.mux'],
    ['wss://station.test:33080/api/remote.mux', 'other'],
    ['wss://x@station.test:33080/api/remote.mux'],
  ]) assert.ok(new f.window.WebSocket(url, protocols) instanceof f.BrowserSocket);
  assert.deepEqual(f.commands, []);
  const iframe = fixture({isIframe: true}), unsupported = fixture({installed:false});
  assert.equal(iframe.window.WebSocket, iframe.BrowserSocket);
  assert.equal(unsupported.window.WebSocket, unsupported.BrowserSocket);
});
test('real loss closes without replay; the next DSH socket can reopen', () => {
  const f = fixture();
  const s = new f.window.WebSocket('/api/remote.mux');
  let closed = null;
  s.onclose = event => { closed = event.code; };
  f.receive(s.id, [{t: 'open'}]);
  s.send('one RPC');
  f.tick();
  f.receive(s.id, [{t: 'fail'}]);
  assert.equal(closed, 1006);
  assert.equal(s.readyState, 3);
  const next = new f.window.WebSocket('/api/remote.mux');
  assert.notEqual(next.id, s.id);
  assert.equal(f.commands.filter(x => x.op === 'send').length, 1);
});
test('compatibility fallback only before the first successful native open', () => {
  const f = fixture();
  const s = new f.window.WebSocket('/api/remote.mux');
  f.receive(s.id, [{t: 'fail'}]);
  const resumed = new f.window.WebSocket('/api/remote.mux');
  assert.ok(resumed instanceof f.BrowserSocket);
  assert.equal(f.commands.filter(x => x.op === 'open').length, 1);
});

test('foreground drains a backlog in bounded ordered slices without reopening or repolling', () => {
  const f = fixture(), s = new f.window.WebSocket('/api/remote.mux');
  const got = [];
  s.onmessage = event => got.push(Number(event.data));
  f.receive(s.id, [{t: 'open'}]);
  f.hide(true);
  f.tick();
  f.hide(false);
  const events = Array.from({length: 11}, (_, i) => ({t:'message', data:String(i)}));
  f.receive(s.id, events);
  assert.deepEqual(got, [0, 1, 2, 3]);
  const before = f.commands.length;
  f.hide(false); // A repeated visibility event must not overlap a drain.
  f.tick();
  assert.deepEqual(got, [0, 1, 2, 3, 4, 5, 6, 7]);
  assert.equal(f.commands.length, before);
  f.tick();
  assert.deepEqual(got, events.map(e => Number(e.data)));
  f.tick();
  assert.equal(f.commands.filter(c => c.op === 'open').length, 1);
  assert.equal(f.commands.at(-1).op, 'poll');
});

test('socket close follows buffered messages; page disposal cancels remaining slices', () => {
  const events = Array.from({length: 5}, (_, i) => ({t:'message', data:String(i)}));
  for (const dispose of [false, true]) {
    const f = fixture(), s = new f.window.WebSocket('/api/remote.mux');
    const got = [];
    s.onmessage = event => got.push(event.data);
    s.onclose = () => got.push('close');
    f.receive(s.id, [{t:'open'}]);
    f.tick();
    f.receive(s.id, [...events, {t:'close', code:1000}]);
    if (dispose) f.window.dispatchEvent(new Event('pagehide'));
    f.tick();
    assert.deepEqual(got, dispose ? ['0','1','2','3'] : ['0','1','2','3','4','close']);
    assert.equal(f.commands.at(-1).op, 'discard');
  }
});
