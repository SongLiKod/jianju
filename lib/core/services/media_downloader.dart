import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../constants/app_constants.dart';
import 'aes128.dart';
import 'line_quality.dart';
import 'play_headers.dart';
import 'settings_service.dart';

/// 离线下载被用户取消（内部信号，调用方据此清理半截文件）
class DownloadCancelledException implements Exception {
  const DownloadCancelledException();

  @override
  String toString() => '下载已取消';
}

/// 单集下载引擎（直链 MP4 / HLS m3u8 通用）
///
/// 与跨集预缓存（[PrebufferService]）共用同一套「去广告」判据与请求头：
/// - 直链：整文件顺序写入临时 `.part`，完成后原子改名为目标文件；
/// - HLS：master 选最高档变体 → 按 `#EXT-X-DISCONTINUITY` 分块，
///   剔除异目录贴片与同目录码率偏离 ≥1.8 倍的广告块 → 逐片下载拼成
///   单个文件（与预缓存同一规则，下载的也是正片、无广告）；
/// - 支持 HLS `METHOD=AES-128` 加密分片（按清单 KEY/IV 或媒体序号 IV
///   解密后去 PKCS7 填充）；其它加密方式给出明确中文错误；
/// - 全流程响应 [isCancelled]，取消或失败会删除半截文件。
///
/// 进度回调参数为 `(已下载字节数, 预估总字节数)`；HLS 总大小在拿到首片后
/// 按时长估算（预估值为 0 表示尚不可知），完成时以实际写入字节为准。
class MediaDownloader {
  MediaDownloader._();

  /// 单集允许的最小有效体积：过小说明拿到的是错误页/空内容
  static const int minValidBytes = 1024;

