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
  }

  Future<void> _handle(
    String raw,
    Future<void> Function(WebMessage) sendReply,
  ) async {
    if (_disposed) return;
    String? id;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      id = map['id'] as String;
      final op = map['op'] as String;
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
      });
      if (op == 'poll' && !_disposed) {
        await sendReply(
          WebMessage(data: jsonEncode({'id': id, 'events': result})),
        );
      }
    } catch (_) {
      if (id != null && !_disposed) {
        try {
          await sendReply(
            WebMessage(
              data: jsonEncode({
                'id': id,
                'events': [
                  {'t': 'fail'},
                ],
              }),
            ),
          );
        } catch (_) {}
      }
    }
  }

  void dispose() {
    _disposed = true;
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
      this.inflight = false;
      this.idle = 0;
      this.timer = null;
      this.drainTimer = null;
      this.batch = null;
      this.offset = 0;
      connections.set(this.id, this);
      command(this.id, 'open', { url: httpUrl });
      this.poll();
    }
    poll() {
      if (this.readyState === 3 || this.inflight || this.batch !== null) return;
      clearTimeout(this.timer);
      this.timer = null;
      this.inflight = true;
      command(this.id, 'poll');
    }
    emit(event) {
      this.dispatchEvent(event);
      const handler = this['on' + event.type];
      if (typeof handler === 'function') handler.call(this, event);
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
      clearTimeout(this.drainTimer);
      this.timer = this.drainTimer = null;
      this.batch = null;
      this.offset = 0;
      this.inflight = false;
    }
    accept(events) {
      if (!this.inflight || this.readyState === 3) return;
      this.inflight = false;
      this.batch = events;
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
        } else if (item.t === 'close' || item.t === 'fail') {
          this.finish(item);
        }
        if (this.offset - first >= framesPerSlice || performance.now() - started >= sliceBudgetMs) break;
      }
      if (this.readyState === 3 || this.batch === null) return;
      if (this.offset < this.batch.length) {
        // A timer yields without relying on requestAnimationFrame, which may
        // not run in a hidden WebView. Android can still suspend the renderer.
        this.drainTimer = setTimeout(() => this.drain(), 0);
        return;
      }
      this.idle = this.batch.length ? 0 : Math.min(this.idle + 1, 4);
      this.batch = null;
      this.offset = 0;
      this.timer = setTimeout(() => this.poll(), document.hidden
        ? 250 + this.idle * 125
        : 40 + this.idle * 45);
    }
  }
  for (const [name, value] of [['CONNECTING', 0], ['OPEN', 1], ['CLOSING', 2], ['CLOSED', 3]]) {
    Object.defineProperty(Socket.prototype, name, { value });
  }
  bridge.onmessage = function (event) {
    try {
      const msg = JSON.parse(event.data);
      if (Array.isArray(msg.events)) connections.get(msg.id)?.accept(msg.events);
    } catch (_) {}
  };
  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) for (const socket of connections.values()) socket.poll();
  });
  window.addEventListener('pagehide', function (event) {
    if (event.persisted) return;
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
