import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../constants/app_constants.dart';

/// 单条字幕的翻译结果
class SubtitleTranslation {
  /// 原文字幕（去首尾空白后的入参）
  final String original;

  /// 译文（失败时回退为原文）
  final String translated;

  /// 接口自动识别出的源语言 code（跳过网络时为目标语言，识别失败为空串）
  final String detectedLang;

  /// 命中本地内存缓存
  final bool fromCache;

  /// 源语言已是目标语言（启发式判定），未发网络请求
  final bool skipped;

  /// 翻译失败（网络不通 / 接口限流），translated 为原文兜底
  final bool failed;

  const SubtitleTranslation({
    required this.original,
    required this.translated,
    this.detectedLang = '',
    this.fromCache = false,
    this.skipped = false,
    this.failed = false,
  });
}

/// 翻译请求抽象（测试注入假接口，避免联网）
typedef GtxFetcher = Future<dynamic> Function(String text, String targetLang);

/// 字幕翻译服务：Google 免费公共翻译端点（`client=gtx`），`sl=auto` 自动识别
/// 源语言后译成设置页所选目标语言。
///
/// - 启发式快通道：文本已是目标语言（如目标中文、字幕也是中文）时零请求
/// - 结果按「目标语言|原文」做内存 LRU 缓存，同一句重复出现零延迟
/// - 相邻请求 250ms 节流 + 同句在途去重，避免短字幕刷接口被限流
/// - 任何失败都回退为原文（`failed=true`），绝不打断播放
class SubtitleTranslationService {
  SubtitleTranslationService({GtxFetcher? fetcher})
      : _fetcher = fetcher ?? _fetchGtx;

  /// 播放页全局单例（缓存跨集复用）
  static final SubtitleTranslationService instance =
      SubtitleTranslationService();

  static const String _endpoint =
      'https://translate.googleapis.com/translate_a/single';

  /// 内存缓存上限（超出按插入序淘汰最早的）
  static const int _maxCacheEntries = 400;

  /// 相邻两次接口请求的最小间隔
  static const Duration _minRequestInterval = Duration(milliseconds: 250);

  final GtxFetcher _fetcher;
  final Map<String, SubtitleTranslation> _cache = <String, SubtitleTranslation>{};
  final Map<String, Future<SubtitleTranslation>> _inflight =
      <String, Future<SubtitleTranslation>>{};
  DateTime? _lastCallAt;

  // ==================== 对外入口 ====================

  /// 翻译一条字幕（永不抛错：失败返回原文 + `failed=true`）
  Future<SubtitleTranslation> translate(String text, String targetLang) async {
    final src = text.trim();
    if (src.isEmpty) {
      return SubtitleTranslation(original: text, translated: text, skipped: true);
    }
    if (!AppConstants.subtitleLangLabels.containsKey(targetLang)) {
      targetLang = AppConstants.defaultSubtitleTargetLang;
    }
    final key = '$targetLang\u0001$src';

    // 缓存命中（LRU 触达：移出再插回队尾）
    final hit = _cache.remove(key);
    if (hit != null) {
      _cache[key] = hit;
      return SubtitleTranslation(
        original: hit.original,
        translated: hit.translated,
        detectedLang: hit.detectedLang,
        fromCache: true,
        skipped: hit.skipped,
        failed: hit.failed,
      );
    }

    // 已是目标语言：不发请求
    if (looksAlreadyTargetLanguage(src, targetLang)) {
      final r = SubtitleTranslation(
        original: src,
        translated: src,
        detectedLang: targetLang,
        skipped: true,
      );
      _put(key, r);
      return r;
    }

    // 同句在途请求去重（多行字幕/快速换句场景）
    final pending = _inflight[key];
    if (pending != null) return pending;
    final future = _request(src, targetLang, key);
    _inflight[key] = future;
    try {
      return await future;
    } finally {
      _inflight.remove(key);
    }
  }

