import 'dart:async' show Timer, unawaited;
import 'dart:convert' show jsonDecode;
import 'dart:collection' show UnmodifiableListView;
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kDebugMode, listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/remote_device.dart';
import '../services/device_store.dart';
import '../services/keep_alive.dart';
import 'android_remote_mux.dart';
import 'browser_session.dart';
import 'glass.dart';
import 'load_diagnostics.dart';
import 'load_diagnostics_panel.dart';
import 'web_scripts.dart';

/// 桌面模式使用的桌面版 Chrome UA（Windows）。
const kDesktopUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/// 桌面模式视口脚本：把 viewport 钉在桌面宽度（1280），移动端响应式
/// 站点因此按桌面布局渲染——光换 UA 对按视口宽度适配的页面没有可见
/// 效果。SPA 若重建/改写 viewport 标签，会被 MutationObserver 再次覆盖。
/// 桌面端 WebView 本身忽略 viewport meta，注入后无副作用。
const String kDesktopViewportScript = '''
(function() {
  function apply() {
    try {
      var m = document.querySelector('meta[name="viewport"]');
      if (!m) {
        m = document.createElement('meta');
        m.setAttribute('name', 'viewport');
        (document.head || document.documentElement).appendChild(m);
      }
      if ((m.getAttribute('content') || '').indexOf('width=1280') < 0) {
        m.setAttribute('content', 'width=1280');
      }
    } catch (e) {}
  }
  var mo = new MutationObserver(function() {
    apply();
    hookMeta();
  });
  function hookMeta() {
    try {
      var m = document.head && document.head.querySelector('meta[name="viewport"]');
      if (m) mo.observe(m, { attributes: true, attributeFilter: ['content'] });
    } catch (e) {}
  }
  function hook() {
    if (!document.head) { setTimeout(hook, 20); return; }
    apply();
    try { mo.observe(document.head, { childList: true }); } catch (e) {}
    hookMeta();
  }
  hook();
})();
''';

/// 输入法组合态回车保护（v1.3.9 修订版）。
///
/// 中文等输入法组词过程中按回车：Chromium（Edge/Chrome）给页面的
/// keydown 是 keyCode=229 且会消费掉提交组合的那次回车，页面收不到；
/// 而 WKWebView（本 app 的 macOS/iOS 内核）有两个反常（WebKit
/// Bug 165004）：一是会派发 keyCode=13 的正常回车，二是事件顺序
/// 颠倒——compositionend 先行，提交组合的那次 keydown 随后才到，
/// 且 isComposing=false，像个完全"干净"的回车。页面按 Chromium
/// 惯例写的防御（只认 229/isComposing）因此全部失效——组词途中
/// 一按回车整句被"发送"出去。
///
/// 处理：文档开始即在 window 捕获阶段拦截组合态的 Enter（keydown/
/// keypress/keyup），不让页面监听器收到。判定"组合态"用三组条件：
/// e.isComposing / keyCode 229 / 组合进行中标志；再加双向 30ms 时间窗
/// （真机抓包证实 WebKit bug 165004 乱序：提交回车 keydown 的
/// timeStamp 反而早于 compositionend，窗口必须取绝对值），真实时钟
/// 兜底。不 preventDefault——组合的提交由输入法在原生层完成（macOS
/// 拼音：回车落选上屏原始字母），行为与 Edge 对齐。候选窗内按回车
/// 选词不会到达页面，不受影响。
const String kImeEnterGuardScript = '''
(function() {
  if (window.__zcodeImeGuard) return;
  window.__zcodeImeGuard = true;
  var composing = false;
  var endedTs = -1;   // compositionend 的事件 timeStamp
  var endedWall = -1; // 处理 compositionend 时的真实时钟
  window.addEventListener('compositionstart', function() {
    composing = true;
  }, true);
  window.addEventListener('compositionend', function(e) {
    composing = false;
    endedTs = e.timeStamp;
    endedWall = Date.now();
  }, true);
  function guard(e) {
    if (e.key !== 'Enter' && e.keyCode !== 13) return;
    // 标准信号：组合态 / keyCode 229。
    // 真机抓包（macOS WKWebView + 拼音）证实：提交回车的 keydown 在
    // compositionend 之后才派发，但其 timeStamp 反而更早（WebKit
    // bug 165004 的乱序特征）。所以窗口必须「双向」且用真实时钟兜底；
    // 30ms 足够覆盖乱序偏差，又远小于正常「空格上屏→回车发送」的
    // 两次按键间隔，不会误拦真正的发送。
    var invTs = endedTs >= 0 && Math.abs(e.timeStamp - endedTs) <= 30;
    var invWall = endedWall >= 0 && Date.now() - endedWall <= 30;
    if (e.isComposing || e.keyCode === 229 || composing || invTs || invWall) {
      e.stopImmediatePropagation();
      e.stopPropagation();
    }
  }
  window.addEventListener('keydown', guard, true);
  window.addEventListener('keypress', guard, true);
  window.addEventListener('keyup', guard, true);
})();
''';

