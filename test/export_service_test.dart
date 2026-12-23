import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jianju/core/models/download_task.dart';
import 'package:jianju/core/services/export_service.dart';

DownloadTask _task({
  required String path,
  String title = '测试短剧',
  int index = 1,
  String episodeTitle = '第1集',
}) =>
    DownloadTask(
      id: 'b::$index',
      bookId: 'b',
      dramaTitle: title,
      coverUrl: '',
      episodeIndex: index,
      episodeItemId: 'v$index',
      episodeTitle: episodeTitle,
      episodeCount: 10,
      path: path,
      receivedBytes: 2048,
      totalBytes: 2048,
      status: DownloadStatus.completed,
      createdAt: 1,
      updatedAt: 1,
    );

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('jianju_export_test_');
    ExportService.debugDownloadsDirectoryProvider =
        () async => Directory('${tmp.path}/public');
  });

  tearDown(() async {
    ExportService.debugDownloadsDirectoryProvider = null;
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('导出文件名可读且过滤非法字符', () {
    final t1 = _task(
      path: '/data/app/x.ts',
      title: '我的:短剧/测试?',
      episodeTitle: '第1集',
    );
    expect(ExportService.fileNameFor(t1), '我的_短剧_测试_ - 第1集.ts');

    final t2 = _task(
      path: '/data/app/x.mp4',
      title: '逆袭',
      index: 3,
      episodeTitle: '大结局',
    );
    expect(ExportService.fileNameFor(t2), '逆袭 - 第3集 大结局.mp4');
  });

  test('桌面端导出复制到公共下载目录并命名可读', () async {
    final src = File('${tmp.path}/source.ts');
    final bytes = List<int>.filled(2048, 6);
    await src.writeAsBytes(bytes);
    final task = _task(
      path: src.path,
      title: '测试剧',
      index: 2,
      episodeTitle: '第2集',
    );

    final res = await ExportService.exportTasks([task]);
    expect(res.count, 1);
    expect(res.directory, endsWith('简剧'));
    // episodeTitle 与默认集名相同会去重为「第2集」
    final expected = File('${res.directory}/测试剧 - 第2集.ts');
    expect(expected.existsSync(), isTrue);
    expect(await expected.readAsBytes(), orderedEquals(bytes));

    // 重复导出覆盖同名文件
    final res2 = await ExportService.exportTasks([task]);
    expect(res2.count, 1);
    expect(await expected.readAsBytes(), orderedEquals(bytes));
  });

  test('没有有效文件时抛出可读错误', () async {
    final task = _task(path: '${tmp.path}/missing.ts');
    await expectLater(
      ExportService.exportTasks([task]),
      throwsA(isA<Exception>()),
    );
  });
}
