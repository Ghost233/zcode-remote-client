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
  let active = true, epoch = 0, pendingSizes = 0;
  window.__zcodeLoadDiagnosticsSetEnabled = enabled => {
    active = enabled === true;
    if (!active) {
      epoch++;
      pending.clear();
      recent.length = 0;
      connection.length = 0;
    }
  };
  const labels = new Set(['session/list', 'session/modelCatalog',
    'session/follow', 'workspace/follow', 'session/events', 'session/page']);
  const pending = new Map(), recent = [], connection = [];
  let seq = 0, socketSeq = 0;
  const socketInfo = new WeakMap();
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
  const trace = (name, status, details) => {
    if (!active) return;
    connection.push({id: ++seq, name, status, duration: ms(), ...details});
    if (connection.length > 14) connection.shift();
  };
  // Only small numeric samples from the native bridge; no URL, protocol IDs or frame data.
  window.__zcodeDiagnosticMuxDelivery = (socket, arrived, nativeBackground, pageHidden, terminal) => {
    const info = socketInfo.get(socket);
    if (!active || !info || !Number.isSafeInteger(arrived) || arrived <= 0 ||
        typeof nativeBackground !== 'boolean') return;
    const status = terminal === true
      ? (nativeBackground ? 'muxBackgroundTerminal' : 'muxForegroundTerminal')
      : nativeBackground
        ? (pageHidden ? 'muxBackgroundDelivered' : 'muxBackgroundQueued')
        : (pageHidden ? 'muxHiddenDelivery' : 'muxForegroundDelivered');
    if (info.status === status && info.epoch === epoch) return;
    info.status = status;
    info.epoch = epoch;
    const age = Date.now() - arrived;
    const details = {muxEpoch: info.number};
    if (Number.isSafeInteger(age) && age >= 0 && age <= 86400000) details.muxDeliveryMs = age;
    trace('WebSocket', status, details);
  };
  window.addEventListener?.('online', () => trace('网页网络状态', 'browserOnline'), true);
  window.addEventListener?.('offline', () => trace('网页网络状态', 'browserOffline'), true);
  document.addEventListener?.('visibilitychange', () => {
    trace('网页可见性', document.hidden ? 'pageHidden' : 'pageVisible');
  }, true);
  window.addEventListener?.('pagehide', () => trace('网页可见性', 'pageLeft'), true);
  const end = (id, status) => {
    const r = pending.get(id);
    if (!r) return;
    pending.delete(id);
    const result = {id, name: r.name, status, duration: ms() - r.start};
    record(result);
    return result;
  };
  window.__zcodeLoadDiagnostics = () => ({
    page: String(performance.timeOrigin),
    pending: [...pending.values()].map(r => ({
      id: r.id, name: r.name, duration: ms() - r.start, status: 'waiting'
    })),
    recent: recent.slice(),
    connection: connection.slice(),
  });
  function pathOf(input) {
    try {
      const u = new URL(typeof input === 'string' || input instanceof URL
        ? input : input.url, document.baseURI);
      if (u.host !== location.host) return '';
      return u.pathname;
    } catch (_) { return ''; }
  }
  function routeName(path) {
    const route = path.match(/\/api\/(session|workspace)[/.]([a-zA-Z]+)$/);
    return route && route[1] + '/' + route[2];
  }
  // Count UTF-8 without encoding or copying the page's history snapshot.
  // Large frames yield between chunks, and disabling diagnostics drops the result.
  function frameSize(data, result) {
    const chunk = 65536, large = data.length > chunk;
    if (!result || (large && pendingSizes >= 2)) return;
    let i = 0, bytes = 0;
    const generation = epoch;
    if (large) pendingSizes++;
    const step = () => {
      if (active && generation === epoch) {
        const until = Math.min(i + chunk, data.length);
        for (; i < until; i++) {
          const c = data.charCodeAt(i);
          if (c < 0x80) bytes++;
          else if (c < 0x800) bytes += 2;
          else if (c >= 0xd800 && c <= 0xdbff &&
                   data.charCodeAt(i + 1) >= 0xdc00 && data.charCodeAt(i + 1) <= 0xdfff) {
            bytes += 4;
            i++;
          } else bytes += 3;
        }
        if (i < data.length) { setTimeout(step, 0); return; }
        result.frameBytes = bytes;
      }
      if (large) pendingSizes--;
    };
    if (large) setTimeout(step, 0);
    else step();
  }
  // Passive, same-origin only. Resource Timing supplies wire (incl. headers)
  // and decoded-body figures without consuming the application's Response.
  try {
    new PerformanceObserver(list => {
      if (!active) return;
      for (const e of list.getEntries()) {
        try {
          const u = new URL(e.name, document.baseURI);
          if (u.origin !== location.origin || !Number.isFinite(e.duration)) continue;
          const isJs = /\.m?js$/i.test(u.pathname);
          const route = routeName(u.pathname);
          if (!isJs && (e.initiatorType !== 'fetch' || !labels.has(route))) continue;
          const transferKnown = Number.isSafeInteger(e.transferSize) &&
            (e.transferSize > 0 || (e.transferSize === 0 && e.decodedBodySize > 0));
          const status = isJs ? (e.responseStatus === 304 ? 'jsValidated' :
            e.transferSize > 0 ? 'jsTransferred' :
            transferKnown ? 'jsLocal' : null) : 'httpBody';
          if (!status || (!isJs && !transferKnown && !(e.decodedBodySize > 0))) continue;
          record({id: ++seq, name: isJs ? 'JS 资源' : route, status,
            duration: Math.max(0, Math.round(e.duration)),
            ...(transferKnown ? {transferBytes: e.transferSize} : {}),
            ...(e.decodedBodySize > 0 ? {bodyBytes: e.decodedBodySize} : {})});
        } catch (_) {}
      }
    }).observe({type: 'resource', buffered: true});
  } catch (_) {}
  const fetchOriginal = window.fetch;
  if (typeof fetchOriginal === 'function') window.fetch = function(input) {
    if (!active) return Reflect.apply(fetchOriginal, this, arguments);
    const name = routeName(pathOf(input));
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
    const diagnosticId = {muxEpoch: ++socketSeq};
    socketInfo.set(socket, {number: diagnosticId.muxEpoch});
    trace('WebSocket', window.__zcodeIsNativeMux?.(socket) ? 'nativeOpening' : 'browserOpening', diagnosticId);
    socket.addEventListener('open', () => {
      end(handshake, 'connected');
      trace('WebSocket', 'connected', diagnosticId);
    }, {once: true});
    const finish = () => {
      end(handshake, 'error');
      streams.forEach(r => end(r.id, 'interrupted'));
      streams.clear();
    };
    socket.addEventListener('close', event => {
      finish();
      if (!active) return;
      const allowed = {
        native_queue_limit: 'muxQueueLimit',
        native_queue_frame_limit: 'muxFrameLimit',
        native_queue_chars_limit: 'muxByteLimit',
        native_queue_events_limit: 'muxEventLimit',
        native_socket_keepalive_timeout: 'muxKeepAliveTimeout',
        native_socket_timeout: 'muxTransportTimeout',
        native_socket_tls: 'muxTransportTls',
        native_socket_eof: 'muxTransportEof',
        native_socket_io: 'muxTransportIo',
        native_connection_gone: 'muxConnectionGone',
        native_socket_failure: 'muxSocketFailure',
        native_bridge_failure: 'muxBridgeFailure',
        native_unsupported_frame: 'muxSocketFailure',
      };
      const status = Object.prototype.hasOwnProperty.call(allowed, event.reason)
        ? allowed[event.reason] : 'muxClosed';
      trace('WebSocket', status, diagnosticId);
      record({id: ++seq, name: 'WebSocket', status, duration: 0});
    }, {once: true});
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
        if (watched.readyGate) {
          trace('DSH 连接就绪', m[1] === 'item' ? 'connected' : 'interrupted');
        }
        const result = end(watched.id, m[1] === 'item' ? (watched.readyGate ? 'connected' : 'firstFrame') : (m[1] === 'error' ? 'error' : 'interrupted'));
      if (m[1] === 'item' && !watched.readyGate) frameSize(data, result);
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
    this.frameBytes,
    this.transferBytes,
    this.bodyBytes,
    this.muxEpoch,
    this.muxDeliveryMs,
  });
  final int id;
  final String name;
  final String status;
  final int duration;
  final int? frameBytes;
  final int? transferBytes;
  final int? bodyBytes;
  final int? muxEpoch;
  final int? muxDeliveryMs;

  @override
  bool operator ==(Object other) =>
      other is LoadDiagnosticRecord &&
      id == other.id &&
      name == other.name &&
      status == other.status &&
      duration == other.duration &&
      frameBytes == other.frameBytes &&
      transferBytes == other.transferBytes &&
      bodyBytes == other.bodyBytes &&
      muxEpoch == other.muxEpoch &&
      muxDeliveryMs == other.muxDeliveryMs;

  @override
  int get hashCode => Object.hash(
    id,
    name,
    status,
    duration,
    frameBytes,
    transferBytes,
    bodyBytes,
    muxEpoch,
    muxDeliveryMs,
  );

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
    '网页网络状态',
    '网页可见性',
  };
  static const _states = {
    'waiting',
    'headers',
    'httpBody',
    'firstFrame',
    'connected',
    'error',
    'interrupted',
    'muxQueueLimit',
    'muxFrameLimit',
    'muxByteLimit',
    'muxEventLimit',
    'muxKeepAliveTimeout',
    'muxTransportTimeout',
    'muxTransportTls',
    'muxTransportEof',
    'muxTransportIo',
    'muxConnectionGone',
    'muxSocketFailure',
    'muxBridgeFailure',
    'muxClosed',
    'jsLocal',
    'jsValidated',
    'jsTransferred',
    'browserOnline',
    'browserOffline',
    'pageHidden',
    'pageVisible',
    'pageLeft',
    'nativeOpening',
    'browserOpening',
    'muxBackgroundTerminal',
    'muxForegroundTerminal',
    'muxBackgroundDelivered',
    'muxBackgroundQueued',
    'muxHiddenDelivery',
    'muxForegroundDelivered',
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
    int? byteCount(String key, {bool allowZero = false}) {
      final value = input[key];
      return value is int &&
              value >= (allowZero ? 0 : 1) &&
              value <= 9007199254740991
          ? value
          : null;
    }

    final resource =
        status == 'httpBody' || (name == 'JS 资源' && status.startsWith('js'));
    return LoadDiagnosticRecord(
      id,
      name,
      status,
      duration,
      frameBytes: status == 'firstFrame' ? byteCount('frameBytes') : null,
      transferBytes: resource
          ? byteCount('transferBytes', allowZero: true)
          : null,
      bodyBytes: resource ? byteCount('bodyBytes') : null,
      muxEpoch: name == 'WebSocket' ? byteCount('muxEpoch') : null,
      muxDeliveryMs: name == 'WebSocket'
          ? byteCount('muxDeliveryMs', allowZero: true)
          : null,
    );
  }

  static String formatBytes(int bytes) {
    final scale = bytes >= 1000000000
        ? (1000000000, 'GB')
        : bytes >= 1000000
        ? (1000000, 'MB')
        : bytes >= 1000
        ? (1000, 'KB')
        : (1, 'B');
    final divisor = scale.$1;
    final roundedFraction = ((bytes % divisor) * 100 + divisor ~/ 2) ~/ divisor;
    final whole = bytes ~/ divisor + roundedFraction ~/ 100;
    final fraction = (roundedFraction % 100).toString().padLeft(2, '0');
    return '$whole.$fraction ${scale.$2}';
  }

  List<String> get sizeDetails => [
    if (frameBytes case final bytes?) '首帧（解压后） ${formatBytes(bytes)}',
    if (transferBytes case final bytes?) '网络传输（含响应头） ${formatBytes(bytes)}',
    if (bodyBytes case final bytes?) '响应体（解压后） ${formatBytes(bytes)}',
    if (status == 'firstFrame' && frameBytes == null) '首帧大小未测到',
  ];

  String get stage => switch (status) {
    'waiting' => '等待中',
    'headers' => '响应头已到',
    'httpBody' => '响应已加载',
    'firstFrame' => '首帧已到',
    'connected' => '已连接',
    'interrupted' => '中断',
    'muxQueueLimit' => '后台帧积压超限',
    'muxFrameLimit' => '单帧超过接收上限',
    'muxByteLimit' => '未确认帧累计大小超限',
    'muxEventLimit' => '未确认帧数超限',
    'muxKeepAliveTimeout' => '原生心跳未收到 Pong',
    'muxTransportTimeout' => '原生连接超时',
    'muxTransportTls' => '原生 TLS 连接异常',
    'muxTransportEof' => '原生连接读到 EOF',
    'muxTransportIo' => '原生连接读写中断',
    'muxConnectionGone' => '原生连接已不存在',
    'muxSocketFailure' => '原生连接中断',
    'muxBridgeFailure' => '页面与原生桥接失败',
    'muxClosed' => '连接已关闭',
    'browserOnline' => '网页收到上线事件',
    'browserOffline' => '网页收到离线事件',
    'pageHidden' => '网页进入后台',
    'pageVisible' => '网页回到前台',
    'pageLeft' => '网页离开当前文档',
    'nativeOpening' => '正在打开 Android 原生连接',
    'browserOpening' => '正在打开 WebView 连接',
    'muxBackgroundTerminal' => '原生连接在后台结束',
    'muxForegroundTerminal' => '原生连接在前台结束',
    'muxBackgroundDelivered' => '后台收到，后台交给网页',
    'muxBackgroundQueued' => '后台收到，回前台才交给网页',
    'muxHiddenDelivery' => '进入后台前收到，隐藏时交给网页',
    'muxForegroundDelivered' => '前台收到并交给网页',
    'jsLocal' => '未产生网络传输',
    'jsValidated' => '304 缓存校验',
    'jsTransferred' => '有网络传输',
    _ => '失败',
  };

  String get elapsed => duration < 1000
      ? '$duration ms'
      : '${(duration / 1000).toStringAsFixed(1)} s';
}
