import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jianju/core/constants/app_constants.dart';
import 'package:jianju/core/models/download_task.dart';
import 'package:jianju/core/models/drama.dart';
import 'package:jianju/core/models/episode.dart';
import 'package:jianju/core/services/download_service.dart';
import 'package:jianju/core/services/storage_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

Drama _drama(String id) => Drama(
      bookId: id,
      title: '测试短剧',
      coverUrl: '',
      abstractText: '',
      tags: const [],
      episodeCount: 10,
      readCountText: '',
      statusText: '',
      categoryText: '',
    );

Map<String, dynamic> _taskJson({
  required String bookId,
  required int index,
  required String status,
  String path = '',
  String itemId = 'vid',
}) =>
    {
      'id': DownloadService.taskIdFor(bookId, index),
      'book_id': bookId,
      'drama_title': '测试短剧',
      'cover_url': '',
      'episode_index': index,
      'episode_item_id': itemId,
      'episode_title': '第$index集',
      'episode_count': 10,
      'path': path,
      'received_bytes': 2048,
      'total_bytes': 2048,
      'status': status,
      'error': '',
      'created_at': 1,
      'updated_at': 1,
    };

void main() {
  late Directory tmp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await StorageService.init();
    tmp = await Directory.systemTemp.createTemp('jianju_dl_test_');
    await DownloadService.instance.resetForTest(dirOverride: tmp);
  });

  tearDown(() async {
    await DownloadService.instance.resetForTest();
    if (await tmp.exists()) {
      await tmp.delete(recursive: true);
    }
  });

  group('下载资格判定', () {
    test('普通可播分集支持；未解锁与 YouTube 嵌入源不支持', () {
      expect(
        DownloadService.isSupportedEpisode(
          const Episode(itemId: 'v1', index: 1, title: '第1集'),
        ),
        isTrue,
      );
      expect(
        DownloadService.isSupportedEpisode(
          const Episode(
              itemId: 'v2', index: 2, title: '第2集', playable: false),
        ),
        isFalse,
      );
      expect(
        DownloadService.isSupportedEpisode(
          const Episode(itemId: 'yt:abc123', index: 1, title: '第1集'),
        ),
        isFalse,
      );
    });

    test('入队未解锁分集 / YouTube 分集抛出 UnsupportedError', () async {
      final drama = _drama('book-a');
      await expectLater(
        DownloadService.instance.enqueue(
          drama,
          const Episode(
              itemId: 'v2', index: 2, title: '第2集', playable: false),
        ),
        throwsA(isA<UnsupportedError>()),
      );
      await expectLater(
        DownloadService.instance.enqueue(
          drama,
          const Episode(itemId: 'yt:abc123', index: 1, title: '第1集'),
        ),
        throwsA(isA<UnsupportedError>()),
      );
      expect(DownloadService.instance.tasks, isEmpty);
    });
  });

  group('持久化与启动恢复', () {
    test('中断任务转失败可重试，已完成文件保留，丢失文件转失败', () async {
      final goodPath = '${tmp.path}/good.ts';
      await File(goodPath).writeAsBytes(List<int>.filled(2048, 1));
      final seed = [
        _taskJson(bookId: 'b1', index: 1, status: 'completed', path: goodPath),
        _taskJson(bookId: 'b1', index: 2, status: 'completed', path: '${tmp.path}/missing.ts'),
        _taskJson(bookId: 'b1', index: 3, status: 'downloading'),
        _taskJson(bookId: 'b1', index: 4, status: 'queued'),
      ];
      await StorageService.setString(
        AppConstants.keyDownloads,
        jsonEncode(seed),
      );

      await DownloadService.instance.init();
      final svc = DownloadService.instance;
      expect(svc.tasks.length, 4);

      final done = svc.taskOf('b1', 1)!;
      expect(done.status, DownloadStatus.completed);
      expect(svc.completedPathFor('b1', 1), goodPath);
      expect(svc.totalBytes, 2048);
      expect(svc.completedCount, 1);

      final missing = svc.taskOf('b1', 2)!;
      expect(missing.status, DownloadStatus.failed);
      expect(missing.error, contains('丢失'));

      final downloading = svc.taskOf('b1', 3)!;
      expect(downloading.status, DownloadStatus.failed);
      expect(downloading.error, contains('中断'));

      final queued = svc.taskOf('b1', 4)!;
      expect(queued.status, DownloadStatus.failed);
      expect(queued.error, contains('中断'));
    });

    test('clearAll 清空任务并删除本地文件', () async {
      final goodPath = '${tmp.path}/good.ts';
      await File(goodPath).writeAsBytes(List<int>.filled(2048, 1));
      await StorageService.setString(
        AppConstants.keyDownloads,
        jsonEncode([
          _taskJson(
              bookId: 'b1', index: 1, status: 'completed', path: goodPath),
        ]),
      );
      await DownloadService.instance.init();
      expect(File(goodPath).existsSync(), isTrue);

      await DownloadService.instance.clearAll();
      expect(DownloadService.instance.tasks, isEmpty);
      expect(File(goodPath).existsSync(), isFalse);
      expect(DownloadService.instance.totalBytes, 0);
    });

    test('优先复用本地缓存文件下载，不请求解析 API', () async {
      final src = File('${tmp.path}/preview.ts');
      await src.writeAsBytes(List<int>.filled(2048, 9));
      final drama = _drama('b-local');
      final ep = const Episode(itemId: 'vid-local', index: 1, title: '第1集');
      final task = await DownloadService.instance.enqueue(
        drama,
        ep,
        localPath: src.path,
      );
      for (var i = 0; i < 300 && !task.isCompleted && task.status != DownloadStatus.failed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(task.status, DownloadStatus.completed, reason: task.error);
      expect(task.path, isNot(src.path));
      expect(task.receivedBytes, 2048);
      expect(await File(task.path).readAsBytes(),
          orderedEquals(List<int>.filled(2048, 9)));
      expect(src.existsSync(), isTrue);
    });

    test('复用播放器已解析的播放地址下载，不依赖解析 API', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        req.response.headers.contentType = ContentType('video', 'mp4');
        req.response.contentLength = 4096;
        req.response.add(List<int>.filled(4096, 3));
        await req.response.close();
      });
      try {
        final drama = _drama('b-url');
        final ep = const Episode(itemId: 'vid-url', index: 1, title: '第1集');
        final task = await DownloadService.instance.enqueue(
          drama,
          ep,
          sourceUrl: 'http://127.0.0.1:${server.port}/play.mp4',
        );
        for (var i = 0; i < 300 && !task.isCompleted && task.status != DownloadStatus.failed; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(task.status, DownloadStatus.completed, reason: task.error);
        expect(task.receivedBytes, 4096);
        expect(await File(task.path).length(), 4096);
      } finally {
        await server.close(force: true);
      }
    });

    test('任务 JSON 往返保留字段与进度', () {
      final task = DownloadTask.fromJson({
        'id': 'b1::2',
        'book_id': 'b1',
        'drama_title': '测试短剧',
        'cover_url': 'https://example.com/c.jpg',
        'episode_index': 2,
        'episode_item_id': 'v2',
        'episode_title': '第2集',
        'episode_count': 10,
        'path': '',
        'received_bytes': 500,
        'total_bytes': 1000,
        'status': 'downloading',
        'error': '',
        'created_at': 10,
        'updated_at': 20,
      })!;
      expect(task.id, 'b1::2');
      expect(task.progress, 0.5);
      expect(task.isActive, isTrue);
      final round = DownloadTask.fromJson(task.toJson())!;
      expect(round.episodeIndex, 2);
      expect(round.episodeCount, 10);
      expect(round.status, DownloadStatus.downloading);
      expect(round.progress, 0.5);
    });
  });
}
