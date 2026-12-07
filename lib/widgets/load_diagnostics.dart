/// Opt-in WebView probe. Never emit URLs, bodies, headers, IDs or page text.
/// Unknown protocols stay opaque. The WS names below are only reported when
/// the browser exposes DSH's unencrypted mux envelope.
const loadDiagnosticsScript = r'''
(() => {
  if (window.top !== window) return;
  if (window.__zcodeLoadDiagnostics) {
    window.__zcodeLoadDiagnosticsSetEnabled?.(true);
    return;
  }
  let active = true;
  window.__zcodeLoadDiagnosticsSetEnabled = enabled => {
    active = enabled === true;
    if (!active) {
      pending.clear();
      recent.length = 0;
    }
  };
  const labels = new Set(['session/list', 'session/modelCatalog',
    'session/follow', 'workspace/follow', 'session/events', 'session/page']);
  const pending = new Map(), recent = [];
  let seq = 0;
  const ms = () => Math.round(performance.now());
  const begin = name => {
    if (!active || pending.size >= 64) return null;
    const id = ++seq;
    pending.set(id, {id, name, start: ms()});
    return id;
  };
  const record = value => {
    if (!active) return;
    recent.push(value);
    if (recent.length > 40) recent.shift();
  };
  const end = (id, status, frameChars) => {
    const r = pending.get(id);
    if (!r) return;
    pending.delete(id);
    record({id, name: r.name, status, duration: ms() - r.start,
      ...(frameChars === undefined ? {} : {frameChars})});
  };
  window.__zcodeLoadDiagnostics = () => ({
    page: String(performance.timeOrigin),
    pending: [...pending.values()].map(r => ({
      id: r.id, name: r.name, duration: ms() - r.start, status: 'waiting'
    })),
    recent: recent.slice()
  });
  function pathOf(input) {
    try {
      const u = new URL(typeof input === 'string' || input instanceof URL
        ? input : input.url, document.baseURI);
      if (u.host !== location.host) return '';
      return u.pathname;
    } catch (_) { return ''; }
  }
  // Passive, same-origin only. No caching policy, network, or resource changes.
  try {
    new PerformanceObserver(list => {
      if (!active) return;
      for (const e of list.getEntries()) {
        try {
          const u = new URL(e.name, document.baseURI);
          if (u.origin !== location.origin || !/\.m?js$/i.test(u.pathname) ||
              !Number.isFinite(e.duration)) continue;
          const status = e.responseStatus === 304 ? 'jsValidated' :
            e.transferSize > 0 ? 'jsTransferred' :
            e.transferSize === 0 && e.decodedBodySize > 0 ? 'jsLocal' : null;
          if (!status) continue;
          record({id: ++seq, name: 'JS 资源', status, duration: Math.max(0, Math.round(e.duration))});
        } catch (_) {}
      }
    }).observe({type: 'resource', buffered: true});
  } catch (_) {}
  const fetchOriginal = window.fetch;
  if (typeof fetchOriginal === 'function') window.fetch = function(input) {
    if (!active) return Reflect.apply(fetchOriginal, this, arguments);
    const route = pathOf(input).match(/\/api\/(session|workspace)[/.]([a-zA-Z]+)$/);
    const name = route && route[1] + '/' + route[2];
    if (!labels.has(name)) return Reflect.apply(fetchOriginal, this, arguments);
    const id = begin(name);
    try {
      const p = Reflect.apply(fetchOriginal, this, arguments);
      // Attach an observer without replacing/reading the Response or its body.
      p.then(r => end(id, r.ok ? 'headers' : 'error'), () => end(id, 'error'));
      return p;
    } catch (e) { end(id, 'error'); throw e; }
  };
  const Original = window.WebSocket;
  if (typeof Original !== 'function') return;
  window.WebSocket = new Proxy(Original, {construct(target, args, receiver) {
    const socket = Reflect.construct(target, args, receiver);
    if (!active || !/\/api\/remote\.mux$/.test(pathOf(args[0]))) return socket;
    const streams = new Map(), originalSend = socket.send;
    const handshake = begin('WebSocket');
    socket.addEventListener('open', () => end(handshake, 'connected'), {once: true});
    const finish = () => {
      end(handshake, 'error');
      streams.forEach(r => end(r.id, 'interrupted'));
      streams.clear();
    };
    socket.addEventListener('close', finish, {once: true});
    socket.addEventListener('error', finish, {once: true});
    socket.send = function(data) {
      if (!active) {
        streams.clear();
        return Reflect.apply(originalSend, this, arguments);
      }
      let id = null;
      try {
        // Only inspect known metadata, never retain the envelope or payload.
        if (typeof data === 'string' && data.length < 4096) {
          const msg = JSON.parse(data);
          if (msg.type === 'open' && (labels.has(msg.endpoint) || msg.endpoint === '$events') &&
              typeof msg.streamId === 'string' && msg.streamId.length <= 128 &&
              !streams.has(msg.streamId) && streams.size < 64) {
            const readyGate = msg.endpoint === '$events';
            id = begin(readyGate ? 'DSH 连接就绪' : msg.endpoint);
            if (id !== null) streams.set(msg.streamId, {id, readyGate, name: msg.endpoint});
          } else if (msg.type === 'cancel' && streams.has(msg.streamId)) {
            end(streams.get(msg.streamId).id, 'interrupted');
            streams.delete(msg.streamId);
          }
        }
      } catch (_) {}
      try { return Reflect.apply(originalSend, this, arguments); }
      catch (e) {
        end(id, 'error'); if (id !== null) for (const [key, value] of streams) {
          if (value.id === id) { streams.delete(key); break; }
        }
        throw e;
      }
    };
    socket.addEventListener('message', ({data}) => {
      if (!active) { streams.clear(); return; }
      if (typeof data !== 'string' || !streams.size) return;
      // DSH JSON envelope starts with type and streamId. Read at most the
      // prefix; never parse a large history snapshot on the UI thread twice.
      const m = /^\{\s*"type"\s*:\s*"(item|end|error)"\s*,\s*"streamId"\s*:\s*"([a-zA-Z0-9_.:-]{1,128})"/.exec(data.slice(0, 220));
      if (!m || !streams.has(m[2])) return;
      const watched = streams.get(m[2]);
      if (watched.readyGate && m[1] === 'item' &&
          !/^\s*,\s*"value"\s*:\s*\{\s*"type"\s*:\s*"ready"/.test(data.slice(m[0].length, m[0].length + 96))) return;
      // String.length is a cheap UTF-16 size hint, not bytes on the wire.
      // Do not parse or copy the potentially large frame for its diagnostics.
      end(watched.id, m[1] === 'item' ? (watched.readyGate ? 'connected' : 'firstFrame') : (m[1] === 'error' ? 'error' : 'interrupted'),
        m[1] === 'item' && watched.name === 'session/follow' ? data.length : undefined);
      streams.delete(m[2]);
    });
    return socket;
  }});
})();
''';

