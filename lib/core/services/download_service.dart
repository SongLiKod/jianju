import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../constants/app_constants.dart';
import '../models/download_task.dart';
import '../models/drama.dart';
import '../models/episode.dart';
import 'api_service.dart';
import 'media_downloader.dart';
import 'prebuffer_service.dart';
import 'storage_service.dart';
import 'youtube_source.dart';

/// 离线下载管理（用户主动选择分集下载，仅保存在本地）
///
/// - 任务持久化在 shared_preferences，文件放在应用私有目录 `downloads/`，
///   不会被「清除缓存」（图片 + 跨集预缓存）误删；
/// - 全局串行队列（同一时间只下载一集），避免与当前播放抢带宽；
/// - 下载走 [MediaDownloader]：直链整文件 / HLS 去广告拼接，与播放、
///   预缓存同一套去广告规则与请求头；
/// - 下载完成的本地文件播放器优先起播（离线可看，跳过解析与首缓冲）；
/// - YouTube 正版源为在线嵌入播放，不支持离线下载。
class DownloadService extends ChangeNotifier {
  DownloadService._();

  static final DownloadService instance = DownloadService._();

  final List<DownloadTask> _tasks = [];
  final List<String> _queue = [];
  final Map<String, _ActiveDownload> _active = {};
  bool _initialized = false;
  bool _draining = false;
  Future<void> _writeChain = Future<void>.value();

  @visibleForTesting
  static Directory? debugRootOverride;

  bool get initialized => _initialized;

  /// 全部任务（未排序快照；UI 可自行按更新时间排序）
  List<DownloadTask> get tasks => List.unmodifiable(_tasks);

  /// 已完成任务占用字节数
  int get totalBytes => _tasks
      .where((t) => t.isCompleted)
      .fold<int>(0, (sum, t) => sum + t.receivedBytes);

  int get completedCount =>
      _tasks.where((t) => t.isCompleted).length;

  int get activeCount => _tasks.where((t) => t.isActive).length;

  /// 该分集当前下载任务（无则 null）
  DownloadTask? taskOf(String bookId, int episodeIndex) {
    for (final t in _tasks) {
      if (t.bookId == bookId && t.episodeIndex == episodeIndex) return t;
    }
    return null;
  }

  /// 本地已下载完成的文件路径（文件缺失返回 null）
  String? completedPathFor(String bookId, int episodeIndex) {
    final t = taskOf(bookId, episodeIndex);
    if (t == null || !t.isCompleted || t.path.isEmpty) return null;
    if (!File(t.path).existsSync()) return null;
    return t.path;
  }

  /// 该集是否支持离线下载（未解锁 / YouTube 嵌入源不支持）
  static bool isSupportedEpisode(Episode episode) =>
      episode.playable && !YouTubeSource.hasPrefix(episode.itemId);

  static String taskIdFor(String bookId, int episodeIndex) =>
      '$bookId::$episodeIndex';