  // ==================== 请求与解析 ====================

  Future<SubtitleTranslation> _request(
      String src, String targetLang, String key) async {
    final last = _lastCallAt;
    if (last != null) {
      final wait = _minRequestInterval - DateTime.now().difference(last);
      if (wait > Duration.zero) await Future<void>.delayed(wait);
    }
    _lastCallAt = DateTime.now();
    try {
      final data = await _fetcher(src, targetLang);
      final translated = parseTranslated(data);
      if (translated == null) throw Exception('响应解析失败');
      final detected = detectedLangOf(data);
      // 接口判定无需翻译（原文即译文）：按 skipped 处理，避免播放页
      // 「原文 + 一模一样的译文」双行重复
      if (translated.trim() == src) {
        final skip = SubtitleTranslation(
          original: src,
          translated: src,
          detectedLang: detected.isEmpty ? targetLang : detected,
          skipped: true,
        );
        _put(key, skip);
        return skip;
      }
      final r = SubtitleTranslation(
        original: src,
        translated: translated,
        detectedLang: detected,
      );
      _put(key, r);
      debugPrint('[SUB] ${r.detectedLang.isEmpty ? "?" : r.detectedLang}'
          ' -> $targetLang: ${_clip(src)} => ${_clip(translated)}');
      return r;
    } catch (e) {
      debugPrint('[SUB] 翻译失败（回退原文）: $e');
      return SubtitleTranslation(original: src, translated: src, failed: true);
    }
  }