/// Enter 重映射——裸 Enter 换行（不再发送），桌面 Cmd/Ctrl+Enter
/// 发送。全平台注入。
///
/// 核心思路：**不 preventDefault、不手动插内容**。回车键在
/// contenteditable 里的原生默认行为本来就是插入新段落/换行；页面
/// 之所以发送，是它自己的 keydown 监听 preventDefault 掉了默认行为。
/// 我们在 window 捕获阶段（注入早于页面脚本，先注册先执行）把事件
/// 止住传播——页面收不到、不会发送也不会 preventDefault——默认行为
/// 自然发生，Lexical 按它自己的正常管线插入段落，React 状态零风险。
/// （v1.4.9 曾用 execCommand 手动插换行，与 Lexical/React 状态同步
/// 冲突导致整行文本消失，废弃。）
///
/// 监听必须挂 **window** 捕获：挂在 document 上的话，页面若把回车
/// 监听也挂 window 捕获，它会先于 document 执行、直接发送（v1.4.7
/// 拦不住的原因）。stopImmediatePropagation 压住后注册的同层监听。
///
/// 输入法安全：229 / isComposing 的组合态回车一律放行（与
/// kImeEnterGuardScript 叠加无冲突）。移动端兜底：软键盘没有组合键，
/// 换行后只能靠页面发送按钮发送——找不到按钮时不拦截回车，
/// 保持原生「回车即发送」，保证消息永远发得出去。
const String kEnterRemapScript = '''
(function() {
  if (window.__zcodeEnterRemap) return;
  window.__zcodeEnterRemap = true;
  var MAC = navigator.platform.toUpperCase().indexOf('MAC') >= 0;
  var MOBILE = /Android|iPhone|iPad|iPod/i.test(navigator.userAgent);
  // 重放合成 Enter（发送兜底）时置 true，让自己的监听放行这一次
  var passthrough = false;
  function findSendButton(ed) {
    var scope = ed;
    for (var i = 0; i < 4 && scope; i++) {
      var btns = scope.querySelectorAll('button, [role="button"]');
      for (var j = 0; j < btns.length; j++) {
        var b = btns[j];
        var txt = ((b.textContent || '') + ' ' +
          (b.getAttribute('aria-label') || '')).trim();
        if (/发送|send/i.test(txt)) return b;
      }
      scope = scope.parentElement;
    }
    return null;
  }
  // 组合窗口跟踪：Lexical 的组合状态机靠 keydown 收尾（WebKit 的
  // 'ending' 相位），组合期间/刚结束的回车被止住传播会让它收不了尾，
  // MutationObserver 回同步时误删文本（lexical #8179/#8697 一族）。
  // 所以组合活跃或结束后 100ms 内的回车一律完全不碰（由回车防护
  // 脚本负责拦页面的发送），这里只处理明确的「组合窗口外」回车。
  var composing = false;
  var endedWall = -1;
  window.addEventListener('compositionstart', function() {
    composing = true;
  }, true);
  window.addEventListener('compositionend', function() {
    composing = false;
    endedWall = Date.now();
  }, true);
  window.addEventListener('keydown', function(e) {
    if (e.key !== 'Enter') return;
    if (passthrough) return;
    // 输入法组合态回车放行（提交候选的原生行为）
    if (e.isComposing || e.keyCode === 229) return;
    if (composing || (endedWall >= 0 && Date.now() - endedWall < 100)) return;
    var ed = e.target && e.target.closest
      ? e.target.closest('[contenteditable="true"]') : null;
    if (!ed) return;
    if (MAC ? e.metaKey : e.ctrlKey) {
      // 发送：拦掉默认（避免多发一个换行），优先点页面按钮，
      // 没有就重放干净 Enter 交给页面自己的发送逻辑
      e.preventDefault();
      e.stopImmediatePropagation();
      var b = findSendButton(ed);
      if (b) {
        b.click();
      } else {
        passthrough = true;
        try {
          ed.dispatchEvent(new KeyboardEvent('keydown',
            {key: 'Enter', code: 'Enter', keyCode: 13, which: 13,
             bubbles: true, cancelable: true}));
        } finally {
          passthrough = false;
        }
      }
      return;
    }
    // 其他修饰键组合（如 Alt+Enter）不碰
    if (e.ctrlKey || e.metaKey || e.altKey) return;
    // 移动端找不到发送按钮就不拦：保持原生回车发送，保证能发出去
    if (MOBILE && !findSendButton(ed)) return;
    // 裸 Enter / Shift+Enter → 换行：只止传播，不碰默认行为。
    // 页面收不到（不发送、不 preventDefault），浏览器原生插入换行。
    e.stopImmediatePropagation();
    e.stopPropagation();
  }, true);
  // 注意：**不监听 beforeinput**。Lexical 正是靠编辑器上的 beforeinput
  // 同步内部状态——输入法「整理文本」、语音转写等插入换行时不走
  // keydown、直接产生 beforeinput，若在这里止住传播，Lexical 收不到，
  // DOM 与状态失同步，React 重新协调时会把整行文本吞掉（与 v1.4.9
  // execCommand 吞文本同族）。因此本脚本唯一的干预点就是上面那个
  // 「干净回车」的 keydown，其余一切输入事件（含输入法的所有文本/
  // 换行操作）全部放行，交给编辑器自己的管线。
})();
''';

