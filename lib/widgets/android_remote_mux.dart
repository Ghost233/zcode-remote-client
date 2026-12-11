import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// Only the configured main-frame origin has this bridge. Ordinary WebViews
/// and all other WebSocket routes keep using Chromium's transport.
class AndroidRemoteMux {
  AndroidRemoteMux(this.origin);
  final String origin;
  final String _owner = 'view_${++_owners}';
  static int _owners = 0;
  static const _channel = MethodChannel('app/remote_mux');
  static final _readable = const EventChannel('app/remote_mux_readable')
      .receiveBroadcastStream();
  StreamSubscription<dynamic>? _readableSubscription;
  Future<void> Function(WebMessage)? _reply;
  Future<void> _tail = Future<void>.value();
  bool _disposed = false;

  Future<void> install(InAppWebViewController controller) async {
    if (!await WebViewFeature.isFeatureSupported(
          WebViewFeature.WEB_MESSAGE_LISTENER,
        ) ||
        !await WebViewFeature.isFeatureSupported(
          WebViewFeature.DOCUMENT_START_SCRIPT,
        ) ||
        _disposed) {
      return;
    }
    await controller.addWebMessageListener(
      WebMessageListener(
        jsObjectName: '__zcodeRemoteMux',
        allowedOriginRules: {origin},
        onPostMessage: (message, sourceOrigin, isMainFrame, reply) {
          if (_disposed || !isMainFrame) return;
          final uri = Uri.tryParse(sourceOrigin?.toString() ?? '');
          if (uri == null || !uri.hasAuthority || uri.origin != origin) return;
          final raw = message?.data;
          if (raw is! String || raw.length > 8 * 1024 * 1024) return;
          _reply = reply.postMessage;
          _tail = _tail.then((_) => _handle(raw, reply.postMessage));
        },
      ),
    );
    await controller.addUserScript(
      userScript: UserScript(
        source: kAndroidRemoteMuxScript,
        injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
        forMainFrameOnly: true,
      ),
    );
    if (_disposed) return;
    _readableSubscription = _readable.listen(
      (event) {
        if (!_disposed && event is Map && event['owner'] == _owner) {
          final reply = _reply;
          if (reply != null) unawaited(_signalReadable(reply, event['id']));
        }
      },
      onError: (Object _) {
        // Periodic polling is the fallback if native notifications are absent.
      },
    );
  }

  Future<void> _signalReadable(
    Future<void> Function(WebMessage) reply,
    Object? id,
  ) async {
    try {
      await reply(WebMessage(data: jsonEncode({'id': id, 'readable': true})))
          .timeout(const Duration(seconds: 3));
    } catch (_) {}
  }

  Future<void> _handle(
    String raw,
    Future<void> Function(WebMessage) sendReply,
  ) async {
    if (_disposed) return;
    String? id;
    String? op;
    int? request;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      id = map['id'] as String;
      op = map['op'] as String;
      request = map['request'] as int?;
      if (!const {'open', 'send', 'close', 'discard', 'poll'}.contains(op)) {
        return;
      }
      final result = await _channel.invokeMethod<Object?>(op, {
        'owner': _owner,
        'id': id,
        'origin': origin,
        'url': map['url'],
        'data': map['data'],
        'code': map['code'],
        'ack': map['ack'],
      });
      if (op == 'poll' && !_disposed) {
        await sendReply(
          WebMessage(
            data: jsonEncode({
              'id': id,
              'request': map['request'],
              'batch': result,
            }),
          ),
        ).timeout(const Duration(seconds: 3));
      }
    } on TimeoutException {
      // Do not let a suspended WebView block every later bridge request.
      // Native retains the batch and the page retries the poll.
    } catch (_) {
      if (id != null && !_disposed) {
        try {
          await sendReply(
            WebMessage(
              data: jsonEncode({
                'id': id,
                if (op == 'poll') ...{
                  'request': request,
                  'retry': true,
                } else
                  'fatal': true,
              }),
            ),
          ).timeout(const Duration(seconds: 3));
        } catch (_) {}
      }
    }
  }

  Future<void> resume(InAppWebViewController controller) async {
    if (_disposed) return;
    try {
      await controller.evaluateJavascript(
        source: 'window.__zcodeResumeRemoteMux?.()',
      );
    } catch (_) {
      // The renderer may be gone. The existing recovery path owns navigation.
    }
  }

  void dispose() {
    _disposed = true;
    unawaited(_readableSubscription?.cancel());
    _reply = null;
    unawaited(
      _tail.then((_) async {
        try {
          await _channel.invokeMethod<void>('dispose', {'owner': _owner});
        } catch (_) {}
      }),
    );
  }
}