  /// 默认请求：gtx 免费端点（与 translate.googleapis.com 网页版同源）
  static Future<dynamic> _fetchGtx(String text, String targetLang) async {
    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 12),
      responseType: ResponseType.json,
      validateStatus: (code) => code != null && code < 500,
    ));
    final resp = await dio.get<dynamic>(
      _endpoint,
      queryParameters: <String, dynamic>{
        'client': 'gtx',
        'sl': 'auto', // 源语言自动识别
        'tl': targetLang,
        'dt': 't',
        'q': text,
      },
    );
    final status = resp.statusCode ?? 0;
    if (status != 200) throw Exception('HTTP $status');
    return resp.data;
  }

  /// 解析 gtx 响应的译文段（`[[["译文","原文",...],...], null, "en", ...]`）
  static String? parseTranslated(dynamic data) {
    final decoded = _decode(data);
    if (decoded is! List || decoded.isEmpty) return null;
    final segs = decoded[0];
    if (segs is! List) return null;
    final buf = StringBuffer();
    for (final s in segs) {
      if (s is List && s.isNotEmpty && s[0] is String) {
        buf.write(s[0] as String);
      }
    }
    final out = buf.toString();
    return out.isEmpty ? null : out;
  }

  /// 解析 gtx 响应里的自动识别源语言 code（下标 2）
  static String detectedLangOf(dynamic data) {
    final decoded = _decode(data);
    if (decoded is List && decoded.length > 2 && decoded[2] is String) {
      return decoded[2] as String;
    }
    return '';
  }

  static dynamic _decode(dynamic data) {
    if (data is String) {
      try {
        return jsonDecode(data);
      } catch (_) {
        return null;
      }
    }
    return data;
  }

  // ==================== 启发式：已是目标语言判定 ====================

  /// 文本主文字系统是否已是目标语言（用于跳过无意义的网络请求）。
  ///
  /// 规则只在「文字系统可明确区分」时下结论：中/日/韩/俄/泰/阿按字符占比，
  /// 英语按「字母全部为 a-z」；法/德/西等拉丁语言与英文难区分，一律请求接口。
  /// 无字母文本（纯数字/标点）视为无需翻译。
  static bool looksAlreadyTargetLanguage(String text, String targetLang) {
    var letters = 0; // 参与判定的字母总数（数字/空白/标点不计）
    var han = 0;
    var kana = 0;
    var hangul = 0;
    var ascii = 0;
    var cyrillic = 0;
    var arabic = 0;
    var thai = 0;
    for (final r in text.runes) {
      if (r <= 0x20) continue; // 空白
      if (r >= 0x30 && r <= 0x39) continue; // 数字
      if ((r >= 0x41 && r <= 0x5A) || (r >= 0x61 && r <= 0x7A)) {
        letters++;
        ascii++;
        continue;
      }
      if ((r >= 0x3040 && r <= 0x30FF) ||
          (r >= 0x31F0 && r <= 0x31FF) ||
          (r >= 0xFF66 && r <= 0xFF9F)) {
        letters++;
        kana++;
        continue;
      }
      if ((r >= 0xAC00 && r <= 0xD7AF) || (r >= 0x1100 && r <= 0x11FF)) {
        letters++;
        hangul++;
        continue;
      }
      if ((r >= 0x4E00 && r <= 0x9FFF) ||
          (r >= 0x3400 && r <= 0x4DBF) ||
          (r >= 0xF900 && r <= 0xFAFF)) {
        letters++;
        han++;
        continue;
      }
      if (r >= 0x0400 && r <= 0x04FF) {
        letters++;
        cyrillic++;
        continue;
      }
      if (r >= 0x0600 && r <= 0x06FF) {
        letters++;
        arabic++;
        continue;
      }
      if (r >= 0x0E00 && r <= 0x0E7F) {
        letters++;
        thai++;
        continue;
      }
      if (_isPunctOrSymbol(r)) continue; // 标点/符号不参与判定
      letters++; // 其他文字（拉丁扩展/希腊文等）
    }
    if (letters == 0) return true; // 纯数字/标点：无内容可译

    bool majority(int n) => n > 0 && n * 2 >= letters;
    switch (targetLang) {
      case 'zh-CN':
      case 'zh-TW':
        return majority(han);
      case 'ja':
        // 日文几乎必含假名；只含汉字的多为中文，不能跳过
        return kana > 0 && (kana + han) * 2 >= letters;
      case 'ko':
        return majority(hangul);
      case 'ru':
        return majority(cyrillic);
      case 'th':
        return majority(thai);
      case 'ar':
        return majority(arabic);
      case 'en':
        // 纯 ASCII 字母串按英文处理（带 é/ü/ñ 的交给接口识别）
        return ascii == letters;
      default:
        return false;
    }
  }

  // ==================== 内部工具 ====================

  void _put(String key, SubtitleTranslation value) {
    _cache.remove(key);
    _cache[key] = value;
    while (_cache.length > _maxCacheEntries) {
      _cache.remove(_cache.keys.first);
    }
  }

  static String _clip(String s) =>
      s.length > 30 ? '${s.substring(0, 30)}…' : s;

  /// 标点/符号：不计入「文字系统」判定（字母、数字、空白在主循环里
  /// 已先行处理，走到这里时 ASCII 剩余的必是标点）
  static bool _isPunctOrSymbol(int r) {
    if (r < 0x80) return true;
    if (r >= 0x2000 && r <= 0x206F) return true; // 一般标点与符号
    if (r >= 0x2190 && r <= 0x2BFF) return true; // 箭头/数学符号
    if (r >= 0x2E00 && r <= 0x2E7F) return true; // 增补标点
    if (r >= 0x3000 && r <= 0x303F) return true; // CJK 标点（。、「」…）
    if (r >= 0xFE10 && r <= 0xFE1F) return true; // 竖排标点
    if (r >= 0xFF01 && r <= 0xFF0F) return true; // 全角标点 ！-／
    if (r >= 0xFF1A && r <= 0xFF20) return true; // 全角标点 ：-＠
    if (r >= 0xFF3B && r <= 0xFF40) return true; // 全角标点 ［-｀
    if (r >= 0xFF5B && r <= 0xFF65) return true; // 全角标点 ｝-･
    return false;
  }
}