/// iOS 保留既有的页面可见性守卫。Android 使用 WebView 原生生命周期，
/// 否则切回时网页收不到可见性变化，无法按自身逻辑重新检查连接。
/// ZCode 不合成事件、不主动重载页面；已回收的渲染器仍由宿主按需重建。
const String kVisibilityGuardScript = '''
(function() {
  if (window.__zcodeVisGuard) return;
  window.__zcodeVisGuard = true;
  // 状态钉死：任何时刻查询都是「前台可见」。
  try {
    var d = Document.prototype;
    Object.defineProperty(d, 'hidden', {
      configurable: true,
      get: function() { return false; }
    });
    Object.defineProperty(d, 'visibilityState', {
      configurable: true,
      get: function() { return 'visible'; }
    });
    d.hasFocus = function() { return true; };
  } catch (e) {}
  function shouldBlock(t, target) {
    if (t === 'visibilitychange' || t === 'webkitvisibilitychange' ||
        t === 'mozvisibilitychange' || t === 'msvisibilitychange') {
      return true;
    }
    // freeze/resume 只在 document 上派发，限定目标避免误吞页面
    // 自定义的同名事件。
    if ((t === 'freeze' || t === 'resume') && target === document) {
      return true;
    }
    return false;
  }
  // 可见性事件监听一律拦截：页面收不到 hidden/visible 切换。
  var add = EventTarget.prototype.addEventListener;
  var rem = EventTarget.prototype.removeEventListener;
  EventTarget.prototype.addEventListener = function(type, listener, options) {
    if (shouldBlock(type, this)) return;
    return add.call(this, type, listener, options);
  };
  EventTarget.prototype.removeEventListener = function(type, listener, options) {
    if (shouldBlock(type, this)) return;
    return rem.call(this, type, listener, options);
  };
  // document.onvisibilitychange 赋值通道也吞掉（绕过 addEventListener）。
  try {
    Object.defineProperty(Document.prototype, 'onvisibilitychange', {
      configurable: true,
      get: function() { return null; },
      set: function() {}
    });
  } catch (e) {}
})();
''';

/// 读取页面实际背景色（body 透明时沿第一个子元素向下找第一个不透明
/// 背景的容器）。宿主用它把 Android SafeArea 露出的区域刷成与页面
/// 同色，避免露出 Flutter 默认背景造成色带。
const String kPageBackgroundScript = '''
(function() {
  function opaque(c) {
    return c && c !== 'transparent' && c !== 'rgba(0, 0, 0, 0)';
  }
  var el = document.body;
  while (el) {
    var c = getComputedStyle(el).backgroundColor;
    if (opaque(c)) return c;
    el = el.firstElementChild;
  }
  return null;
})();
''';

/// 把 CSS 颜色串（rgb()/rgba()）解析成 Flutter Color，失败返回 null。
Color? parseCssColor(String css) {
  final m = RegExp(
    r'rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*(?:,\s*([\d.]+)\s*)?\)',
  ).firstMatch(css);
  if (m == null) return null;
  return Color.fromARGB(
    ((double.tryParse(m.group(4) ?? '1') ?? 1) * 255).round().clamp(0, 255),
    int.parse(m.group(1)!).clamp(0, 255),
    int.parse(m.group(2)!).clamp(0, 255),
    int.parse(m.group(3)!).clamp(0, 255),
  );
}

/// Android：把 WebView 原生（双指）缩放复位到 100%。
///
/// 双指缩放由 WebView 原生处理，与「字体缩放」（textZoom）互相独立，
/// 两者复位入口也分开：工具栏平移开关下方有专门的双指复位按钮，
/// +/- 组中间的百分比只复位字体缩放；切换会话时则两者一起复位。
/// zoomBy 是相对倍率：当前 scale 的倒数即复位。
/// 其他平台没有可编程复位的原生缩放，直接跳过。
Future<void> resetNativeZoom(InAppWebViewController? c) async {
  if (c == null || !Platform.isAndroid) return;
  final scale = await c.getZoomScale();
  if (scale == null || (scale - 1.0).abs() < 0.001) return;
  await c.zoomBy(zoomFactor: (1.0 / scale).clamp(0.02, 100.0));
}

/// 单个设备对应的完整功能浏览器视图。
///
/// 覆盖能力：前进/后退/刷新、加载进度、JS 弹窗（alert/confirm/prompt）、
/// window.open 新窗口、自定义长按/右键菜单（复制/分享/外部打开）、
/// 下载、文件上传、权限请求、非 http 链接外抛、下拉刷新、错误重载页。
class BrowserView extends StatefulWidget {
  const BrowserView({
    super.key,
    required this.device,
    required this.pageZoom,
    required this.pageBackground,
    required this.onControllerReady,
    required this.onTitleChanged,
    required this.onReplaceAddress,
    required this.onRenderProcessGone,
  });

  final RemoteDevice device;

  /// 页面缩放（1.0 = 100%）：浏览器 Ctrl +/- 式整页缩放，布局会重排。
  final ValueNotifier<double> pageZoom;

  /// 页面实际背景色（加载后从网页读取）：宿主用它把 Android SafeArea
  /// 露出的区域刷成与页面同色，并据此定状态栏图标亮暗。
  final ValueNotifier<Color> pageBackground;

  final void Function(InAppWebViewController controller) onControllerReady;
  final void Function(String title) onTitleChanged;

  /// 加载失败时用户点了"替换地址"。
  final VoidCallback onReplaceAddress;

  /// 渲染进程死亡（崩溃/被系统回收）：WebView 已死不会自己复活，
  /// 由宿主决定立即重建会话（前台可见）还是挂起页签（后台，回前台
  /// 或点击页签时再重建），见 home_page 的 _onRendererProcessGone。
  final VoidCallback onRenderProcessGone;

  @override
  State<BrowserView> createState() => BrowserViewState();
}

