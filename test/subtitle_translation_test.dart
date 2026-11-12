import 'package:flutter_test/flutter_test.dart';
import 'package:jianju/core/constants/app_constants.dart';
import 'package:jianju/core/services/settings_service.dart';
import 'package:jianju/core/services/storage_service.dart';
import 'package:jianju/core/services/subtitle_translation_service.dart';
import 'package:jianju/core/state/settings_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 字幕翻译：gtx 响应解析 / 目标语言启发式 / 缓存与失败兜底 / 设置持久化
/// （全部离线：接口用注入的假 fetcher，不发真实网络请求）
void main() {
  group('gtx 响应解析', () {
    test('字符串响应：取译文段与自动识别的源语言', () {
      const body =
          '[[["你好，世界","Hello world",null,null,10]],null,"en",null,null,null,null,[]]';
      expect(SubtitleTranslationService.parseTranslated(body), '你好，世界');
      expect(SubtitleTranslationService.detectedLangOf(body), 'en');
    });

    test('多段响应：按序拼接', () {
      const body = '[[["早上好，","Good morning,",null,null,10],'
          '["今天天气不错。","nice weather today.",null,null,10]],null,"en"]';
      expect(SubtitleTranslationService.parseTranslated(body),
          '早上好，今天天气不错。');
    });

    test('已解码的 List 输入（dio ResponseType.json）', () {
      final data = [
        [
          ['谢谢', 'thanks', null, null, 10]
        ],
        null,
        'en',
      ];
      expect(SubtitleTranslationService.parseTranslated(data), '谢谢');
      expect(SubtitleTranslationService.detectedLangOf(data), 'en');
    });

    test('非法输入返回 null / 空串', () {
      expect(SubtitleTranslationService.parseTranslated(null), isNull);
      expect(SubtitleTranslationService.parseTranslated('{}'), isNull);
      expect(SubtitleTranslationService.parseTranslated('[]'), isNull);
      expect(SubtitleTranslationService.parseTranslated('not json'), isNull);
      expect(SubtitleTranslationService.detectedLangOf('not json'), isEmpty);
    });
  });

  group('目标语言启发式（已是目标语言则不发请求）', () {
    bool check(String text, String lang) =>
        SubtitleTranslationService.looksAlreadyTargetLanguage(text, lang);

    test('中文目标：中文跳过、英文不跳过', () {
      expect(check('你到底在说什么', 'zh-CN'), isTrue);
      expect(check('你好世界', 'zh-TW'), isTrue);
      expect(check('What did you say', 'zh-CN'), isFalse);
    });

    test('英文目标：纯 ASCII 跳过、含 CJK 不跳过', () {
      expect(check('Good morning', 'en'), isTrue);
      expect(check('OK', 'en'), isTrue);
      expect(check('早上好', 'en'), isFalse);
      expect(check('café', 'en'), isFalse); // 非 ASCII 拉丁文交给接口
    });

    test('日语目标：含假名才跳过（纯汉字按中文处理）', () {
      expect(check('こんにちは', 'ja'), isTrue);
      expect(check('君のことが好きです', 'ja'), isTrue);
      expect(check('你好', 'ja'), isFalse);
    });

    test('韩语 / 俄语目标', () {
      expect(check('안녕하세요', 'ko'), isTrue);
      expect(check('Hello', 'ko'), isFalse);
      expect(check('Привет', 'ru'), isTrue);
      expect(check('Hello', 'ru'), isFalse);
    });

    test('纯数字/标点：无字母可译，视为已是目标语言', () {
      expect(check('12:34 ...', 'zh-CN'), isTrue);
      expect(check('——', 'en'), isTrue);
    });

    test('法语等拉丁语言不做快通道（一律请求接口）', () {
      expect(check('Bonjour le monde', 'fr'), isFalse);
    });
  });

  group('翻译服务（注入假接口）', () {
    test('同一句只请求一次：第二次命中缓存', () async {
      var calls = 0;
      final svc = SubtitleTranslationService(
        fetcher: (text, lang) async {
          calls++;
          return [
            [
              ['你好', 'Hello', null, null, 10]
            ],
            null,
            'en',
          ];
        },
      );
      final a = await svc.translate('Hello', 'zh-CN');
      final b = await svc.translate('Hello', 'zh-CN');
      expect(calls, 1);
      expect(a.translated, '你好');
      expect(a.detectedLang, 'en');
      expect(a.fromCache, isFalse);
      expect(b.fromCache, isTrue);
      expect(b.translated, '你好');
    });

    test('已是目标语言：零请求直接返回原文', () async {
      final svc = SubtitleTranslationService(
        fetcher: (text, lang) async => fail('不应发起网络请求'),
      );
      final r = await svc.translate('这句本来就是中文', 'zh-CN');
      expect(r.skipped, isTrue);
      expect(r.failed, isFalse);
      expect(r.translated, '这句本来就是中文');
    });

    test('接口失败：回退原文且标记 failed，不写入缓存', () async {
      var calls = 0;
      final svc = SubtitleTranslationService(
        fetcher: (text, lang) async {
          calls++;
          throw Exception('HTTP 429');
        },
      );
      final r = await svc.translate('Hello there', 'zh-CN');
      expect(r.failed, isTrue);
      expect(r.translated, 'Hello there');
      // 失败结果不应缓存：下次仍会真正请求
      await svc.translate('Hello there', 'zh-CN');
      expect(calls, 2);
    });

    test('接口返回原文（无需翻译）：按 skipped 处理', () async {
      final svc = SubtitleTranslationService(
        fetcher: (text, lang) async => [
          [
            ['OK', 'OK', null, null, 10]
          ],
          null,
          'en',
        ],
      );
      final r = await svc.translate('OK', 'zh-CN');
      expect(r.skipped, isTrue);
      expect(r.translated, 'OK');
    });

    test('未知目标语言 code：回落默认语言再请求', () async {
      String? got;
      final svc = SubtitleTranslationService(
        fetcher: (text, lang) async {
          got = lang;
          return [
            [
              ['你好', 'Hello', null, null, 10]
            ],
            null,
            'en',
          ];
        },
      );
      await svc.translate('Hello', 'xx-YY');
      expect(got, AppConstants.defaultSubtitleTargetLang);
    });

    test('空文本：不请求、直接返回', () async {
      final svc = SubtitleTranslationService(
        fetcher: (text, lang) async => fail('不应发起网络请求'),
      );
      final r = await svc.translate('   ', 'zh-CN');
      expect(r.skipped, isTrue);
      expect(r.translated, '   ');
    });
  });

  group('字幕设置持久化', () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await StorageService.init();
    });

    test('开关 / 目标语言 / 显示原文 落盘并可读回', () async {
      final p = SettingsProvider()..load();
      expect(p.subtitleTranslate, AppConstants.defaultSubtitleTranslate);
      expect(p.subtitleTargetLang, AppConstants.defaultSubtitleTargetLang);
      expect(p.subtitleShowOriginal, AppConstants.defaultSubtitleShowOriginal);

      await p.setSubtitleTranslate(true);
      await p.setSubtitleTargetLang('en');
      await p.setSubtitleShowOriginal(false);

      final fresh = SettingsProvider()..load();
      expect(fresh.subtitleTranslate, isTrue);
      expect(fresh.subtitleTargetLang, 'en');
      expect(fresh.subtitleShowOriginal, isFalse);
    });

    test('白名单外的目标语言被忽略', () async {
      final p = SettingsProvider()..load();
      await p.setSubtitleTargetLang('en');
      await p.setSubtitleTargetLang('xx-YY');
      expect(p.subtitleTargetLang, 'en');
      expect(SettingsService.subtitleTargetLang, 'en');
    });

    test('存储里的脏语言值回落默认语言', () async {
      // 直写存储绕过 provider 白名单，模拟历史脏数据
      await StorageService.setString(
          AppConstants.keySubtitleTargetLang, 'xx-YY');
      expect(SettingsService.subtitleTargetLang,
          AppConstants.defaultSubtitleTargetLang);
    });
  });
}