const kAndroidRemoteMuxScript = r'''
(function () {
  'use strict';
  const bridge = window.__zcodeRemoteMux;
  const Native = window.WebSocket;
  if (!bridge || typeof Native !== 'function' || window !== window.top) return;
  // DOM lifetimes get unique IDs; old page messages cannot reuse a connection.
  const prefix = Array.from(crypto.getRandomValues(new Uint32Array(3))).join('-');
  const connections = new Map();
  // Give WebView input/layout a turn between slices of a native batch. Socket
  // order and contents remain untouched, including control and terminal frames.
  const framesPerSlice = 4;
  const sliceBudgetMs = 5;
  // Chromium can throttle timers in hidden documents. Use a message task
  // for catch-up slices, while still yielding to other WebView work.
  const taskChannel = typeof MessageChannel === 'function' ? new MessageChannel() : null;
  const tasks = new Map();
  let taskId = 0;
  if (taskChannel) taskChannel.port1.onmessage = ({data: id}) => {
    const run = tasks.get(id);
    tasks.delete(id);
    run?.();
  };
  function scheduleSlice(run) {
    if (!taskChannel || !document.hidden) return setTimeout(run, 0);
    const id = ++taskId;
    tasks.set(id, run);
    taskChannel.port2.postMessage(id);
    return -id;
  }
  function cancelSlice(id) {
    if (id < 0) tasks.delete(-id);
    else clearTimeout(id);
  }
  let next = 0;
  let fallback = false;
  function command(id, op, fields) {
    const wire = JSON.stringify({ id, op, ...fields });
    if (wire.length > 8 * 1024 * 1024) {
      throw new DOMException('Station request exceeds the native bridge limit', 'QuotaExceededError');
    }
    bridge.postMessage(wire);
  }
  class Socket extends EventTarget {
    constructor(url, httpUrl) {
      super();
      this.id = prefix + '-' + (++next);
      this.url = url;
      this.readyState = 0;
      this.protocol = '';
      this.extensions = '';
      this.binaryType = 'blob';
      this.bufferedAmount = 0;
      this.request = 0;
      this.waiting = 0;
      this.retryOf = 0;
      this.readableRetry = null;
      this.ack = 0;
      this.sequence = 0;
      this.idle = 0;
      this.timer = null;
      this.retryTimer = null;
      this.drainTimer = null;
      this.batch = null;
      this.offset = 0;
      this.readable = false;
      connections.set(this.id, this);
      command(this.id, 'open', { url: httpUrl });
      this.poll();
    }
    poll(force = false, retryOf = 0) {
      if (this.readyState === 3 || this.batch !== null || (this.waiting && !force)) return;
      clearTimeout(this.timer);
      clearTimeout(this.retryTimer);
      this.timer = null;
      this.retryOf = retryOf;
      this.waiting = ++this.request;
      command(this.id, 'poll', { request: this.waiting, ack: this.ack });
      this.retryTimer = setTimeout(() => this.poll(true), document.hidden ? 4000 : 1500);
    }
    wake() {
      if (this.batch !== null) {
        cancelSlice(this.drainTimer);
        this.drain();
      } else {
        this.poll(true);
      }
    }
    signalReadable() {
      this.readable = true;
      if (!this.waiting && this.batch === null) {
        this.readable = false;
        this.poll();
      } else if (document.hidden && taskChannel && this.waiting && !this.retryOf && this.readableRetry === null) {
        // A follow-up native arrival can rescue a lost poll reply even when
        // hidden document timers are throttled. Coalesce to one retry and
        // continue accepting the original reply if it arrives first.
        const waiting = this.waiting;
        this.readableRetry = scheduleSlice(() => {
          this.readableRetry = null;
          if (document.hidden && this.waiting === waiting && this.batch === null) {
            this.poll(true, waiting);
          }
        });
      }
    }
    emit(event) {
      this.dispatchEvent(event);
      const handler = this['on' + event.type];
      if (typeof handler === 'function') {
        try { handler.call(this, event); }
        catch (error) { if (typeof reportError === 'function') reportError(error); }
      }
    }
    send(data) {
      if (this.readyState === 0) throw new DOMException('Connecting', 'InvalidStateError');
      if (this.readyState !== 1) return;
      if (typeof data !== 'string') {
        throw new TypeError('Station remote mux requires JSON text');
      }
      command(this.id, 'send', { data });
    }
    close(code, reason) {
      if (this.readyState >= 2) return;
      if (code !== undefined && code !== 1000 && !(code >= 3000 && code <= 4999)) {
        throw new DOMException('Invalid close code', 'InvalidAccessError');
      }
      const text = reason === undefined ? '' : String(reason);
      if (new TextEncoder().encode(text).length > 123) {
        throw new DOMException('Close reason too long', 'SyntaxError');
      }
      if (this.readyState === 0) {
        this.finish({ t: 'close', code: 1006 });
        return;
      }
      this.readyState = 2;
      command(this.id, 'close', { code, data: text });
    }
    finish(item) {
      if (this.readyState === 3) return;
      const pending = this.readyState === 0;
      this.cancelDelivery();
      this.readyState = 3;
      connections.delete(this.id);
      command(this.id, 'discard');
      if (item.t === 'fail') {
        // Only fall back if no RPC could have been sent over this socket.
        // The DSH page owns retries; never replay any queued RPCs here.
        if (pending) fallback = true;
        this.emit(new Event('error'));
      }
      this.emit(new CloseEvent('close', {
        code: item.code || 1006, reason: item.reason || '',
        wasClean: item.t === 'close' && item.code !== 1006,
      }));
    }
    cancelDelivery() {
      clearTimeout(this.timer);
      cancelSlice(this.drainTimer);
      clearTimeout(this.retryTimer);
      if (this.readableRetry !== null) cancelSlice(this.readableRetry);
      this.readableRetry = null;
      this.retryOf = 0;
      this.timer = this.drainTimer = this.retryTimer = null;
      this.batch = null;
      this.offset = 0;
      this.waiting = 0;
    }
    accept(message) {
      if (this.readyState === 3 || !this.waiting ||
          (this.waiting !== message.request && this.retryOf !== message.request)) return;
      if (message.retry) return; // Retry the same unacknowledged batch, never a send.
      const packet = message.batch;
      if (!packet || !Array.isArray(packet.events) || !Number.isSafeInteger(packet.sequence)) return;
      clearTimeout(this.retryTimer);
      this.retryTimer = null;
      this.waiting = 0;
      this.retryOf = 0;
      if (this.readableRetry !== null) cancelSlice(this.readableRetry);
      this.readableRetry = null;
      this.sequence = packet.sequence;
      // A lost acknowledgement may replay a batch from native, not to the page.
      this.batch = this.sequence > 0 && this.sequence <= this.ack ? [] : packet.events;
      this.offset = 0;
      this.drain();
    }
    drain() {
      this.drainTimer = null;
      if (this.batch === null || this.readyState === 3) return;
      const started = performance.now();
      const first = this.offset;
      while (this.readyState !== 3 && this.batch !== null && this.offset < this.batch.length) {
        const item = this.batch[this.offset++];
        if (item.t === 'open' && this.readyState === 0) {
          this.readyState = 1;
          this.extensions = item.extensions || '';
          this.emit(new Event('open'));
        } else if (item.t === 'message' && this.readyState === 1) {
          this.emit(new MessageEvent('message', { data: item.data, origin: location.origin }));
          try {
            window.__zcodeDiagnosticMuxDelivery?.(
              this, item.nativeArrivalMs, item.nativeWasBackground, document.hidden === true);
          } catch (_) {} // Diagnostics must not break delivery or acknowledgement.
        } else if (item.t === 'close' || item.t === 'fail') {
          try {
            window.__zcodeDiagnosticMuxDelivery?.(
              this, item.nativeTerminalMs, item.nativeWasBackground, document.hidden === true, true);
          } catch (_) {}
          this.finish(item);
        }
        if (this.offset - first >= framesPerSlice || performance.now() - started >= sliceBudgetMs) break;
      }
      if (this.readyState === 3 || this.batch === null) return;
      if (this.offset < this.batch.length) {
        this.drainTimer = scheduleSlice(() => this.drain());
        return;
      }
      const delivered = this.batch.length > 0;
      const liveData = delivered && this.batch.some(item => item.t === 'message');
      this.idle = delivered ? 0 : Math.min(this.idle + 1, 4);
      this.ack = Math.max(this.sequence, this.ack);
      this.batch = null;
      this.offset = 0;
      // Pull the next live batch without the idle delay, including on resume.
      if (this.readable || (taskChannel && (liveData || (document.hidden && delivered)))) {
        this.readable = false;
        this.poll();
        return;
      }
      this.timer = setTimeout(() => this.poll(), document.hidden
        ? 250 + this.idle * 125
        : 40 + this.idle * 45);
    }
  }
  window.__zcodeIsNativeMux = value => value instanceof Socket;
  for (const [name, value] of [['CONNECTING', 0], ['OPEN', 1], ['CLOSING', 2], ['CLOSED', 3]]) {
    Object.defineProperty(Socket.prototype, name, { value });
  }
  bridge.onmessage = function (event) {
    try {
      const msg = JSON.parse(event.data);
      const socket = connections.get(msg.id);
      if (msg.fatal) socket?.finish({t: 'fail', reason: 'native_bridge_failure'});
      else if (msg.readable) socket?.signalReadable();
      else socket?.accept(msg);
    } catch (_) {}
  };
  let wakeTimer = null;
  const wake = () => {
    if (wakeTimer !== null) return;
    wakeTimer = setTimeout(() => {
      wakeTimer = null;
      for (const socket of connections.values()) socket.wake();
    }, 0);
  };
  window.__zcodeResumeRemoteMux = wake;
  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) wake();
  });
  window.addEventListener('pagehide', function (event) {
    if (event.persisted) return;
    clearTimeout(wakeTimer);
    wakeTimer = null;
    for (const socket of connections.values()) {
      socket.cancelDelivery();
      socket.readyState = 3;
      command(socket.id, 'discard');
    }
    connections.clear();
  });
  window.WebSocket = new Proxy(Native, {
    construct(target, args, receiver) {
      let url;
      try { url = new URL(args[0], location.href); } catch (_) {
        return Reflect.construct(target, args, receiver);
      }
      const http = new URL(url);
      if (url.protocol === 'ws:') http.protocol = 'http:';
      if (url.protocol === 'wss:') http.protocol = 'https:';
      const defaultProtocol = args[1] === undefined ||
        (Array.isArray(args[1]) && args[1].length === 0);
      if (fallback || !defaultProtocol || http.origin !== location.origin ||
          url.username || url.password || url.hash ||
          !['ws:', 'wss:', 'http:', 'https:'].includes(url.protocol) ||
          http.pathname !== '/api/remote.mux') {
        return Reflect.construct(target, args, receiver);
      }
      url.protocol = http.protocol === 'https:' ? 'wss:' : 'ws:';
      return new Socket(url.href, http.href);
    },
  });
})();
''';