class BrowserViewState extends State<BrowserView>
    with WidgetsBindingObserver, AutomaticKeepAliveClientMixin
    implements BrowserSession {
  InAppWebViewController? _controller;
  PullToRefreshController? _pullToRefresh;
  InAppWebViewHitTestResult? _lastHitTest;
  double _progress = 0;
  late bool _diagnosticsEnabled;
  bool _diagnosticScriptRegistered = false;
  Future<void> _diagnosticSync = Future.value();
  static const _diagnosticGroup = 'zcode-load-diagnostics';
  static final _diagnosticScript = UserScript(
    groupName: _diagnosticGroup,
    source: loadDiagnosticsScript,
    injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
    forMainFrameOnly: true,
  );
  final _diagnosticSnapshot = ValueNotifier(const DiagnosticSnapshot());
  Timer? _diagnosticTimer;
  bool _diagnosticPolling = false;
  int _diagnosticEpoch = 0;
  void _onDiagnosticSettingsChanged() {
    if (_diagnosticsEnabled == _store.loadDiagnosticsEnabled) return;
    _diagnosticsEnabled = _store.loadDiagnosticsEnabled;
    _diagnosticEpoch++;
    _diagnosticSnapshot.value = const DiagnosticSnapshot();
    _syncDiagnostics();
  }

  void _syncDiagnostics() {
    final controller = _controller;
    if (controller == null) return;
    _diagnosticTimer?.cancel();
    if (_diagnosticsEnabled) {
      _diagnosticTimer = Timer.periodic(
        const Duration(milliseconds: 650),
        (_) => unawaited(_pollDiagnostics()),
      );
    }
    // Serialize register/unregister during rapid toggles; do not reload or
    // replace the selected WebView and its live session.
    _diagnosticSync = _diagnosticSync.then((_) async {
      if (!mounted || controller != _controller) return;
      final enabled = _diagnosticsEnabled;
      try {
        if (enabled && !_diagnosticScriptRegistered) {
          await controller.addUserScript(userScript: _diagnosticScript);
          _diagnosticScriptRegistered = true;
        } else if (!enabled && _diagnosticScriptRegistered) {
          await controller.removeUserScriptsByGroupName(
            groupName: _diagnosticGroup,
          );
          _diagnosticScriptRegistered = false;
        }
      } catch (_) {
        // Some WebView versions only support injection in the current page.
      }
      if (!mounted ||
          controller != _controller ||
          enabled != _diagnosticsEnabled) {
        return;
      }
      try {
        await controller.evaluateJavascript(
          source: enabled
              ? loadDiagnosticsScript
              : 'window.__zcodeLoadDiagnosticsSetEnabled?.(false)',
        );
      } catch (_) {
        // The page may be navigating; onLoadStop retries on the new document.
      }
      if (enabled) await _pollDiagnostics();
    });
  }

  Future<void> _pollDiagnostics() async {
    if (_diagnosticPolling || !_store.loadDiagnosticsEnabled) return;
    final controller = _controller;
    if (controller == null) return;
    final epoch = _diagnosticEpoch;
    _diagnosticPolling = true;
    try {
      final raw = await controller.evaluateJavascript(
        source: 'JSON.stringify(window.__zcodeLoadDiagnostics?.() ?? null)',
      );
      if (!mounted ||
          epoch != _diagnosticEpoch ||
          !_store.loadDiagnosticsEnabled ||
          raw is! String ||
          raw.length > 24000) {
        return;
      }
      final value = jsonDecode(raw);
      if (value is! Map) return;
      List<LoadDiagnosticRecord> records(Object? list) => list is List
          ? list
                .take(64)
                .map(LoadDiagnosticRecord.parse)
                .whereType<LoadDiagnosticRecord>()
                .toList()
          : [];
      final waiting = records(value['pending'])
        ..sort((a, b) => b.duration.compareTo(a.duration));
      final recent = records(value['recent']).reversed.toList();
      final connection = records(value['connection']).reversed.toList();
      final previous = _diagnosticSnapshot.value;
      if (previous.attached &&
          waiting.isEmpty &&
          previous.waiting.isEmpty &&
          listEquals(recent, previous.recent) &&
          listEquals(connection, previous.connection)) {
        return;
      }
      _diagnosticSnapshot.value = DiagnosticSnapshot(
        attached: true,
        waiting: waiting,
        recent: recent,
        connection: connection,
      );
    } catch (_) {
      // Platform views can briefly be inaccessible during navigation.
    } finally {
      _diagnosticPolling = false;
    }
  }

  void _showDiagnostics() {
    showModalBottomSheet<void>(
      context: context,
      builder: (context) => DiagnosticDetail(snapshot: _diagnosticSnapshot),
    );
  }

  WebResourceError? _mainFrameError;

  /// initState 里 read 一次（dispose 时 context 已不可用，靠它摘监听）。
  late final DeviceStore _store;

  /// WebView 设置快照：initialSettings 的唯一权威来源。
  ///
  /// 运行期改设置（缩放、双指开关）都改这份再整体下发，不做
  /// getSettings→改→setSettings 往返——那条链路任何一环静默失败
  /// 的表现就是「点了没反应」（v1.3.6 Android 字体缩放实测如此，
  /// 且失败完全不可见）。自持快照后每次下发都带全量已知状态，
  /// 缩放值还随 WebView 创建即生效（保存的比例重启即恢复）。
  /// 桌面模式切换由外部换 GlobalKey 重建会话，快照随之重建，
  /// UA / contentMode 取的是创建时的快照值，语义不变。
  InAppWebViewSettings? _liveSettings;

  InAppWebViewSettings _settingsSnapshot(bool desktopMode) =>
      _liveSettings ??= InAppWebViewSettings(
        javaScriptEnabled: true,
        useShouldOverrideUrlLoading: true,
        useOnDownloadStart: true,
        supportMultipleWindows: true,
        javaScriptCanOpenWindowsAutomatically: true,
        mediaPlaybackRequiresUserGesture: false,
        allowsInlineMediaPlayback: true,
        // iOS 侧滑前进/后退
        allowsBackForwardNavigationGestures: true,
        isFraudulentWebsiteWarningEnabled: false,
        disableContextMenu: false,
        // 桌面模式三项配合，等效浏览器"桌面版网站"开关：
        // 1) 桌面 Chrome UA；2) iOS 原生 preferredContentMode（Safari
        //    "请求桌面网站"的实现）；3) 注入脚本把 viewport 钉在 1280
        //    宽（移动端按桌面宽度渲染，桌面端忽略 viewport 无副作用）。
        userAgent: desktopMode ? kDesktopUserAgent : null,
        preferredContentMode: desktopMode
            ? UserPreferredContentMode.DESKTOP
            : UserPreferredContentMode.RECOMMENDED,
        // 缩放随创建生效：iOS/macOS 用原生 pageZoom，Android 用系统级
        // 字体缩放 textZoom（两者互不相干，各平台实现只认自己的键）。
        pageZoom: widget.pageZoom.value,
        textZoom: (widget.pageZoom.value * 100).round(),
        // Android 在首个请求前一次性应用缩放设置，不再启动后回写快照。
        supportZoom: Platform.isAndroid ? pinchZoom.value : null,
        builtInZoomControls: Platform.isAndroid ? pinchZoom.value : null,
        displayZoomControls: Platform.isAndroid ? false : null,
        // iOS 安全区：交给 WKWebView 原生自动内缩（Safari 同款行为），
        // 滚动内容避开刘海/灵动岛/Home Indicator，背景仍铺满全屏。
        // 插件默认 NEVER 是旧方案失效的根源之一。
        contentInsetAdjustmentBehavior:
            ScrollViewContentInsetAdjustmentBehavior.AUTOMATIC,
        automaticallyAdjustsScrollIndicatorInsets: true,
        // Safari Web Inspector 仅 debug 构建开放（设置页「网页内存诊断」
        // 的配套深查通道，Safari 开发菜单直连本机 WebView）；release
        // 保持关闭，不暴露可被页面触发的调试通道。
        isInspectable: kDebugMode,
      );

  /// 平移（抓手）模式开关，工具栏读取/切换。
  @override
  final ValueNotifier<bool> panMode = ValueNotifier(false);

  /// 双指缩放开关（Android 触屏双指；macOS 触摸板捏合已否决——WKWebView
  /// 只有整页缩放，没有字体缩放，按钮置灰）。默认关，持久化。
  @override
  final ValueNotifier<bool> pinchZoom = ValueNotifier(false);

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid) WidgetsBinding.instance.addObserver(this);
    _store = context.read<DeviceStore>();
    _diagnosticsEnabled = _store.loadDiagnosticsEnabled;
    _store.addListener(_onDiagnosticSettingsChanged);
    widget.pageZoom.addListener(_applyPageZoom);
    if (Platform.isAndroid) {
      pinchZoom.value = _store.pinchZoomEnabled;
    }
    // 下拉刷新控制器只有移动端有实现，桌面端构造会抛 UnimplementedError。
    if (Platform.isIOS || Platform.isAndroid) {
      _pullToRefresh = PullToRefreshController(
        settings: PullToRefreshSettings(
          color: const Color(0xFF5B5CE2),
          backgroundColor: Colors.transparent,
        ),
        onRefresh: () async {
          final c = _controller;
          if (c != null) await c.reload();
        },
      );
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final mux = _remoteMux;
    final controller = _controller;
    if (mux != null && controller != null) unawaited(mux.resume(controller));
  }

  @override
  void dispose() {
    if (Platform.isAndroid) WidgetsBinding.instance.removeObserver(this);
    _remoteMux?.dispose();
    _store.removeListener(_onDiagnosticSettingsChanged);
    _diagnosticTimer?.cancel();
    _diagnosticSnapshot.dispose();
    widget.pageZoom.removeListener(_applyPageZoom);
    panMode.dispose();
    pinchZoom.dispose();
    super.dispose();
  }

  /// 开关平移模式：注入/移除页面内的拖拽层，拖动即滚动页面，
  /// 用于放大后把视野挪到关注的位置。桌面用鼠标拖，移动端用单指拖。
  /// 开启期间停用下拉刷新——它是 WebView 容器自己的滚动行为，
  /// 会和拖拽层抢手势（顶部下拉时触发刷新而不是平移）。
  @override
  Future<void> setPanMode(bool enabled) async {
    panMode.value = enabled;
    await _pullToRefresh?.setEnabled(!enabled);
    final c = _controller;
    if (c == null) return;
    if (enabled) {
      await _injectPanLayer(c);
    } else {
      await c.evaluateJavascript(source: kPanCleanupScript);
    }
  }

  /// 开关双指缩放（仅 Android：触屏双指），持久化选择。
  @override
  Future<void> setPinchZoom(bool enabled) async {
    pinchZoom.value = enabled;
    context.read<DeviceStore>().setPinchZoomEnabled(enabled);
    final c = _controller;
    if (c == null || !Platform.isAndroid) return;
    await _applyPinchSettings(c, enabled);
  }

  /// Android：双指缩放 = WebView 缩放设置（supportZoom + 内建缩放控件，
  /// 不显示系统缩放按钮）。运行时切换即时生效；插件默认是开，开关
  /// 默认关，初始值由 WebView 创建时的设置快照一次性应用。
  Future<void> _applyPinchSettings(
    InAppWebViewController c,
    bool enabled,
  ) async {
    final s = _liveSettings;
    if (s == null) return;
    s.supportZoom = enabled;
    s.builtInZoomControls = enabled;
    s.displayZoomControls = false;
    try {
      await c.setSettings(settings: s);
    } catch (e) {
      _toast('双指缩放开关失败：$e');
    }
  }

  Future<void> _injectPanLayer(InAppWebViewController c) {
    return c.evaluateJavascript(source: kPanLayerScript);
  }

  /// 页面缩放（布局重排，等效浏览器 Ctrl +/-）。各平台实现分离：
  ///
  /// - Android：系统级文字缩放 textZoom——只放大字体、按新字号重排布局，
  ///   不改布局视口，fixed 输入框不会被挤出屏幕（v1.1.10 的 body CSS
  ///   zoom 会挤飞输入框；zoomBy 原生缩放是「双指缩放那种」整幅画面
  ///   放大，与字体缩放是两套东西，复位按钮也各自独立）。
  /// - macOS/iOS：WKWebView 原生 pageZoom（实测 WebKit 下给根节点打 CSS
  ///   zoom 不会重排 vw/vh 和 fixed 布局，页面会错乱；Apple 官方说明
  ///   pageZoom 等价于浏览器整页缩放）。
  /// - Windows：插件未暴露 WebView2 的 ZoomFactor 设置口；桌面 Chromium
  ///   下 CSS zoom 根节点即可正确重排，保持 CSS 实现。
  ///
  /// 原生缩放值（pageZoom/textZoom）是 WebView 自身属性，跨页面加载
  /// 保留；改的是同一份设置快照再整体下发，不依赖 getSettings 往返
  /// （往返链路任何一环静默失败都会让缩放「点了没反应」且无从察觉，
  /// 失败时这里弹 toast 把问题暴露出来）。
  Future<void> _applyPageZoom() async {
    final c = _controller;
    if (c == null) return;
    final z = widget.pageZoom.value;
    final s = _liveSettings;
    try {
      if (Platform.isWindows) {
        await c.evaluateJavascript(source: kPageZoomScript(z));
      } else if (s != null) {
        if (Platform.isAndroid) {
          s.textZoom = (z * 100).round();
        } else {
          s.pageZoom = z;
        }
        await c.setSettings(settings: s);
      }
    } catch (e) {
      _toast('缩放应用失败：$e');
    }
  }

  // ---------- 会话接口：导航 ----------

  @override
  Future<bool> canGoBack() async => await _controller?.canGoBack() ?? false;

  @override
  Future<void> goBack() => _controller?.goBack() ?? Future.value();

  @override
  Future<bool> canGoForward() async =>
      await _controller?.canGoForward() ?? false;

  @override
  Future<void> goForward() => _controller?.goForward() ?? Future.value();

  @override
  Future<void> reload() async {
    setState(() => _mainFrameError = null);
    await _controller?.loadUrl(
      urlRequest: URLRequest(url: WebUri(widget.device.url)),
    );
  }

  // ---------- 页面操作（供工具栏调用） ----------

  @override
  Future<String?> currentUrl() async =>
      (await _controller?.getUrl())?.toString();

  @override
  Future<void> copyPageLink() async {
    final url = await currentUrl();
    if (url != null) {
      await Clipboard.setData(ClipboardData(text: url));
      _toast('已复制页面链接');
    }
  }

  @override
  Future<void> sharePage() async {
    final url = await currentUrl();
    if (url != null) {
      await Share.share(url);
    }
  }

  @override
  Future<void> copyAllText() async {
    final text = await _controller?.evaluateJavascript(
      source: '''
(function() {
  var sel = window.getSelection ? window.getSelection().toString() : '';
  if (sel && sel.length > 0) return sel;
  return document.body ? (document.body.innerText || '') : '';
})();
''',
    );
    if (text is String && text.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: text));
      _toast('已复制页面文本');
    } else {
      _toast('没有可复制的文本');
    }
  }

  @override
  Future<void> openExternal() async {
    final url = await currentUrl();
    if (url != null) {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 1),
        ),
      );
  }

  // ---------- 长按/右键菜单 ----------

  /// 命中结果里的链接地址：锚点/图片类命中时 extra 存的是 URL。
  String? get _hitLink {
    final extra = _lastHitTest?.extra;
    if (extra != null && extra.startsWith('http')) return extra;
    return null;
  }

  Future<void> _copySelectionOrText() async {
    final selected = await _controller?.evaluateJavascript(
      source: 'window.getSelection ? window.getSelection().toString() : ""',
    );
    final text = (selected is String && selected.isNotEmpty)
        ? selected
        : _lastHitTest?.extra;
    if (text != null && text.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: text));
      _toast('已复制');
    } else {
      _toast('没有可复制的文本');
    }
  }

  Future<void> _copyHitLink() async {
    final link = _hitLink ?? await currentUrl();
    if (link != null) {
      await Clipboard.setData(ClipboardData(text: link));
      _toast('已复制链接');
    }
  }

  Future<void> _shareHitLink() async {
    final link = _hitLink ?? await currentUrl();
    if (link != null) await Share.share(link);
  }

  Future<void> _openHitLinkExternal() async {
    final link = _hitLink ?? await currentUrl();
    if (link != null) {
      await launchUrl(Uri.parse(link), mode: LaunchMode.externalApplication);
    }
  }

  // ---------- JS 弹窗 ----------

  Future<JsAlertResponse?> _onJsAlert(
    InAppWebViewController c,
    JsAlertRequest req,
  ) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(req.message ?? ''),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('好'),
          ),
        ],
      ),
    );
    return JsAlertResponse(
      handledByClient: true,
      action: JsAlertResponseAction.CONFIRM,
    );
  }

  Future<JsConfirmResponse?> _onJsConfirm(
    InAppWebViewController c,
    JsConfirmRequest req,
  ) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(req.message ?? ''),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    return JsConfirmResponse(
      handledByClient: true,
      action: (ok ?? false)
          ? JsConfirmResponseAction.CONFIRM
          : JsConfirmResponseAction.CANCEL,
    );
  }

  Future<JsPromptResponse?> _onJsPrompt(
    InAppWebViewController c,
    JsPromptRequest req,
  ) async {
    final controller = TextEditingController(text: req.defaultValue ?? '');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(req.message ?? ''),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(border: OutlineInputBorder()),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    return JsPromptResponse(
      handledByClient: true,
      action: (ok ?? false)
          ? JsPromptResponseAction.CONFIRM
          : JsPromptResponseAction.CANCEL,
      value: controller.text,
    );
  }

  AndroidRemoteMux? _remoteMux;

  // ---------- 构建 ----------

  /// 读取页面实际背景色并上报给宿主（SafeArea 露出区域同色 + 状态栏
  /// 图标亮暗依据）。失败静默：保留上次值即可。
  Future<void> _readPageBackground(InAppWebViewController controller) async {
    try {
      final result = await controller.evaluateJavascript(
        source: kPageBackgroundScript,
      );
      if (result is String) {
        final color = parseCssColor(result);
        if (color != null) widget.pageBackground.value = color;
      }
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final store = context.watch<DeviceStore>();
    // 桌面模式是"创建时"快照：UA / 原生 contentMode / 视口脚本都只能随
    // WebView 重建生效，切换开关时由外部重建当前会话。
    final desktopMode = store.desktopMode;
    final initialDiagnosticScript = _diagnosticsEnabled;
    final endpoint = Uri.tryParse(widget.device.url);
    final nativeMux =
        Platform.isAndroid &&
        store.keepAliveEnabled &&
        endpoint != null &&
        endpoint.hasAuthority &&
        (endpoint.scheme == 'http' || endpoint.scheme == 'https');
    final content = Stack(
      children: [
        InAppWebView(
          initialUrlRequest: nativeMux
              ? null
              : URLRequest(url: WebUri(widget.device.url)),
          // 设置快照是唯一权威来源（创建时带上缩放初值；运行期改设置
          // 也改这份再下发，见 _settingsSnapshot）。
          initialSettings: _settingsSnapshot(desktopMode),
          // 组合态回车防护常驻注入；Enter 重映射（全平台，见脚本内
          // 移动端兜底逻辑）；桌面模式追加视口脚本。
          initialUserScripts: UnmodifiableListView([
            if (initialDiagnosticScript && !nativeMux) _diagnosticScript,
            UserScript(
              source: kImeEnterGuardScript,
              injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
            ),
            UserScript(
              source: kEnterRemapScript,
              injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
            ),
            if (desktopMode)
              UserScript(
                source: kDesktopViewportScript,
                injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
              ),
            // Android 透传真实可见性，避免吞掉网页自己的恢复信号。
            if (Platform.isIOS)
              UserScript(
                source: kVisibilityGuardScript,
                injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
              ),
          ]),
          pullToRefreshController: _pullToRefresh,
          contextMenu: ContextMenu(
            settings: ContextMenuSettings(
              hideDefaultSystemContextMenuItems: false,
            ),
            onCreateContextMenu: (hitTestResult) {
              _lastHitTest = hitTestResult;
            },
            menuItems: [
              ContextMenuItem(id: 1, title: '复制', action: _copySelectionOrText),
              ContextMenuItem(id: 2, title: '复制链接', action: _copyHitLink),
              ContextMenuItem(id: 3, title: '分享', action: _shareHitLink),
              ContextMenuItem(
                id: 4,
                title: '在浏览器打开',
                action: _openHitLinkExternal,
              ),
            ],
          ),
          onWebViewCreated: (controller) async {
            _controller = controller;
            _diagnosticScriptRegistered = initialDiagnosticScript && !nativeMux;
            if (nativeMux) {
              final transport = AndroidRemoteMux(endpoint.origin);
              _remoteMux = transport;
              try {
                await transport.install(controller);
              } catch (_) {
                // Unsupported engines keep using their browser transport.
              }
              if (!mounted || _controller != controller) return;
              // Observe the final socket constructor, including native mux.
              if (_diagnosticsEnabled) {
                try {
                  await controller.addUserScript(userScript: _diagnosticScript);
                  _diagnosticScriptRegistered = true;
                } catch (_) {}
              }
              if (!mounted || _controller != controller) return;
              await controller.loadUrl(
                urlRequest: URLRequest(url: WebUri(widget.device.url)),
              );
            }
            if (!mounted) return;
            if (_diagnosticsEnabled || _diagnosticScriptRegistered) {
              _syncDiagnostics();
            }
            widget.onControllerReady(controller);
            if (Platform.isAndroid) {
              // 保留后台渲染器优先级；系统仍可能节流或回收渲染器。
              BackgroundKeepAlive.pinWebViewRenderers();
            }
          },
          onLoadStart: (controller, url) {
            _diagnosticEpoch++;
            _diagnosticSnapshot.value = const DiagnosticSnapshot();
            setState(() => _mainFrameError = null);
          },
          onLoadStop: (controller, url) async {
            _pullToRefresh?.endRefreshing();
            setState(() => _progress = 1);
            _syncDiagnostics();
            // Windows 的 CSS 缩放打在文档上，新文档会丢，加载完重打。
            // 原生缩放（macOS pageZoom / Android textZoom）是 WebView
            // 自身属性，跨加载保留，不重放。
            if (Platform.isWindows) await _applyPageZoom();
            // 新文档会清掉注入的拖拽层，平移模式开着的话重新注入。
            if (panMode.value) await _injectPanLayer(controller);
            // 兜底再装一次回车防护：脚本自带幂等标志，正常路径
            // AT_DOCUMENT_START 已装上，这里只防注入时序异常。
            await controller.evaluateJavascript(source: kImeEnterGuardScript);
            await controller.evaluateJavascript(source: kEnterRemapScript);
            // iOS 守卫兜底重注；Android 不覆盖浏览器生命周期。
            if (Platform.isIOS) {
              await controller.evaluateJavascript(
                source: kVisibilityGuardScript,
              );
            }
            // 读取页面实际背景色：宿主用它把 Android SafeArea 露出的
            // 区域刷成与页面同色。SPA 可能稍后才挂内容，延迟再取一次。
            _readPageBackground(controller);
            Future.delayed(const Duration(milliseconds: 800), () {
              if (mounted) _readPageBackground(controller);
            });
          },
          onProgressChanged: (controller, progress) {
            setState(() => _progress = progress / 100);
            if (progress >= 100) _pullToRefresh?.endRefreshing();
          },
          onReceivedError: (controller, request, error) {
            _pullToRefresh?.endRefreshing();
            if (request.isForMainFrame ?? false) {
              setState(() => _mainFrameError = error);
            }
          },
          onRenderProcessGone: (controller, detail) {
            // 渲染进程被杀（内存极端紧张时钉优先级也保不住）：WebView
            // 已死不会自己复活，插件只通知不处理——交宿主重建会话，
            // 别留一块死白屏。
            widget.onRenderProcessGone();
          },
          onTitleChanged: (controller, title) {
            if (title != null) widget.onTitleChanged(title);
          },
          onJsAlert: _onJsAlert,
          onJsConfirm: _onJsConfirm,
          onJsPrompt: _onJsPrompt,
          onCreateWindow: (controller, action) async {
            // window.open / target=_blank：在当前视图加载，保持单页体验。
            final url = action.request.url;
            if (url != null) {
              await controller.loadUrl(urlRequest: URLRequest(url: url));
            }
            return true;
          },
          onDownloadStartRequest: (controller, request) async {
            // 下载交给系统浏览器/下载器处理。
            await launchUrl(request.url, mode: LaunchMode.externalApplication);
            _toast('已交给系统浏览器下载');
          },
          shouldOverrideUrlLoading: (controller, action) async {
            final uri = action.request.url;
            if (uri == null) return NavigationActionPolicy.ALLOW;
            const allowed = {
              'http',
              'https',
              'about',
              'data',
              'blob',
              'file',
              'javascript',
            };
            if (!allowed.contains(uri.scheme.toLowerCase())) {
              // mailto/tel/intent/自定义协议 → 系统处理。
              await launchUrl(uri, mode: LaunchMode.externalApplication);
              return NavigationActionPolicy.CANCEL;
            }
            return NavigationActionPolicy.ALLOW;
          },
          onPermissionRequest: (controller, request) async {
            // 专用客户端：页面请求相机/麦克风/剪贴板等权限直接授予。
            return PermissionResponse(
              resources: request.resources,
              action: PermissionResponseAction.GRANT,
            );
          },
          // 文件上传（<input type=file>）由插件在各平台原生处理。
        ),

        // 调试栏有自己的进度条；普通模式保留原细进度条。
        if (!store.loadDiagnosticsEnabled && _progress < 1)
          Align(
            alignment: Alignment.topCenter,
            child: LinearProgressIndicator(
              value: _progress,
              minHeight: 2.5,
              backgroundColor: Colors.transparent,
              valueColor: const AlwaysStoppedAnimation(Color(0xFF5B5CE2)),
            ),
          ),

        // 主框架加载失败的玻璃错误页
        if (_mainFrameError != null)
          Positioned.fill(
            child: Container(
              color: Theme.of(context).scaffoldBackgroundColor,
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: GlassContainer(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 28,
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.cloud_off_rounded,
                          size: 48,
                          color: Colors.grey,
                        ),
                        const SizedBox(height: 16),
                        Text(
                          '页面加载失败',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _mainFrameError!.description,
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          '连接地址可能已失效，可以重试或替换为新地址',
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 20),
                        Wrap(
                          spacing: 12,
                          runSpacing: 8,
                          alignment: WrapAlignment.center,
                          children: [
                            OutlinedButton.icon(
                              onPressed: reload,
                              icon: const Icon(Icons.refresh, size: 18),
                              label: const Text('重新加载'),
                            ),
                            const SizedBox(width: 12),
                            FilledButton.icon(
                              onPressed: widget.onReplaceAddress,
                              icon: const Icon(Icons.edit_note, size: 18),
                              label: const Text('替换地址'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
    return DiagnosticViewport(
      toolbar: store.loadDiagnosticsEnabled
          ? DiagnosticToolbar(
              progress: _progress,
              snapshot: _diagnosticSnapshot,
              onTap: _showDiagnostics,
            )
          : null,
      child: content,
    );
  }
}
