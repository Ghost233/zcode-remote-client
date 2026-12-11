import 'package:flutter/foundation.dart' show ValueListenable;

import 'package:flutter/material.dart';

import 'load_diagnostics.dart';

class DiagnosticSnapshot {
  const DiagnosticSnapshot({
    this.attached = false,
    this.waiting = const [],
    this.recent = const [],
    this.connection = const [],
  });
  final bool attached;
  final List<LoadDiagnosticRecord> waiting;
  final List<LoadDiagnosticRecord> recent;
  final List<LoadDiagnosticRecord> connection;
}

/// Keep a fixed child position so toggling diagnostics resizes rather than
/// re-creating the native WebView.
class DiagnosticViewport extends StatelessWidget {
  const DiagnosticViewport({super.key, this.toolbar, required this.child});

  final Widget? toolbar;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      toolbar ?? const SizedBox.shrink(),
      Expanded(child: child),
    ],
  );
}

class DiagnosticToolbar extends StatelessWidget {
  const DiagnosticToolbar({
    super.key,
    required this.progress,
    required this.snapshot,
    required this.onTap,
  });
  final double progress;
  final ValueListenable<DiagnosticSnapshot> snapshot;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => SafeArea(
    bottom: false,
    child: Material(
      color: Theme.of(context).colorScheme.surface,
      child: ValueListenableBuilder(
        valueListenable: snapshot,
        builder: (context, state, _) {
          final waiting = state.waiting.firstOrNull;
          return InkWell(
            onTap: onTap,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (progress < 1 || waiting != null)
                  LinearProgressIndicator(
                    minHeight: 2,
                    value: progress < 1 ? progress : null,
                  ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Text(
                    waiting != null
                        ? '加载诊断 · ${waiting.name} 等待 ${waiting.elapsed}'
                        : state.attached
                        ? '加载诊断 · ${state.recent.length} 条记录'
                        : '加载诊断 · 正在连接当前网页',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          );
        },
      ),
    ),
  );
}

class DiagnosticDetail extends StatelessWidget {
  const DiagnosticDetail({super.key, required this.snapshot});
  final ValueListenable<DiagnosticSnapshot> snapshot;

  @override
  Widget build(BuildContext context) => SafeArea(
    child: ValueListenableBuilder(
      valueListenable: snapshot,
      builder: (context, state, _) => ListView(
        shrinkWrap: true,
        padding: const EdgeInsets.all(16),
        children: [
          const Text('加载诊断 · 本页最近记录'),
          const Text('开启前的请求可能漏记。要诊断冷启动，可保持开关开启后重新打开网页。'),
          const Text('只显示可识别的请求。首帧已到不代表历史已渲染。'),
          if (state.connection.isNotEmpty) ...[
            const ListTile(title: Text('连接时间线（最新在上）')),
            for (final r in state.connection)
              ListTile(
                dense: true,
                title: Text(
                  r.muxEpoch == null
                      ? '${r.name} · ${r.stage}'
                      : '${r.name} #${r.muxEpoch} · ${r.stage}',
                ),
                subtitle: r.muxDeliveryMs == null
                    ? null
                    : Text('原生事件到交给网页：${r.muxDeliveryMs} ms'),
                trailing: Text(r.elapsed),
              ),
          ],
          if (state.waiting.isEmpty && state.recent.isEmpty)
            ListTile(title: Text(state.attached ? '暂无可识别请求' : '正在连接当前网页…')),
          for (final r in [...state.waiting, ...state.recent])
            ListTile(
              dense: true,
              title: Text(r.name),
              subtitle: Text([r.stage, ...r.sizeDetails].join('\n')),
              trailing: Text(r.elapsed),
            ),
        ],
      ),
    ),
  );
}
