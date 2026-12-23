import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:jianju/core/services/media_downloader.dart';

void main() {
  group('媒体下载引擎', () {
    test('码率判据：偏离基准 ≥1.8 倍判广告', () {
      expect(MediaDownloader.isAdRate(1138, 3238), isTrue);
      expect(MediaDownloader.isAdRate(1138, 600), isTrue);
      expect(MediaDownloader.isAdRate(1138, 1138), isFalse);
      expect(MediaDownloader.isAdRate(1138, 1800), isFalse);
    });

    test('直链下载写入目标文件并上报进度', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        req.response.headers.contentType = ContentType('video', 'mp4');
        req.response.contentLength = 4096;
        req.response.add(List<int>.filled(4096, 7));
        await req.response.close();
      });
      final dir = await Directory.systemTemp.createTemp('jianju_md_direct_');
      try {
        final dest = File('${dir.path}/episode.mp4');
        var last = 0;
        var reportedTotal = 0;
        final written = await MediaDownloader.download(
          url: 'http://127.0.0.1:${server.port}/episode.mp4',
          dest: dest,
          isCancelled: () => false,
          onProgress: (r, t) {
            last = r;
            if (t > reportedTotal) reportedTotal = t;
          },
        );
        expect(written, 4096);
        expect(last, 4096);
        expect(reportedTotal, 4096);
        expect(dest.existsSync(), isTrue);
        expect(await dest.length(), 4096);
        expect(File('${dest.path}.part').existsSync(), isFalse);
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });

    test('用户取消后抛出取消异常且不留下半截文件', () async {
      final dir = await Directory.systemTemp.createTemp('jianju_md_cancel_');
      try {
        final dest = File('${dir.path}/episode.mp4');
        await expectLater(
          MediaDownloader.download(
            url: 'http://127.0.0.1:1/episode.mp4',
            dest: dest,
            isCancelled: () => true,
            onProgress: (_, _) {},
          ),
          throwsA(isA<DownloadCancelledException>()),
        );
        expect(dest.existsSync(), isFalse);
        expect(File('${dest.path}.part').existsSync(), isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    });

    test('HLS 下载按 discontinuity 剔除异目录广告分片', () async {
      final mainBytes = List<int>.filled(1500, 1);
      final adBytes = List<int>.filled(1800, 2);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/play.m3u8') {
          req.response.headers.contentType =
              ContentType('application', 'vnd.apple.mpegurl');
          req.response.write('#EXTM3U\n'
              '#EXT-X-VERSION:3\n'
              '#EXT-X-TARGETDURATION:10\n'
              '#EXT-X-MEDIA-SEQUENCE:0\n'
              '#EXTINF:10.0,\n'
              'main/seg1.ts\n'
              '#EXT-X-DISCONTINUITY\n'
              '#EXTINF:2.0,\n'
              'ad/seg1.ts\n'
              '#EXT-X-ENDLIST\n');
        } else if (path == '/main/seg1.ts') {
          req.response.add(mainBytes);
        } else if (path == '/ad/seg1.ts') {
          req.response.add(adBytes);
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });
      final dir = await Directory.systemTemp.createTemp('jianju_md_hls_');
      try {
        final dest = File('${dir.path}/episode.ts');
        final written = await MediaDownloader.download(
          url: 'http://127.0.0.1:${server.port}/play.m3u8',
          dest: dest,
          isCancelled: () => false,
          onProgress: (_, _) {},
        );
        expect(written, mainBytes.length);
        expect(await dest.length(), mainBytes.length);
        final bytes = await dest.readAsBytes();
        expect(bytes.every((b) => b == 1), isTrue);
      } finally {
        await server.close(force: true);
        await dir.delete(recursive: true);
      }
    });
  });
}
