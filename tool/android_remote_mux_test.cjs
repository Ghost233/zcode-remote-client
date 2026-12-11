const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const {test} = require('node:test');

const dart = fs.readFileSync('lib/widgets/android_remote_mux.dart', 'utf8');
const script = dart.match(/const kAndroidRemoteMuxScript = r'''([\s\S]*?)'''/)[1];
function fixture({isIframe = false, installed = true, messageTasks = false} = {}) {
  const commands = [];
  const timers = new Map();
  const messages = [];
  let seq = 0, clock = 0, sequence = 0;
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
    TextEncoder, DOMException, location, performance: {now: () => clock}, crypto: require('node:crypto').webcrypto,
    MessageChannel: messageTasks ? class {
      port1 = {};
      port2 = {postMessage: data => messages.push(() => this.port1.onmessage({data}))};
    } : undefined,
    setTimeout: (fn, delay = 0) => {timers.set(++seq, [clock + delay, fn]); return seq;},
    clearTimeout: id => timers.delete(id),
  });
  return {
    window, doc, BrowserSocket, commands,
    readable: id => bridge.onmessage({data: JSON.stringify({id, readable: true})}),
    deliverMessageTasks: () => { while (messages.length) messages.shift()(); },
    receive: (id, events, opts = {}) => {
      const last = commands.filter(c => c.id === id && c.op === 'poll').at(-1);
      bridge.onmessage({data: JSON.stringify({
        id, request: opts.request ?? last.request,
        batch: {sequence: opts.sequence ?? ++sequence, events},
      })});
    },
    hide: value => { doc.hidden = value; doc.dispatchEvent(new Event('visibilitychange')); },
    tick: () => {
      if (!timers.size) return;
      const [id, [at, run]] = [...timers].sort((a,b) => a[1][0] - b[1][0])[0];
      clock = at;
      timers.delete(id);
      run();
    },
  };
}

test('native arrivals drain and ACK while hidden with all JS timers stopped', () => {
  const f = fixture({messageTasks:true}), s = new f.window.WebSocket('/api/remote.mux');
  const got = [];
  s.onmessage = e => got.push(+e.data);
  f.receive(s.id, [{t:'open'}]);
  f.hide(true);
  f.readable(s.id);
  f.receive(s.id, Array.from({length:9}, (_, i) => ({t:'message', data:String(i)})));
  f.deliverMessageTasks();
  assert.deepEqual(got, [0,1,2,3,4,5,6,7,8]);
  assert.equal(f.commands.at(-1).ack, 2);
  f.receive(s.id, [], {sequence:0});
  f.readable(s.id);
  f.receive(s.id, [{t:'message', data:'9'}]);
  assert.equal(f.commands.at(-1).ack, 3);
  assert.equal(f.doc.hidden, true);
  assert.equal(f.commands.filter(x => x.op === 'open').length, 1);
  assert.deepEqual(got, [0,1,2,3,4,5,6,7,8,9]);
});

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
  const events = Array.from({length: 11}, (_, i) => ({t:'message', data:String(i)}));
  f.receive(s.id, events);
  assert.deepEqual(got, [0, 1, 2, 3]);
  const before = f.commands.length;
  f.hide(false);
  f.window.__zcodeResumeRemoteMux(); // Native and DOM wake signals coalesce.
  f.tick();
  assert.deepEqual(got, [0, 1, 2, 3, 4, 5, 6, 7]);
  assert.equal(f.commands.length, before);
  for (let i = 0; i < 4 && got.length < events.length; i++) f.tick();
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

test('resume retries a missing poll callback on the same socket and rejects a stale reply', () => {
  const f = fixture(), s = new f.window.WebSocket('/api/remote.mux');
  const got = [];
  s.onmessage = e => got.push(e.data);
  f.receive(s.id, [{t:'open'}], {sequence:1});
  f.hide(true);
  f.tick();
  const stale = f.commands.at(-1);
  f.hide(false);
  f.window.__zcodeResumeRemoteMux();
  f.tick();
  const retried = f.commands.at(-1);
  assert.equal(retried.op, 'poll');
  assert.equal(retried.id, stale.id);
  assert.equal(retried.ack, 1);
  assert.notEqual(retried.request, stale.request);
  const events = [{t:'message',data:'a'}, {t:'message',data:'b'}];
  f.receive(s.id, events, {sequence:2,request:stale.request});
  assert.deepEqual(got, []);
  f.receive(s.id, events, {sequence:2,request:retried.request});
  assert.deepEqual(got, ['a','b']);
  f.tick();
  assert.equal(f.commands.at(-1).ack, 2);
  // Native still holds the old batch if the previous acknowledgement was lost.
  f.receive(s.id, events, {sequence:2});
  f.tick();
  assert.equal(f.commands.at(-1).ack, 2);
  f.receive(s.id, [{t:'message',data:'c'}], {sequence:3});
  assert.deepEqual(got, ['a','b','c']);
  assert.equal(f.commands.filter(c => c.op === 'open').length, 1);
  assert.equal(f.commands.filter(c => c.op === 'send').length, 0);
});