class LoadDiagnosticRecord {
  const LoadDiagnosticRecord(
    this.id,
    this.name,
    this.status,
    this.duration, {
    this.frameChars,
  });
  final int id;
  final String name;
  final String status;
  final int duration;
  final int? frameChars;

  static const _names = {
    'session/list',
    'session/modelCatalog',
    'session/follow',
    'workspace/follow',
    'session/events',
    'session/page',
    'WebSocket',
    'DSH 连接就绪',
    'JS 资源',
  };
  static const _states = {
    'waiting',
    'headers',
    'firstFrame',
    'connected',
    'error',
    'interrupted',
    'jsLocal',
    'jsValidated',
    'jsTransferred',
  };

  static LoadDiagnosticRecord? parse(Object? input) {
    if (input is! Map) return null;
    final id = input['id'];
    final name = input['name'];
    final status = input['status'];
    final duration = input['duration'];
    if (id is! int ||
        id < 1 ||
        name is! String ||
        !_names.contains(name) ||
        status is! String ||
        !_states.contains(status) ||
        duration is! int ||
        duration < 0) {
      return null;
    }
    final size = input['frameChars'];
    return LoadDiagnosticRecord(
      id,
      name,
      status,
      duration,
      frameChars:
          name == 'session/follow' &&
              status == 'firstFrame' &&
              size is int &&
              size > 0 &&
              size <= 1073741824
          ? size
          : null,
    );
  }

  String get stage => switch (status) {
    'waiting' => '等待中',
    'headers' => '响应头已到',
    'firstFrame' => '首帧已到',
    'connected' => '已连接',
    'interrupted' => '中断',
    'jsLocal' => '未产生网络传输',
    'jsValidated' => '304 缓存校验',
    'jsTransferred' => '有网络传输',
    _ => '失败',
  };

  String get elapsed => duration < 1000
      ? '$duration ms'
      : '${(duration / 1000).toStringAsFixed(1)} s';
}