  static Future<int> download({
    required String url,
    required File dest,
    required bool Function() isCancelled,
    required void Function(int received, int total) onProgress,
  }) async {
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
      throw Exception('无效的下载地址');
    }
    final parent = dest.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    final part = File('${dest.path}.part');
    if (await part.exists()) {
      try {
        await part.delete();
      } catch (_) {}
    }
    try {
      final written = _isHls(uri)
          ? await _downloadHls(
              url: url,
              part: part,
              isCancelled: isCancelled,
              onProgress: onProgress,
            )
          : await _downloadDirect(
              url: url,
              part: part,
              isCancelled: isCancelled,
              onProgress: onProgress,
            );
      if (written < minValidBytes) {
        throw Exception('下载内容无效（${written}B）');
      }
      if (!await part.exists()) {
        throw Exception('下载文件写入失败');
      }
      if (await dest.exists()) {
        try {
          await dest.delete();
        } catch (_) {}
      }
      await part.rename(dest.path);
      return written;
    } finally {
      try {
        if (await part.exists()) await part.delete();
      } catch (_) {}
    }
  }

  static bool _isHls(Uri uri) => uri.path.toLowerCase().endsWith('.m3u8');

  // ==================== 直链 ====================

  static Future<int> _downloadDirect({
    required String url,
    required File part,
    required bool Function() isCancelled,
    required void Function(int received, int total) onProgress,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    IOSink? sink;
    try {
      _checkCancelled(isCancelled);
      final req = await client.getUrl(Uri.parse(url));
      for (final e in PlayHeaders.forUrl(url).entries) {
        req.headers.set(e.key, e.value);
      }
      req.followRedirects = true;
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode != HttpStatus.ok) {
        await resp.drain<void>();
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final mime =
          resp.headers.contentType?.mimeType.toLowerCase() ?? '';
      if (mime.contains('text/html') || mime.contains('application/json')) {
        await resp.drain<void>();
        throw Exception('响应内容不是视频（$mime）');
      }
      final declared = resp.headers.contentLength;
      final total = declared > 0 ? declared : 0;
      sink = part.openWrite();
      var written = 0;
      onProgress(0, total);
      await for (final chunk in resp.timeout(const Duration(seconds: 30))) {
        _checkCancelled(isCancelled);
        sink.add(chunk);
        written += chunk.length;
        onProgress(written, total > 0 ? total : 0);
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (written <= 0) throw Exception('下载内容为空');
      debugPrint('[DL] 直链下载完成 ${_fmt(written)}');
      return written;
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      client.close(force: true);
    }
  }

  // ==================== HLS ====================

  static Future<int> _downloadHls({
    required String url,
    required File part,
    required bool Function() isCancelled,
    required void Function(int received, int total) onProgress,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    IOSink? sink;
    try {
      _checkCancelled(isCancelled);
      final hdrs = PlayHeaders.forUrl(url);
      var listUrl = url;
      var body = '';
      final preferQuality = _qualityFirst();
      for (var hop = 0; hop < 3; hop++) {
        _checkCancelled(isCancelled);
        body = await _fetchText(listUrl, client, hdrs, isCancelled);
        if (!body.contains('#EXTM3U')) {
          throw Exception('播放清单格式异常');
        }
        final variant = _pickVariant(body, preferQuality);
        if (variant == null) break;
        listUrl = Uri.parse(listUrl).resolve(variant).toString();
      }
      if (!body.contains('#EXT-X-ENDLIST')) {
        throw Exception('非点播流（缺 ENDLIST），暂不支持下载');
      }

      final base = Uri.parse(listUrl);
      final initUrl = _mapUri(body, base);
      final entries = _parseSegments(body, base);
      if (entries.isEmpty) throw Exception('播放清单无分片');

      // 按 discontinuity 分块（与预缓存同一去广告规则）
      final chunks = <List<_HlsSeg>>[];
      var current = <_HlsSeg>[];
      for (final e in entries) {
        if (e.startsBlock) {
          if (current.isNotEmpty) {
            chunks.add(current);
            current = <_HlsSeg>[];
          }
        }
        current.add(_HlsSeg(e.url, e.dur, e.key, e.sequence));
      }
      if (current.isNotEmpty) chunks.add(current);
      if (chunks.isEmpty) throw Exception('播放清单无分片');

      final stripAds = _stripAds();
      final mainDir = _mainDirOf(chunks);
      final baseChunk = _largestChunkIn(chunks, mainDir) ?? chunks.first;
      final baseSegs = baseChunk;
      final baseIndex = chunks.indexOf(baseChunk);
      final kept = <_HlsSeg>[];
      var removed = 0;
      for (var ci = 0; ci < chunks.length; ci++) {
        final chunk = chunks[ci];
        if (chunk.isEmpty) continue;
        if (stripAds && _dirOf(chunk.first.url) != mainDir) {
          removed += chunk.length;
          continue;
        }
        if (stripAds &&
            ci != baseIndex &&
            await _isAdBlock(client, hdrs, baseSegs, chunk, isCancelled)) {
          removed += chunk.length;
          continue;
        }
        kept.addAll(chunk);
        _checkCancelled(isCancelled);
      }
      if (kept.isEmpty) throw Exception('去广告后无可下载分片');

      final totalDur = kept.fold<double>(0, (sum, s) => sum + s.dur);
      debugPrint('[DL] HLS 分片 ${kept.length} 片'
          '${removed > 0 ? '（剔除广告 $removed 片）' : ''}');

      sink = part.openWrite();
      var written = 0;
      var initBytes = 0;
      var mediaWritten = 0;
      var doneDur = 0.0;
      int? estimatedTotal;
      if (initUrl != null) {
        _checkCancelled(isCancelled);
        final init =
            await _fetchBytes(initUrl, client, hdrs, isCancelled);
        sink.add(init);
        initBytes = init.length;
        written += initBytes;
        onProgress(written, 0);
      }
      for (var i = 0; i < kept.length; i++) {
        _checkCancelled(isCancelled);
        final seg = kept[i];
        final raw = await _fetchBytes(seg.url, client, hdrs, isCancelled);
        final bytes = await _decryptSegment(
          bytes: raw,
          key: seg.key,
          sequence: seg.sequence,
          client: client,
          hdrs: hdrs,
          isCancelled: isCancelled,
        );
        sink.add(bytes);
        written += bytes.length;
        mediaWritten += bytes.length;
        if (seg.dur > 0) doneDur += seg.dur;
        if (totalDur > 0 && doneDur > 0) {
          estimatedTotal =
              initBytes + (mediaWritten / doneDur * totalDur).round();
        }
        final est = estimatedTotal;
        final total = est == null ? 0 : (est < written ? written : est);
        onProgress(written, total);
        if (i % 10 == 9) {
          debugPrint('[DL] HLS 分片 ${i + 1}/${kept.length} ${_fmt(written)}');
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (written <= 0) throw Exception('下载内容为空');
      debugPrint('[DL] HLS 下载完成 ${_fmt(written)}');
      return written;
    } finally {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      client.close(force: true);
    }
  }

  static void _checkCancelled(bool Function() isCancelled) {
    if (isCancelled()) throw const DownloadCancelledException();
  }

  static bool _stripAds() {
    try {
      return SettingsService.stripAds;
    } catch (_) {
      return AppConstants.defaultStripAds;
    }
  }

  static bool _qualityFirst() {
    try {
      return SettingsService.lineQualityFirst;
    } catch (_) {
      return AppConstants.defaultLineQualityFirst;
    }
  }

  static String? _pickVariant(String body, bool preferQuality) {
    if (!body.contains('#EXT-X-STREAM-INF')) return null;
    if (preferQuality) {
      final best = LineQuality.pickBestVariant(body);
      if (best != null) return best;
    }
    for (final raw in body.split('\n')) {
      final l = raw.trim();
      if (l.isEmpty || l.startsWith('#')) continue;
      return l;
    }
    return null;
  }

  /// `#EXT-X-MAP:URI="..."`（fMP4 初始化段）绝对地址
  static String? _mapUri(String body, Uri base) {
    for (final raw in body.split('\n')) {
      final l = raw.trim();
      if (!l.toUpperCase().startsWith('#EXT-X-MAP')) continue;
      final m = RegExp(r'URI="([^"]+)"').firstMatch(l);
      if (m == null || m.group(1)!.isEmpty) continue;
      try {
        return base.resolve(m.group(1)!).toString();
      } catch (_) {}
    }
    return null;
  }

  static Map<String, String> _parseAttrList(String line) {
    final idx = line.indexOf(':');
    final raw = idx >= 0 ? line.substring(idx + 1) : '';
    final out = <String, String>{};
    final re = RegExp(r'([A-Za-z0-9-]+)\s*=\s*("[^"]*"|[^,]*)');
    for (final m in re.allMatches(raw)) {
      final key = m.group(1)!.toUpperCase();
      var value = (m.group(2) ?? '').trim();
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
        value = value.substring(1, value.length - 1);
      }
      out[key] = value;
    }
    return out;
  }

  static Uint8List _parseIv(String raw) {
    var hex = raw.trim();
    if (hex.toLowerCase().startsWith('0x')) hex = hex.substring(2);
    if (hex.isEmpty || hex.length > 32) {
      throw Exception('加密清单 IV 无效：$raw');
    }
    if (hex.length < 32) hex = hex.padLeft(32, '0');
    final out = Uint8List(16);
    for (var i = 0; i < 16; i++) {
      final v = int.tryParse(hex.substring(i * 2, i * 2 + 2), radix: 16);
      if (v == null) throw Exception('加密清单 IV 无效：$raw');
      out[i] = v;
    }
    return out;
  }

  static _HlsKey? _parseKey(String line, Uri base) {
    final attrs = _parseAttrList(line);
    final method = (attrs['METHOD'] ?? '').toUpperCase();
    if (method.isEmpty || method == 'NONE') return null;
    final uriRaw = attrs['URI'];
    String? uri;
    if (uriRaw != null && uriRaw.isNotEmpty) {
      try {
        uri = base.resolve(uriRaw).toString();
      } catch (_) {
        uri = uriRaw;
      }
    }
    final ivRaw = attrs['IV'];
    final iv =
        (ivRaw != null && ivRaw.isNotEmpty) ? _parseIv(ivRaw) : null;
    return _HlsKey(method: method, uri: uri, iv: iv);
  }

  static List<_HlsEntry> _parseSegments(String body, Uri base) {
    final lines = body.split('\n');
    var mediaSeq = 0;
    for (final raw in lines) {
      final l = raw.trim();
      if (l.toUpperCase().startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        final v = int.tryParse(l.substring(l.indexOf(':') + 1).trim());
        if (v != null && v >= 0) mediaSeq = v;
        break;
      }
    }
    final out = <_HlsEntry>[];
    double? dur;
    var startsBlock = false;
    _HlsKey? currentKey;
    var seq = mediaSeq;
    for (final raw in lines) {
      final l = raw.trim();
      if (l.isEmpty) continue;
      if (l.startsWith('#')) {
        final up = l.toUpperCase();
        if (up.startsWith('#EXTINF')) {
          final m = RegExp(r'#EXTINF:\s*([\d.]+)').firstMatch(l);
          dur = m == null ? null : double.tryParse(m.group(1)!);
        } else if (up == '#EXT-X-DISCONTINUITY' ||
            up.startsWith('#EXT-X-DISCONTINUITY ')) {
          startsBlock = true;
        } else if (up.startsWith('#EXT-X-KEY:')) {
          currentKey = _parseKey(l, base);
        }
        continue;
      }
      String abs;
      try {
        abs = base.resolve(l).toString();
      } catch (_) {
        continue;
      }
      out.add(_HlsEntry(abs, dur ?? 0, startsBlock, currentKey, seq));
      seq++;
      dur = null;
      startsBlock = false;
    }
    return out;
  }

  static final Map<String, Uint8List> _keyCache = {};

  static Future<Uint8List> _fetchKey(
    String keyUrl,
    HttpClient client,
    Map<String, String> hdrs,
    bool Function() isCancelled,
  ) async {
    final cached = _keyCache[keyUrl];
    if (cached != null) return cached;
    _checkCancelled(isCancelled);
    final req = await client.getUrl(Uri.parse(keyUrl));
    for (final e in hdrs.entries) {
      req.headers.set(e.key, e.value);
    }
    final resp = await req.close().timeout(const Duration(seconds: 15));
    if (resp.statusCode != HttpStatus.ok) {
      await resp.drain<void>();
      throw Exception('加密密钥获取失败（HTTP ${resp.statusCode}）');
    }
    final bytes = <int>[];
    await for (final chunk in resp) {
      _checkCancelled(isCancelled);
      bytes.addAll(chunk);
      if (bytes.length > 64) break;
    }
    Uint8List key;
    if (bytes.length == 16) {
      key = Uint8List.fromList(bytes);
    } else if (bytes.length == 32) {
      // 少数站点直接返回 32 位十六进制文本密钥
      try {
        final text = utf8.decode(bytes);
        key = Uint8List(16);
        for (var i = 0; i < 16; i++) {
          key[i] = int.parse(text.substring(i * 2, i * 2 + 2), radix: 16);
        }
      } catch (_) {
        throw Exception('加密密钥格式异常（32B 非十六进制）');
      }
    } else {
      throw Exception('加密密钥长度异常（${bytes.length}B）');
    }
    if (_keyCache.length > 64) _keyCache.clear();
    _keyCache[keyUrl] = key;
    return key;
  }

  static Uint8List _sequenceIv(int sequence) {
    final iv = Uint8List(16);
    var v = sequence;
    for (var i = 15; i >= 0 && v > 0; i--) {
      iv[i] = v & 0xff;
      v >>= 8;
    }
    return iv;
  }

  static Future<List<int>> _decryptSegment({
    required List<int> bytes,
    required _HlsKey? key,
    required int sequence,
    required HttpClient client,
    required Map<String, String> hdrs,
    required bool Function() isCancelled,
  }) async {
    if (key == null) return bytes;
    if (!key.isAes128) {
      throw Exception('该集为加密视频流（${key.method}），暂不支持离线下载');
    }
    final keyUri = key.uri;
    if (keyUri == null || keyUri.isEmpty) {
      throw Exception('加密清单缺少密钥地址，无法离线下载');
    }
    final aesKey = await _fetchKey(keyUri, client, hdrs, isCancelled);
    final iv = key.iv ?? _sequenceIv(sequence);
    _checkCancelled(isCancelled);
    Uint8List plain;
    try {
      plain = Aes128.stripPkcs7(Aes128.decryptCbc(aesKey, iv, bytes));
    } catch (e) {
      throw Exception('视频分片解密失败：$e');
    }
    _checkCancelled(isCancelled);
    return plain;
  }

  static String _dirOf(String abs) {
    final u = Uri.parse(abs);
    final p = u.path;
    return '${u.origin}${p.substring(0, p.lastIndexOf('/') + 1)}';
  }

  static String _mainDirOf(List<List<_HlsSeg>> chunks) {
    final durByDir = <String, double>{};
    for (final chunk in chunks) {
      if (chunk.isEmpty) continue;
      final dir = _dirOf(chunk.first.url);
      var sum = 0.0;
      for (final s in chunk) {
        sum += s.dur;
      }
      durByDir[dir] = (durByDir[dir] ?? 0) + sum;
    }
    var main = '';
    var best = -1.0;
    for (final e in durByDir.entries) {
      if (e.value > best) {
        best = e.value;
        main = e.key;
      }
    }
    if (main.isEmpty && chunks.isNotEmpty && chunks.first.isNotEmpty) {
      return _dirOf(chunks.first.first.url);
    }
    return main;
  }

  static List<_HlsSeg>? _largestChunkIn(
      List<List<_HlsSeg>> chunks, String mainDir) {
    List<_HlsSeg>? best;
    for (final c in chunks) {
      if (c.isEmpty || _dirOf(c.first.url) != mainDir) continue;
      if (best == null || c.length > best.length) best = c;
    }
    return best;
  }

  static final Map<String, bool> _adVerdict = <String, bool>{};

  static Future<bool> _isAdBlock(
    HttpClient client,
    Map<String, String> hdrs,
    List<_HlsSeg> base,
    List<_HlsSeg> cand,
    bool Function() isCancelled,
  ) async {
    if (base.isEmpty || cand.isEmpty) return false;
    final key = cand.first.url;
    final hit = _adVerdict[key];
    if (hit != null) return hit;
    try {
      final rates = await Future.wait([
        _medianRate(base, client, hdrs),
        _medianRate(cand, client, hdrs),
      ]).timeout(const Duration(seconds: 6),
          onTimeout: () => const <double?>[null, null]);
      _checkCancelled(isCancelled);
      final b = rates[0];
      final c = rates[1];
      if (b == null || c == null) return false;
      final verdict = isAdRate(b, c);
      if (_adVerdict.length > 512) _adVerdict.clear();
      _adVerdict[key] = verdict;
      return verdict;
    } catch (_) {
      if (isCancelled()) rethrow;
      return false;
    }
  }

  static Future<int?> _probeSize(
      String url, HttpClient client, Map<String, String> hdrs) async {
    try {
      final req = await client.getUrl(Uri.parse(url));
      for (final e in hdrs.entries) {
        req.headers.set(e.key, e.value);
      }
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final sc = resp.statusCode;
      int? total;
      if (sc == HttpStatus.partialContent) {
        final cr = resp.headers.value(HttpHeaders.contentRangeHeader);
        final m =
            cr == null ? null : RegExp(r'/(\d+)\s*$').firstMatch(cr.trim());
        if (m != null) total = int.parse(m.group(1)!);
      } else if (sc == HttpStatus.ok && resp.contentLength > 0) {
        total = resp.contentLength;
      }
      await resp.drain<void>();
      return total;
    } catch (_) {
      return null;
    }
  }

  static Future<double?> _medianRate(
      List<_HlsSeg> segs, HttpClient client, Map<String, String> hdrs) async {
    if (segs.isEmpty) return null;
    List<_HlsSeg> pick;
    if (segs.length <= 8) {
      pick = segs;
    } else {
      pick = <_HlsSeg>[];
      for (var i = 0; i < 8; i++) {
        pick.add(segs[(i * (segs.length - 1) / 7).round()]);
      }
    }
    final rates = await Future.wait(pick.map((s) async {
      if (s.dur <= 0) return null;
      final total = await _probeSize(s.url, client, hdrs);
      if (total == null || total <= 0) return null;
      return total / s.dur;
    }));
    if (rates.any((r) => r == null) || rates.isEmpty) return null;
    final ok = rates.whereType<double>().toList()..sort();
    return ok[ok.length ~/ 2];
  }

  /// 码率判据（与预缓存一致）：偏离基准 ≥1.8 倍即判广告
  @visibleForTesting
  static bool isAdRate(double baseRate, double candRate) =>
      candRate > baseRate * 1.8 || candRate < baseRate / 1.8;

  static Future<String> _fetchText(String url, HttpClient client,
      Map<String, String> headers, bool Function() isCancelled) async {
    Object? last;
    for (var t = 0; t < 3; t++) {
      try {
        _checkCancelled(isCancelled);
        final req = await client.getUrl(Uri.parse(url));
        for (final e in headers.entries) {
          req.headers.set(e.key, e.value);
        }
        final resp = await req.close().timeout(const Duration(seconds: 20));
        if (resp.statusCode != HttpStatus.ok) {
          await resp.drain<void>();
          throw HttpException('HTTP ${resp.statusCode}');
        }
        final sb = StringBuffer();
        await for (final c in resp) {
          _checkCancelled(isCancelled);
          sb.write(utf8.decode(c, allowMalformed: true));
        }
        return sb.toString();
      } on DownloadCancelledException {
        rethrow;
      } catch (e) {
        last = e;
        if (t < 2) await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    throw last ?? Exception('播放清单下载失败');
  }

  static Future<List<int>> _fetchBytes(String url, HttpClient client,
      Map<String, String> headers, bool Function() isCancelled) async {
    Object? last;
    for (var t = 0; t < 5; t++) {
      try {
        _checkCancelled(isCancelled);
        final builder = BytesBuilder(copy: false);
        var got = 0;
        for (var round = 0; round < 8; round++) {
          _checkCancelled(isCancelled);
          final req = await client.getUrl(Uri.parse(url));
          for (final e in headers.entries) {
            req.headers.set(e.key, e.value);
          }
          if (got > 0) {
            req.headers.set(HttpHeaders.rangeHeader, 'bytes=$got-');
          }
          final resp = await req.close().timeout(const Duration(seconds: 25));
          final sc = resp.statusCode;
          if (sc != HttpStatus.ok && sc != HttpStatus.partialContent) {
            await resp.drain<void>();
            throw HttpException('HTTP $sc');
          }
          if (sc == HttpStatus.ok && got > 0) {
            throw Exception('续传中收到 200，重试本片');
          }
          var total = -1;
          if (sc == HttpStatus.partialContent) {
            final cr = resp.headers.value(HttpHeaders.contentRangeHeader);
            final m = cr == null
                ? null
                : RegExp(r'^bytes\s+\d+-\d+/(\d+)$').firstMatch(cr.trim());
            if (m == null) throw Exception('206 无完整 Content-Range: $cr');
            total = int.parse(m.group(1)!);
          }
          await for (final c in resp) {
            _checkCancelled(isCancelled);
            builder.add(c);
            got += c.length;
          }
          if (total < 0 || got >= total) break;
          if (got == 0) throw Exception('空响应');
        }
        final bytes = builder.takeBytes();
        if (bytes.isEmpty) throw Exception('空分片');
        return bytes;
      } on DownloadCancelledException {
        rethrow;
      } catch (e) {
        last = e;
        debugPrint('[DL] 分片失败(第${t + 1}次) $url → $e');
        if (t < 4) await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    throw last ?? Exception('分片下载失败');
  }

  static String _fmt(int bytes) {
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
}

class _HlsKey {
  /// NONE 不建对象；其余为大写 METHOD（AES-128 / SAMPLE-AES 等）
  final String method;
  final String? uri;
  final Uint8List? iv;

  const _HlsKey({required this.method, this.uri, this.iv});

  bool get isAes128 => method == 'AES-128';
}

class _HlsEntry {
  final String url;
  final double dur;
  final bool startsBlock;
  final _HlsKey? key;
  final int sequence;

  const _HlsEntry(
      this.url, this.dur, this.startsBlock, this.key, this.sequence);
}

class _HlsSeg {
  final String url;
  final double dur;
  final _HlsKey? key;
  final int sequence;

  const _HlsSeg(this.url, this.dur, this.key, this.sequence);
}