test('stalled poll retries even without a visibility event and never replays sends', () => {
  const f = fixture(), s = new f.window.WebSocket('/api/remote.mux');
  f.receive(s.id, [{t:'open'}], {sequence:1});
  s.send('original RPC');
  f.tick();
  const stale = f.commands.at(-1);
  f.tick();
  assert.equal(f.commands.at(-1).op,'poll');
  assert.equal(f.commands.at(-1).id,stale.id);
  assert.notEqual(f.commands.at(-1).request,stale.request);
  assert.equal(f.commands.filter(c=>c.op==='send').length,1);
});

test('pagehide discards old socket, and a delayed bridge reply cannot reach its replacement', () => {
  const f = fixture(), old = new f.window.WebSocket('/api/remote.mux');
  const got = [];
  old.onmessage = e => got.push(e.data);
  f.receive(old.id,[{t:'open'}],{sequence:1});
  f.tick();
  const stale = f.commands.at(-1);
  f.window.dispatchEvent(new Event('pagehide'));
  const newer = new f.window.WebSocket('/api/remote.mux');
  newer.onmessage = e => got.push(e.data);
  f.receive(old.id,[{t:'message',data:'old'}],{sequence:2,request:stale.request});
  f.receive(newer.id,[{t:'open'},{t:'message',data:'new'}],{sequence:1});
  assert.deepEqual(got,['new']);
  assert.notEqual(newer.id,old.id);
});

test('hidden renderer recovers an outstanding lost poll on another readable notification without timers', () => {
  const f = fixture({messageTasks:true}), s = new f.window.WebSocket('/api/remote.mux');
  const got = [];
  s.onmessage = e => got.push(e.data);
  f.receive(s.id, [{t:'open'}]);
  f.hide(true);
  f.readable(s.id);
  const lost = f.commands.at(-1);
  assert.equal(lost.op, 'poll');
  f.readable(s.id);
  f.readable(s.id);
  f.deliverMessageTasks();
  const recovered = f.commands.at(-1);
  assert.equal(recovered.request, lost.request + 1);
  assert.equal(recovered.ack, lost.ack);
  f.readable(s.id);
  f.deliverMessageTasks();
  assert.equal(f.commands.at(-1).request, recovered.request);
  f.receive(s.id, [{t:'message', data:'first'}], {request:lost.request, sequence:2});
  f.receive(s.id, [{t:'message', data:'first'}], {request:recovered.request, sequence:2});
  f.receive(s.id, [{t:'message', data:'second'}], {sequence:3});
  assert.deepEqual(got, ['first', 'second']);
  assert.equal(f.commands.filter(c=>c.op==='open').length, 1);
});

test('foreground keeps polling native batches immediately while real data is flowing', () => {
  const f = fixture({messageTasks:true}), s = new f.window.WebSocket('/api/remote.mux');
  const got=[];
  s.onmessage=e=>got.push(e.data);
  f.receive(s.id,[{t:'open'}]);
  f.readable(s.id);
  const initial=f.commands.at(-1);
  f.receive(s.id,[{t:'message',data:'one'}],{sequence:2});
  assert.equal(f.commands.at(-1).request, initial.request+1);
  assert.equal(f.commands.at(-1).ack,2);
  f.receive(s.id,[{t:'message',data:'two'}],{sequence:3});
  assert.equal(f.commands.at(-1).ack,3);
  const after=f.commands.length;
  f.receive(s.id,[],{sequence:0});
  assert.equal(f.commands.length,after, 'idle poll still backs off');
  assert.deepEqual(got,['one','two']);
  assert.equal(f.commands.filter(c=>c.op==='open').length,1);
});
