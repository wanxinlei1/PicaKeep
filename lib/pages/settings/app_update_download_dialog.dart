import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:picakeep/foundation/app_update.dart';

typedef UpdateDownloadTransport = Future<Map<Object?, Object?>?> Function(
    String method, Map<String, Object?>? arguments);

/// Only observes one Android system download. No app-owned download queue.
class AppUpdateDownloadDialog extends StatefulWidget {
  const AppUpdateDownloadDialog({
    required this.resolve,
    required this.openBrowser,
    this.transport,
    super.key,
  });

  final Future<Map<String, Object?>> Function() resolve;
  final Future<void> Function() openBrowser;
  final UpdateDownloadTransport? transport;

  @override
  State<AppUpdateDownloadDialog> createState() =>
      _AppUpdateDownloadDialogState();
}

class _AppUpdateDownloadDialogState extends State<AppUpdateDownloadDialog> {
  static const _channel = MethodChannel('shiki.picakeep/app_update_download');
  Timer? _timer;
  int _generation = 0;
  bool _querying = false;
  bool _openingInstaller = false;
  String _state = 'resolving';
  String _fileName = '';
  String? _path;
  String? _error;
  int _received = 0;
  int _total = 0;

  bool get _active => const ['pending', 'running', 'paused'].contains(_state);
  Future<Map<Object?, Object?>?> _invoke(String method,
          [Map<String, Object?>? arguments]) =>
      widget.transport?.call(method, arguments) ??
      _channel.invokeMapMethod<Object?, Object?>(method, arguments);

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _generation++;
    _timer?.cancel(); // Closing the dialog never cancels the system download.
    super.dispose();
  }

  Future<void> _start() async {
    final generation = ++_generation;
    _timer?.cancel();
    _timer = null;
    setState(() {
      _state = 'resolving';
      _error = null;
      _received = 0;
      _total = 0;
      _fileName = '';
      _path = null;
    });
    try {
      final previous = await _invoke('status');
      if (!mounted || generation != _generation) return;
      if (const ['pending', 'running', 'paused'].contains(previous?['state'])) {
        _apply(previous!);
        return;
      }
      Map<String, Object?> request;
      try {
        request = await widget.resolve();
      } on AppUpdateException catch (error) {
        if (previous?['state'] != 'finished') rethrow;
        if (!mounted || generation != _generation) return;
        // Refusing a NEW download must not hide a file already owned by us.
        _apply(previous!);
        setState(() => _error = '${error.message}\n可查看或安装上次已下载的安装包。');
        return;
      }
      if (!mounted || generation != _generation) return;
      if (previous?['state'] == 'finished' &&
          previous?['fileName'] == request['fileName']) {
        _apply(previous!);
        return;
      }
      final started = await _invoke('start', request);
      if (!mounted || generation != _generation) return;
      _apply(started ?? const {'state': 'failed'});
    } catch (error) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _state = 'failed';
        _error = error is AppUpdateException
            ? error.message
            : '无法开始更新下载，请重试或使用浏览器下载';
      });
    }
  }

  void _apply(Map<Object?, Object?> snapshot) {
    setState(() {
      _state = snapshot['state']?.toString() ?? 'failed';
      _fileName = snapshot['fileName']?.toString() ?? _fileName;
      _path = snapshot['path']?.toString();
      _received = (snapshot['received'] as num?)?.toInt() ?? 0;
      _total = (snapshot['total'] as num?)?.toInt() ?? 0;
      _error = snapshot['message']?.toString();
    });
    if (_active) {
      _timer ??= Timer.periodic(const Duration(seconds: 1), (_) => _poll());
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  Future<void> _poll() async {
    if (_querying || !mounted) return;
    _querying = true;
    final generation = _generation;
    try {
      final snapshot = await _invoke('status');
      if (mounted && generation == _generation) {
        _apply(snapshot ?? const {'state': 'failed'});
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        _timer?.cancel();
        _timer = null;
        setState(() {
          _state = 'failed';
          _error = '无法读取下载进度，可重试连接或在系统下载中查看';
        });
      }
    } finally {
      _querying = false;
    }
  }

  Future<void> _cancel() async {
    ++_generation; // A late query must not revive a cancelled task.
    _timer?.cancel();
    _timer = null;
    try {
      await _invoke('cancel');
      if (mounted) _apply(const {'state': 'idle', 'message': '已取消下载'});
    } catch (_) {
      if (mounted) setState(() => _error = '取消失败，请在系统下载中取消');
    }
  }

  Future<void> _showDownloads() async {
    try {
      await _invoke('showDownloads');
    } catch (_) {
      if (mounted) setState(() => _error = '无法打开系统下载，请在文件管理器中查看');
    }
  }

  Future<void> _install() async {
    if (_openingInstaller || _state != 'finished') return;
    setState(() {
      _openingInstaller = true;
      _error = null;
    });
    try {
      // Native uses only this bridge's completed task, never a Dart-supplied path.
      final result = await _invoke('install');
      if (!mounted) return;
      setState(() {
        _error = result?['permissionRequired'] == true
            ? '请在系统设置中允许安装未知应用，返回后再次点击“安装”。'
            : '已打开系统安装界面，请按系统提示确认。';
      });
    } catch (_) {
      if (mounted) {
        setState(() => _error = '无法打开安装界面，请重试，或通过“查看下载”打开安装包。');
      }
    } finally {
      if (mounted) setState(() => _openingInstaller = false);
    }
  }

  String _bytes(int value) => value < 1024 * 1024
      ? '${(value / 1024).toStringAsFixed(1)} KB'
      : '${(value / (1024 * 1024)).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context) {
    final progress = _total > 0 ? (_received / _total).clamp(0.0, 1.0) : null;
    final label = switch (_state) {
      'resolving' => '正在准备下载…',
      'pending' => '已交给系统，等待开始下载',
      'running' => '正在下载安装包',
      'paused' => '系统下载暂时等待，请检查网络',
      'finished' => '下载完成',
      'idle' => '下载已取消',
      _ => '下载未完成',
    };
    return AlertDialog(
      scrollable: true,
      title: const Text('更新包下载'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_fileName.isNotEmpty) ...[
              Text(_fileName),
              const SizedBox(height: 12)
            ],
            Semantics(liveRegion: true, child: Text(label)),
            if (_active || _state == 'resolving') ...[
              const SizedBox(height: 16),
              LinearProgressIndicator(
                value: progress ??
                    (MediaQuery.disableAnimationsOf(context) ? 0.5 : null),
              ),
              const SizedBox(height: 8),
              if (_active)
                Text(_total > 0
                    ? '${(progress! * 100).floor()}% · ${_bytes(_received)} / ${_bytes(_total)}'
                    : '已下载 ${_bytes(_received)}'),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Semantics(liveRegion: true, child: Text(_error!)),
            ],
            if (_state == 'finished' && _path != null) ...[
              const SizedBox(height: 12),
              SelectableText('保存位置：$_path'),
            ],
            const SizedBox(height: 16),
            Text(_state == 'finished'
                ? '点击“安装”后由系统确认安装；不会自动安装或卸载旧版。'
                : '通知栏由系统显示下载进度。已开始的下载可在关闭此窗口后继续，不会自动安装。'),
          ],
        ),
      ),
      actions: [
        if (_state != 'finished')
          TextButton(onPressed: widget.openBrowser, child: const Text('浏览器下载')),
        if (_active) TextButton(onPressed: _cancel, child: const Text('取消下载')),
        if (_state == 'failed' || _state == 'idle')
          TextButton(onPressed: _start, child: const Text('重试')),
        if (_state == 'finished')
          TextButton(onPressed: _showDownloads, child: const Text('查看下载')),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(_active ? '后台下载' : '关闭'),
        ),
        if (_state == 'finished')
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
            onPressed: _openingInstaller ? null : _install,
            child: Text(_openingInstaller ? '正在打开…' : '安装'),
          ),
      ],
    );
  }
}
