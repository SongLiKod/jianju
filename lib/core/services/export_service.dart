import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/download_task.dart';

/// 导出结果（公共目录展示路径与成功导出的文件名）
class ExportResult {
  final String directory;
  final int count;
  final List<String> files;

  const ExportResult({
    required this.directory,
    required this.count,
    required this.files,
  });
}

/// 离线下载导出到公共目录
///
/// - Android：经 `jianju/export` 原生通道导出到系统公共
///   `Download/简剧/` 目录（API 29+ 走 MediaStore，无需存储权限；
///   API 26~28 首次会申请写入权限后直接写入公共下载目录）；
/// - Windows / 桌面端：复制到系统「下载」目录下的 `简剧/` 子目录。
///
/// 导出文件使用可读名称：`剧名 - 第X集[ 标题].ts/.mp4`。
class ExportService {
  ExportService._();

  static const MethodChannel _channel = MethodChannel('jianju/export');

  /// 测试注入：桌面端公共下载目录来源
  @visibleForTesting
  static Future<Directory?> Function()? debugDownloadsDirectoryProvider;

  /// 将已完成的下载任务导出到公共目录
  static Future<ExportResult> exportTasks(
    List<DownloadTask> tasks, {
    void Function(int done, int total)? onProgress,
  }) async {
    final valid = <DownloadTask>[];
    for (final t in tasks) {
      if (!t.isCompleted || t.path.isEmpty) continue;
      if (!File(t.path).existsSync()) continue;
      valid.add(t);
    }
    if (valid.isEmpty) {
      throw Exception('没有可导出的已下载文件');
    }
    if (Platform.isAndroid) {
      final items = [
        for (final t in valid)
          {'path': t.path, 'name': fileNameFor(t)},
      ];
      try {
        final raw = await _channel.invokeMethod<dynamic>('exportFiles', {
          'files': items,
        });
        onProgress?.call(valid.length, valid.length);
        if (raw is Map) {
          final files = <String>[];
          final rawFiles = raw['files'];
          if (rawFiles is List) {
            for (final e in rawFiles) {
              files.add(e.toString());
            }
          }
          return ExportResult(
            directory: raw['directory']?.toString() ?? 'Download/简剧',
            count: (raw['count'] as num?)?.toInt() ?? files.length,
            files: files,
          );
        }
        throw Exception('导出返回数据异常');
      } on PlatformException catch (e) {
        throw Exception(e.message ?? '导出失败');
      } on MissingPluginException {
        throw Exception('当前安装包不支持导出，请更新到最新版本');
      }
    }
    return _exportDesktop(valid, onProgress);
  }

  /// 桌面端（Windows/Linux/macOS）：复制到「下载/简剧」
  static Future<ExportResult> _exportDesktop(
    List<DownloadTask> tasks,
    void Function(int done, int total)? onProgress,
  ) async {
    var base = await debugDownloadsDirectoryProvider?.call();
    if (base == null) {
      try {
        base = await getDownloadsDirectory();
      } catch (_) {}
    }
    if (base == null) {
      final home =
          Platform.environment['USERPROFILE'] ??
          Platform.environment['HOME'] ??
          Directory.current.path;
      base = Directory('$home${Platform.pathSeparator}Downloads');
    }
    final outDir =
        Directory('${base.path}${Platform.pathSeparator}简剧');
    if (!await outDir.exists()) {
      await outDir.create(recursive: true);
    }
    final exported = <String>[];
    for (var i = 0; i < tasks.length; i++) {
      final task = tasks[i];
      final src = File(task.path);
      if (!await src.exists()) continue;
      final name = fileNameFor(task);
      final dest = File('${outDir.path}${Platform.pathSeparator}$name');
      if (await dest.exists()) {
        try {
          await dest.delete();
        } catch (_) {}
      }
      await src.copy(dest.path);
      exported.add(name);
      onProgress?.call(i + 1, tasks.length);
    }
    if (exported.isEmpty) {
      throw Exception('没有可导出的已下载文件');
    }
    debugPrint('[EXPORT] 已导出 ${exported.length} 集 -> ${outDir.path}');
    return ExportResult(
      directory: outDir.path,
      count: exported.length,
      files: exported,
    );
  }

  /// 导出文件名：`剧名 - 第X集[ 标题].ts/.mp4`（过滤文件系统非法字符）
  static String fileNameFor(DownloadTask task) {
    final ext = task.path.toLowerCase().endsWith('.ts') ? 'ts' : 'mp4';
    var title = _sanitize(task.dramaTitle);
    if (title.isEmpty) title = '未命名短剧';
    final epDefault = '第${task.episodeIndex}集';
    final epRaw = _sanitize(task.episodeTitle);
    final epPart =
        epRaw.isEmpty || epRaw == epDefault ? epDefault : '$epDefault $epRaw';
    var base = '$title - $epPart';
    if (base.length > 90) {
      base = base.substring(0, 90).trim();
    }
    return '$base.$ext';
  }

  static String _sanitize(String raw) {
    return raw
        .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }
}