  /// 启动时加载持久化任务：上次中断的下载标为失败可重试，
  /// 已完成但文件丢失的同样转失败，避免列表出现「假离线」。
  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;
    _tasks.clear();
    _queue.clear();
    final raw = StorageService.getString(AppConstants.keyDownloads);
    if (raw.isNotEmpty) {
      try {
        final list = jsonDecode(raw);
        if (list is List) {
          final seen = <String>{};
          for (final item in list) {
            if (item is! Map) continue;
            final t = DownloadTask.fromJson(item);
            if (t == null || !seen.add(t.id)) continue;
            if (t.status == DownloadStatus.completed) {
              if (t.path.isEmpty || !File(t.path).existsSync()) {
                t.status = DownloadStatus.failed;
                t.error = '本地文件已丢失，请重新下载';
                t.path = '';
                t.receivedBytes = 0;
                t.totalBytes = 0;
              }
            } else if (t.isActive) {
              t.status = DownloadStatus.failed;
              t.error = '上次下载已中断，点击重试';
              t.receivedBytes = 0;
              t.totalBytes = 0;
              t.path = '';
            }
            _tasks.add(t);
          }
        }
      } catch (e) {
        debugPrint('[DL] 读取下载记录失败: $e');
      }
    }
    await _cleanupOrphanParts();
    if (_tasks.any((t) => t.status == DownloadStatus.failed)) {
      await _persist();
    }
    notifyListeners();
    debugPrint('[DL] init tasks=${_tasks.length} '
        'completed=$completedCount');
  }

  // ==================== 入队 / 取消 / 重试 / 删除 ====================

  /// 下载单集：已存在则复用（失败自动重试，已完成直接返回原任务）
  ///
  /// [sourceUrl] / [localPath] 为播放页已解析的播放地址或本地缓存文件：
  /// 下载时优先复用，不必再次请求解析 API（地址失效会自动回退重新解析）。
  Future<DownloadTask> enqueue(
    Drama drama,
    Episode episode, {
    String? sourceUrl,
    String? localPath,
  }) async {
    if (!episode.playable) {
      throw UnsupportedError('该集未解锁，暂不支持下载');
    }
    if (YouTubeSource.hasPrefix(episode.itemId)) {
      throw UnsupportedError('YouTube 正版源为在线嵌入播放，不支持离线下载');
    }
    final id = taskIdFor(drama.bookId, episode.index);
    final existing = _task(id);
    if (existing != null) {
      if (existing.status == DownloadStatus.completed &&
          existing.path.isNotEmpty &&
          File(existing.path).existsSync()) {
        return existing;
      }
      if (existing.isActive) return existing;
      _resetForRetry(existing);
      existing.sourceUrl = _validHttpUrl(sourceUrl) ?? existing.sourceUrl;
      existing.localSourcePath = _validLocalPath(localPath) ??
          _validLocalPath(existing.localSourcePath);
      _enqueueId(id);
      await _persist();
      notifyListeners();
      unawaited(_drain());
      return existing;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final task = DownloadTask(
      id: id,
      bookId: drama.bookId,
      dramaTitle: drama.title,
      coverUrl: drama.coverUrl,
      episodeIndex: episode.index,
      episodeItemId: episode.itemId,
      episodeTitle: episode.title,
      episodeCount:
          drama.episodeCount > 0 ? drama.episodeCount : episode.index,
      sourceUrl: _validHttpUrl(sourceUrl),
      localSourcePath: _validLocalPath(localPath),
      createdAt: now,
      updatedAt: now,
    );
    _tasks.add(task);
    _enqueueId(id);
    await _persist();
    notifyListeners();
    debugPrint('[DL] enqueue ${drama.title} 第${episode.index}集');
    unawaited(_drain());
    return task;
  }

  /// 批量下载（如详情页「下载本剧全部可播集」），跳过不支持/已完成项。
  /// 返回本次实际新增或重新排队的集数。
  Future<int> enqueueAll(Drama drama, List<Episode> episodes) async {
    var added = 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final ep in episodes) {
      if (!isSupportedEpisode(ep)) continue;
      final id = taskIdFor(drama.bookId, ep.index);
      final existing = _task(id);
      if (existing != null) {
        if (existing.status == DownloadStatus.completed &&
            existing.path.isNotEmpty &&
            File(existing.path).existsSync()) {
          continue;
        }
        if (existing.isActive) continue;
        _resetForRetry(existing);
        _enqueueId(id);
        added++;
        continue;
      }
      _tasks.add(DownloadTask(
        id: id,
        bookId: drama.bookId,
        dramaTitle: drama.title,
        coverUrl: drama.coverUrl,
        episodeIndex: ep.index,
        episodeItemId: ep.itemId,
        episodeTitle: ep.title,
        episodeCount:
            drama.episodeCount > 0 ? drama.episodeCount : episodes.length,
        createdAt: now,
        updatedAt: now,
      ));
      _enqueueId(id);
      added++;
    }
    if (added > 0) {
      await _persist();
      notifyListeners();
      debugPrint('[DL] enqueueAll ${drama.title} +$added 集');
      unawaited(_drain());
    }
    return added;
  }

  /// 取消下载（排队中直接移除；下载中标记取消，由下载流程清理半截文件）
  Future<void> cancel(String id) async {
    final active = _active[id];
    if (active != null) {
      active.cancelled = true;
      debugPrint('[DL] cancel active $id');
      return;
    }
    if (_queue.remove(id)) {
      final t = _task(id);
      if (t != null) {
        await _deleteTaskFiles(t);
        _tasks.remove(t);
        await _persist();
        notifyListeners();
        debugPrint('[DL] cancel queued $id');
      }
    }
  }

  /// 失败任务重试（从零开始重新下载）
  Future<void> retry(String id) async {
    final t = _task(id);
    if (t == null || t.isActive || _active.containsKey(id)) return;
    t.status = DownloadStatus.queued;
    t.error = '';
    t.receivedBytes = 0;
    t.totalBytes = 0;
    t.path = '';
    t.updatedAt = DateTime.now().millisecondsSinceEpoch;
    _enqueueId(id);
    await _persist();
    notifyListeners();
    debugPrint('[DL] retry $id');
    unawaited(_drain());
  }

  /// 删除任务并清理本地文件（下载中先取消再清理）
  Future<void> remove(String id) async {
    final active = _active[id];
    if (active != null) {
      active.cancelled = true;
      try {
        await active.done.future.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    _queue.remove(id);
    final t = _task(id);
    if (t != null) {
      await _deleteTaskFiles(t);
      _tasks.remove(t);
    }
    await _persist();
    notifyListeners();
    debugPrint('[DL] remove $id');
  }

  /// 清空全部离线下载（取消进行中任务并删除下载目录）
  Future<void> clearAll() async {
    _queue.clear();
    final actives = _active.values.toList();
    for (final a in actives) {
      a.cancelled = true;
    }
    for (final a in actives) {
      try {
        await a.done.future.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    for (final t in _tasks) {
      await _deleteTaskFiles(t);
    }
    _tasks.clear();
    try {
      final dir = await _dir();
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
    await _persist();
    notifyListeners();
    debugPrint('[DL] cleared all');
  }

  // ==================== 队列执行 ====================

  void _enqueueId(String id) {
    if (_queue.contains(id) || _active.containsKey(id)) return;
    _queue.add(id);
  }

  void _resetForRetry(DownloadTask t) {
    t.status = DownloadStatus.queued;
    t.error = '';
    t.receivedBytes = 0;
    t.totalBytes = 0;
    t.path = '';
    t.updatedAt = DateTime.now().millisecondsSinceEpoch;
  }

  Future<void> _drain() async {
    if (_draining) return;
    _draining = true;
    try {
      while (_queue.isNotEmpty) {
        final id = _queue.removeAt(0);
        if (_task(id) == null) continue;
        await _runTask(id);
      }
    } finally {
      _draining = false;
    }
  }

  Future<void> _runTask(String id) async {
    final task = _task(id);
    if (task == null) return;
    final active = _ActiveDownload();
    _active[id] = active;
    task.status = DownloadStatus.downloading;
    task.error = '';
    task.receivedBytes = 0;
    task.totalBytes = 0;
    task.path = '';
    task.updatedAt = DateTime.now().millisecondsSinceEpoch;
    notifyListeners();
    await _persist();
    File? destFile;
    try {
      var lastUi = 0;
      var lastSave = 0;
      void report(int received, int total) {
        if (active.cancelled) return;
        task.receivedBytes = received;
        if (total > 0) task.totalBytes = total;
        final now = DateTime.now().millisecondsSinceEpoch;
        task.updatedAt = now;
        if (now - lastUi >= 120) {
          lastUi = now;
          notifyListeners();
        }
        if (now - lastSave >= 1000) {
          lastSave = now;
          unawaited(_persist());
        }
      }

      int written = 0;
      String? completedPath;

      // 1) 优先复用播放器已有的本地文件（离线下载 / 跨集预缓存），零网络
      var localPath = _validLocalPath(task.localSourcePath);
      if (localPath == null) {
        localPath =
            await PrebufferService.localPathFor(task.bookId, task.episodeIndex);
        if (localPath != null) task.localSourcePath = localPath;
      }
      if (localPath != null) {
        final dest = await _destFileFor(task, _extOfPath(localPath));
        destFile = dest;
        try {
          debugPrint('[DL] 复用本地缓存下载 第${task.episodeIndex}集: $localPath');
          written = await _copyLocalFile(
            sourcePath: localPath,
            dest: dest,
            isCancelled: () => active.cancelled,
            onProgress: report,
          );
          completedPath = dest.path;
          task.localSourcePath = null;
        } catch (e) {
          if (active.cancelled) throw const DownloadCancelledException();
          debugPrint('[DL] 本地缓存复用失败，转网络下载: $e');
          await _deleteFileAndPart(dest.path);
          destFile = null;
          task.localSourcePath = null;
        }
      }

      // 2) 网络下载：复用播放器已解析的播放地址，失败才回退解析 API
      Future<int> downloadFrom(String url, {required bool reused}) async {
        if (active.cancelled) throw const DownloadCancelledException();
        final hls = _isHlsUrl(url);
        final dest = await _destFileFor(task, hls ? 'ts' : 'mp4');
        destFile = dest;
        debugPrint('[DL] 开始下载 ${task.dramaTitle} 第${task.episodeIndex}集 '
            '${hls ? 'HLS' : '直链'}${reused ? '（复用播放地址）' : ''}');
        return MediaDownloader.download(
          url: url,
          dest: dest,
          isCancelled: () => active.cancelled,
          onProgress: report,
        );
      }

      if (completedPath == null) {
        final storedUrl = _validHttpUrl(task.sourceUrl);
        final String firstUrl;
        if (storedUrl != null) {
          firstUrl = storedUrl;
        } else {
          firstUrl = await ApiService.fetchPlayUrl(
            seriesId: task.bookId,
            vid: task.episodeItemId,
            title: task.dramaTitle,
            episodeIndex: task.episodeIndex,
          );
        }
        if (active.cancelled) throw const DownloadCancelledException();
        try {
          written = await downloadFrom(firstUrl, reused: storedUrl != null);
        } catch (e) {
          if (active.cancelled) throw const DownloadCancelledException();
          if (storedUrl == null) rethrow;
          debugPrint('[DL] 复用播放地址下载失败，回退重新解析: $e');
          task.sourceUrl = null;
          final oldDest = destFile;
          if (oldDest != null) {
            await _deleteFileAndPart(oldDest.path);
            destFile = null;
          }
          final freshUrl = await ApiService.fetchPlayUrl(
            seriesId: task.bookId,
            vid: task.episodeItemId,
            title: task.dramaTitle,
            episodeIndex: task.episodeIndex,
          );
          if (active.cancelled) throw const DownloadCancelledException();
          written = await downloadFrom(freshUrl, reused: false);
        }
        completedPath = destFile?.path;
      }

      if (active.cancelled) throw const DownloadCancelledException();
      if (completedPath == null) throw Exception('未生成下载文件');
      task.path = completedPath;
      task.receivedBytes = written;
      task.totalBytes = written;
      task.status = DownloadStatus.completed;
      task.error = '';
      task.updatedAt = DateTime.now().millisecondsSinceEpoch;
      debugPrint('[DL] 下载完成 ${task.dramaTitle} 第${task.episodeIndex}集 '
          '${_fmtBytes(written)}');
    } on DownloadCancelledException {
      final pendingDest = destFile;
      if (pendingDest != null) await _deleteFileAndPart(pendingDest.path);
      _tasks.remove(task);
      debugPrint('[DL] 已取消 ${task.dramaTitle} 第${task.episodeIndex}集');
    } catch (e) {
      final pendingDest = destFile;
      if (active.cancelled || _task(id) == null) {
        if (pendingDest != null) await _deleteFileAndPart(pendingDest.path);
        _tasks.remove(task);
        debugPrint('[DL] 已取消 ${task.dramaTitle} 第${task.episodeIndex}集');
      } else {
        if (pendingDest != null) await _deleteFileAndPart(pendingDest.path);
        task.status = DownloadStatus.failed;
        task.error = _friendlyError(e);
        task.receivedBytes = 0;
        task.totalBytes = 0;
        task.path = '';
        task.updatedAt = DateTime.now().millisecondsSinceEpoch;
        debugPrint('[DL] 下载失败 第${task.episodeIndex}集: $e');
      }
    } finally {
      _active.remove(id);
      if (!active.done.isCompleted) active.done.complete();
      await _persist();
      notifyListeners();
    }
  }

  // ==================== 文件与持久化 ====================

  static String? _validHttpUrl(String? url) {
    if (url == null) return null;
    final u = url.trim();
    if (u.startsWith('http://') || u.startsWith('https://')) return u;
    return null;
  }

  static String? _validLocalPath(String? path) {
    if (path == null || path.isEmpty) return null;
    final f = File(path);
    return f.existsSync() ? path : null;
  }

  static bool _isHlsUrl(String url) =>
      Uri.tryParse(url)?.path.toLowerCase().endsWith('.m3u8') ?? false;

  static String _extOfPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.ts')) return 'ts';
    if (lower.endsWith('.mp4')) return 'mp4';
    return 'mp4';
  }

  Future<File> _destFileFor(DownloadTask task, String ext) async {
    final dir = await _dir();
    return File(
        '${dir.path}/${_fileStem(task.bookId, task.episodeIndex)}.$ext');
  }

  /// 复用本地缓存文件（预缓存 .ts / 离线文件）：流式复制到 downloads 并上报进度
  Future<int> _copyLocalFile({
    required String sourcePath,
    required File dest,
    required bool Function() isCancelled,
    required void Function(int received, int total) onProgress,
  }) async {
    final source = File(sourcePath);
    final total = await source.length();
    if (total <= 0) throw Exception('本地缓存文件为空');
    final part = File('${dest.path}.part');
    if (await part.exists()) {
      try {
        await part.delete();
      } catch (_) {}
    }
    IOSink? sink;
    try {
      sink = part.openWrite();
      var written = 0;
      onProgress(0, total);
      await for (final chunk in source.openRead()) {
        if (isCancelled()) throw const DownloadCancelledException();
        sink.add(chunk);
        written += chunk.length;
        onProgress(written, total);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (written < MediaDownloader.minValidBytes) {
        throw Exception('本地缓存文件过小（${written}B）');
      }
      if (await dest.exists()) {
        try {
          await dest.delete();
        } catch (_) {}
      }
      await part.rename(dest.path);
      return written;
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
    }
  }

  static String _fileStem(String bookId, int episodeIndex) {
    final encoded =
        base64Url.encode(utf8.encode(bookId)).replaceAll('=', '');
    return '${encoded}_$episodeIndex';
  }

  Future<Directory> _dir() async {
    final override = debugRootOverride;
    if (override != null) {
      if (!await override.exists()) await override.create(recursive: true);
      return override;
    }
    final base = await getApplicationSupportDirectory();
    final dir = Directory('${base.path}/downloads');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<void> _cleanupOrphanParts() async {
    try {
      final dir = await _dir();
      if (!await dir.exists()) return;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        if (!entity.uri.pathSegments.last.endsWith('.part')) continue;
        // 上次进程崩溃残留的半截文件（任务未开始不会续传，直接清掉）
        try {
          await entity.delete();
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _deleteTaskFiles(DownloadTask task) async {
    if (task.path.isNotEmpty) await _deleteFileAndPart(task.path);
  }

  Future<void> _deleteFileAndPart(String path) async {
    for (final p in [path, '$path.part']) {
      try {
        final f = File(p);
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
  }

  Future<void> _persist() {
    final raw = jsonEncode([for (final t in _tasks) t.toJson()]);
    _writeChain = _writeChain
        .catchError((Object _) {})
        .then((_) => StorageService.setString(AppConstants.keyDownloads, raw))
        .catchError((Object _) {});
    return _writeChain;
  }

  DownloadTask? _task(String id) {
    for (final t in _tasks) {
      if (t.id == id) return t;
    }
    return null;
  }

  static String _friendlyError(Object e) {
    if (e is UnsupportedError) {
      return e.toString().replaceFirst('Unsupported operation: ', '');
    }
    if (e is TimeoutException) return '下载超时，请检查网络后重试';
    if (e is SocketException || e is HandshakeException) {
      return '网络连接失败，请检查网络后重试';
    }
    final raw = e.toString();
    if (raw.contains('SocketException') ||
        raw.contains('HandshakeException') ||
        raw.contains('Connection refused') ||
        raw.contains('Network is unreachable') ||
        raw.contains('Failed host lookup')) {
      return '网络连接失败，请检查网络后重试';
    }
    if (raw.contains('TimeoutException') ||
        raw.contains('timed out') ||
        raw.contains('Receive timeout') ||
        raw.contains('Connection timeout')) {
      return '下载超时，请检查网络后重试';
    }
    final msg = raw
        .replaceFirst(RegExp(r'^(Exception|HttpException):\s*'), '')
        .trim();
    if (msg.startsWith('HTTP ')) {
      return '下载失败（服务器$msg），请稍后重试或切换线路';
    }
    return msg.isEmpty ? '下载失败，请稍后重试' : msg;
  }

  static String _fmtBytes(int bytes) {
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  @visibleForTesting
  Future<void> resetForTest({Directory? dirOverride}) {
    for (final a in _active.values) {
      a.cancelled = true;
    }
    _active.clear();
    _queue.clear();
    _tasks.clear();
    _initialized = false;
    _draining = false;
    _writeChain = Future<void>.value();
    debugRootOverride = dirOverride;
    return Future<void>.value();
  }
}

class _ActiveDownload {
  bool cancelled = false;
  final Completer<void> done = Completer<void>();
}

