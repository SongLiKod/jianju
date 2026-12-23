import 'dart:convert';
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

    test('HLS AES-128 加密分片按媒体序号默认 IV 解密', () async {
      const keyHex = '00112233445566778899aabbccddeeff';
      final keyBytes = [
        for (var i = 0; i < 16; i++)
          int.parse(keyHex.substring(i * 2, i * 2 + 2), radix: 16)
      ];
      const cipherB64 =
          'ZFtrB17f6+lttPmQ1ZFHiiZQZB+CDtJRc9Pelri1MZOR3ByygnMbH2+7CdhByL4RpZo/Wrw+qE1MzvE9Tid2OSQNgkKk44qSsruh9d+ROO/AHXVUGndNmgZxZyo/bHaNk18X4sTP/UkFp462UoEEt2+YewQOts7GToV+ab1SEibMKxP3SoES9sqC+9lC+R2VqAOAtYmShLrA/Hs4QW9gJmVvedXjrOCJpW20Q1nTJgIAkTutXJ3QfLPE2Kzk1kwP4nI2xnfNdBrRJvfErlEy4E4M1L8U8AgmLhUwXVyRV8h4fif25EYr1PNcyV3VdSCfuJkGh2FkXy3dPQ+q8nCwfbx5tIFNYu/MMEajKd/6XVGkSscXB9MZgG/CdGDxFvnKW+oU3z1IVb0BjoEN8Fjmc1THUxhGfXWM37BGpmr16/RY7gJ6og5/tPt5s6mdFA7qji5xgn6YR876ifCVPhb6xUqFx9VcVrs1W03cRlZPldgiEcWDIaT5cDktRSRUTzTXTZAfTiTqwr3KJ5vTHX6H+3nLYhjx7lWe13Xj6lEZ52/K7Uo/NARdfx/6wpwJBVOeAz81nE6ehfFF3mI/msauoTCjlkPY8SVzWFLq1yU4ZRtZga3OlX9iF9PKtXS0SbAm2gXsVDz8wcqPw6fWqteVdTQqK3kBVScTdXUv+Z0D5SZTrMHHcV6NZS4X+fvr0vGDco4elekNU/lL4cQHdUSMX/G0pf7xJF+pIGMD5drJ4S6wvF2Ii/0FdSuoAOVEXFBLyPLjC0cuJHSHT4Rf/8MEvFmTf6N3jPI6+t8Iqg1UMDSDKFpzUNVuvl00wxp975Vj1UZgK04PCrOdslpRJl8UOxzHiLUrENemhNXZ9ssMERd3TcOIQz3rib1WQafz7h64c1+ytFGopNHU9/xSYNpNfJa2XMY0CzRkbzSJUeytbXSNz1fsRYU9CiW7aEqkeLhuvkPAmU6jC7Q8XYzzyqoE5FeYXCBq5kRiNrkcfnB5A/dNDUnrSAdQ6vBeYqaaWz24GvTcLlH9qz6Xubh/vAnvv7xCpUi+YcLaibqoxhYuHWxhaxNxNWBesib4yhmL4LosyytFBWw90RSKbasqm/rJHolKoSgdx1bRoT8IavPBpH/tYCKWofWWgiq6OsjMe77IUFvvg+wFglBPlODrD28T7Bw9pKU8J2wIJg++iMS8rvbCY2YHPz8Y5uX49iUaSsoLczTVQGvfMlQ335yOEuoJKnI84Op2k8fJ7RaU1aC/3xKILFg4AqXMhyPzsy+Ja1+2vglWhWAnhDBbqb480ZTh4QoLmUmuPA3yHnVrXqMlimyO0kMrVUUHUJPEE+E2WwWjXV5i6tCa3p8rzz0BYpEnZnhwIdHafIHvkV9hIKEsX2M=';
      final cipher = base64Decode(cipherB64);
      final plain = List<int>.generate(1024, (i) => (i * 3) % 256);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final path = req.uri.path;
        if (path == '/enc.m3u8') {
          req.response.headers
              .set(HttpHeaders.contentTypeHeader, 'application/vnd.apple.mpegurl');
          req.response.write('#EXTM3U\n'
              '#EXT-X-VERSION:3\n'
              '#EXT-X-TARGETDURATION:10\n'
              '#EXT-X-MEDIA-SEQUENCE:7\n'
              '#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n'
              '#EXTINF:10.0,\n'
              'seg.ts\n'
              '#EXT-X-ENDLIST\n');
        } else if (path == '/key.bin') {
          req.response.headers.contentType = ContentType('application', 'octet-stream');
          req.response.add(keyBytes);
        } else if (path == '/seg.ts') {
          req.response.add(cipher);
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });
      final dir = await Directory.systemTemp.createTemp('jianju_md_aes_');
      try {
        final dest = File('${dir.path}/episode.ts');
        final written = await MediaDownloader.download(
          url: 'http://127.0.0.1:${server.port}/enc.m3u8',
          dest: dest,
          isCancelled: () => false,
          onProgress: (_, _) {},
        );
        expect(written, plain.length);
        final bytes = await dest.readAsBytes();
        expect(bytes.length, plain.length);
        expect(bytes, orderedEquals(plain));
      } finally {
        await server.close(force: true);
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
