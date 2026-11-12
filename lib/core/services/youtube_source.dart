import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:xml/xml.dart';

import '../constants/app_constants.dart';
import '../models/drama.dart';
import '../models/episode.dart';
import 'settings_service.dart';
import 'storage_service.dart';

/// YouTube 正版嵌入源（内置目录）
///
/// 收录可在 YouTube 官方 embed 播放器中**免费播放全集**的正版视频
/// （YouTube 官方条款允许站内嵌入播放），全部集数无解锁、无付费。
///
/// 与其它源一致的分派规则（见 `ApiService`）：
/// - 剧目 ID：`yt:<slug>`（详情按前缀走 [detail]）
/// - 分集 ID：`yt:<videoId>`（取链按前缀走 [play]，直出 embed 地址）
/// - 数据源为 `youtube` 时（[enabled]），首页信息流与单源搜索走本目录；
///   跨站搜索（`searchAcross`）无论当前源是哪个都会并入本目录结果。
///
/// 视频来源分两部分：
/// 1. 下方 [_catalog] 的一次性登记（整季/合集 videoId，固定）；
/// 2. 各剧 `channels` 订阅的**频道 RSS 自动更新**——拉取 YouTube 官方
///    Atom Feed（`/feeds/videos.xml`，无需 API Key），把频道最新上传的、
///    标题命中本剧的视频自动并入分集列表（去重，静态登记在前）。
///
/// 若静态登记的视频被作者删除/转私有，替换 [_catalog] 中的 ID 即可；
/// 订阅频道的新集则由 RSS 自动补齐，无需手动维护。
class YouTubeSource {
  YouTubeSource._();

  /// 条目/分集 ID 前缀
  static const String idPrefix = 'yt:';

  /// 展示名（设置页/来源角标共用）
  static const String sourceLabel = 'YouTube 正版源';

  static bool hasPrefix(String id) => id.startsWith(idPrefix);

  /// 当前数据源是否为 YouTube 正版源
  static bool get enabled =>
      SettingsService.dataSource == AppConstants.dataSourceYouTube;

  // ==================== 内置目录 ====================

  static const List<_YtDrama> _catalog = [
    _YtDrama(
      slug: 'shenzhu',
      title: '神竹问道之逆天崛起',
      aliases: ['竹下问道', '神竹问道'],
      abstractText:
          '少年寒冬种稻遭诬陷驱逐，凭竹筒之秘逆天改命的逆袭修仙漫剧。全季免费正版观看。',
      tags: ['玄幻', '逆袭', '修仙'],
      categoryText: 'AI漫剧',
      statusText: '完结',
      videos: [
        _YtVideo(title: '第一季 全集', videoId: 'jEc53JldqNY'),
        _YtVideo(title: '第二季 全集', videoId: 'rttXGY_WCd8'),
      ],
    ),
    _YtDrama(
      slug: 'jiutian',
      title: '九天镇压之主角就应该无敌',
      aliases: ['魔主齐天', '九天镇压', '主角就应该无敌'],
      abstractText:
          '穿越成幽冥教末代教主周穹，开局正道七大圣地举兵围山，觉醒万魔收徒系统，徒弟越强自身越强，集结万亿魔兵碾压正道。',
      tags: ['玄幻', '系统', '逆袭'],
      categoryText: 'AI漫剧',
      statusText: '连载',
      videos: [
        _YtVideo(title: '第1~107集 全集', videoId: '-CxGa7xoay4'),
        _YtVideo(title: '第二季 全集', videoId: 'YEp9TJjGssA'),
        _YtVideo(title: '第六季 全集', videoId: 'f6t8lcGN2To'),
        _YtVideo(title: '第七季 全集', videoId: 'yBeIvRj0sfs'),
        _YtVideo(title: '第三季 全集', videoId: 'IaLVU5nlIGo'),
        _YtVideo(title: '第四季 全集', videoId: 'ldMJhXLLYZc'),
      ],
      // 订阅官方频道「破晓动漫社（No. 7 Animation Hall）」的 RSS：
      // 频道新上传的本剧分集/合集自动进分集列表
      channels: ['UC80ztI40QAXzWL94eoRzWow'],
    ),
    _YtDrama(
      slug: 'yinyang',
      title: '我本是魔之阴阳魔帝',
      aliases: ['踏道为魔', '阴阳魔帝'],
      abstractText:
          '方凌自少年时期踏上修行之路，结识明月等伙伴，在一次次历练中坚定本心，于开阔天地间开启属于自己的传奇修行篇章。',
      tags: ['玄幻', '修仙'],
      categoryText: '动态漫',
      statusText: '连载',
      videos: [
        _YtVideo(title: '第二季 全集', videoId: 'wekf1fx3gYA'),
      ],
    ),
  ];

  // ==================== 列表 / 搜索 ====================

  /// 内置目录全部剧目（首页信息流在数据源为本源时返回它）
  static List<Drama> catalog() =>
      [for (final d in _catalog) _toDrama(d)];

  /// 目录内搜索：匹配剧名或别名（[keyword] 命中任一即返回）
  static Future<List<Drama>> search(String keyword) async {
    await _ensureFeedCacheLoaded();
    final kw = _norm(keyword);
    if (kw.isEmpty) return const [];
    final out = <Drama>[];
    for (final d in _catalog) {
      if (_norm(d.title).contains(kw)) {
        out.add(_toDrama(d));
        continue;
      }
      var hit = false;
      for (final a in d.aliases) {
        if (_norm(a).contains(kw) || kw.contains(_norm(a))) {
          hit = true;
          break;
        }
      }
      if (hit) out.add(_toDrama(d));
    }
    return out;
  }

  /// 首页信息流：[page] <= 0 返回全目录，翻页无更多内容
  ///
  /// 同时**后台**刷新各剧订阅频道的 RSS（不阻塞首页；网络不可达时
  /// 静默退回静态目录，下次进入再拉）。
  static Future<List<Drama>> homeFeed(int page) async {
    await _ensureFeedCacheLoaded();
    unawaited(refreshFeeds());
    return page <= 0 ? catalog() : const [];
  }

  static String _norm(String s) =>
      s.toLowerCase().replaceAll(RegExp(r'\s+'), '');

  // ==================== 频道 RSS 自动更新 ====================

  /// 订阅频道的最新视频缓存：channelId -> 最新条目（YouTube 官方 Feed 每源最多 15 条）
  static final Map<String, List<_YtVideo>> _feedCache = {};

  static const String _feedCacheKey = 'yt_feed_cache';
  static bool _feedCacheLoaded = false;
  static DateTime _lastFeedRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  /// 后台刷新各剧订阅频道的 RSS（官方 Atom Feed，无需 API Key）。
  ///
  /// - 同一批频道 10 分钟内只刷一次；失败静默（保留旧缓存/静态目录）
  /// - 调用方 fire-and-forget，不阻塞首页/详情
  static Future<void> refreshFeeds() async {
    final now = DateTime.now();
    if (now.difference(_lastFeedRefresh) < const Duration(minutes: 10)) {
      return;
    }
    _lastFeedRefresh = now;
    await _ensureFeedCacheLoaded();
    final ids = <String>{for (final d in _catalog) ...d.channels};
    await Future.wait(ids.map(_loadFeed));
    _persistFeedCache();
  }

  static Future<void> _loadFeed(String channelId) async {
    try {
      final dio = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 6),
        receiveTimeout: const Duration(seconds: 8),
        responseType: ResponseType.plain,
      ));
      final resp = await dio
          .get<String>('https://www.youtube.com/feeds/videos.xml'
              '?channel_id=$channelId');
      final body = resp.data;
      if (body == null || body.isEmpty) return;
      final videos = parseFeed(body);
      if (videos.isNotEmpty) {
        _feedCache[channelId] = [
          for (final v in videos) _YtVideo(title: v.title, videoId: v.videoId),
        ];
      }
    } catch (_) {
      // 网络不可达/解析失败：目录退回静态登记，下次进入再拉
    }
  }

  /// 解析频道 Atom Feed（`/feeds/videos.xml`），按 Feed 原序（最新在前）返回
  @visibleForTesting
  static List<({String title, String videoId})> parseFeed(String xmlText) {
    try {
      final doc = XmlDocument.parse(xmlText);
      final out = <({String title, String videoId})>[];
      for (final entry in doc.findAllElements('entry')) {
        var videoId = '';
        var title = '';
        for (final child in entry.childElements) {
          // `<yt:videoId>` 的 local name 即 videoId
          if (child.name.local == 'videoId') {
            videoId = child.innerText.trim();
          } else if (child.name.local == 'title') {
            title = child.innerText.trim();
          }
        }
        if (videoId.isNotEmpty && title.isNotEmpty) {
          out.add((title: title, videoId: videoId));
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 仅供测试注入订阅频道缓存
  @visibleForTesting
  static void debugSetFeed(
    String channelId,
    List<({String title, String videoId})> videos,
  ) {
    _feedCacheLoaded = true; // 阻止本地缓存覆盖注入值
    _feedCache[channelId] = [
      for (final v in videos) _YtVideo(title: v.title, videoId: v.videoId),
    ];
  }

  /// 仅供测试清空订阅频道缓存
  @visibleForTesting
  static void debugClearFeeds() {
    _feedCache.clear();
    _feedCacheLoaded = false;
  }

  static Future<void> _ensureFeedCacheLoaded() async {
    if (_feedCacheLoaded) return;
    _feedCacheLoaded = true;
    try {
      final raw = StorageService.getString(_feedCacheKey);
      if (raw.isEmpty) return;
      final map = jsonDecode(raw) as Map<String, dynamic>;
      for (final e in map.entries) {
        final list = <_YtVideo>[];
        for (final item in e.value as List<dynamic>) {
          final m = Map<String, dynamic>.from(item as Map);
          final vid = (m['i'] as String?) ?? '';
          final t = (m['t'] as String?) ?? '';
          if (vid.isNotEmpty && t.isNotEmpty) {
            list.add(_YtVideo(title: t, videoId: vid));
          }
        }
        if (list.isNotEmpty) _feedCache[e.key] = list;
      }
    } catch (_) {
      // 未初始化存储（测试）或数据损坏：忽略
    }
  }

  static void _persistFeedCache() {
    try {
      final map = <String, dynamic>{
        for (final e in _feedCache.entries)
          e.key: [for (final v in e.value) {'t': v.title, 'i': v.videoId}],
      };
      unawaited(StorageService.setString(_feedCacheKey, jsonEncode(map)));
    } catch (_) {
      // 同上：忽略
    }
  }

  /// 一部剧的完整分集 = 静态登记 + 订阅频道命中的最新视频（按 videoId 去重）
  static List<_YtVideo> _episodesOf(_YtDrama d) {
    final out = [...d.videos];
    final seen = {for (final v in d.videos) v.videoId};
    for (final ch in d.channels) {
      for (final v in _feedCache[ch] ?? const <_YtVideo>[]) {
        if (!seen.add(v.videoId)) continue;
        if (_matchDrama(d, v.title)) out.add(v);
      }
    }
    return out;
  }

  /// 频道视频标题是否属于该剧（含任一别名即命中，防串台）
  static bool _matchDrama(_YtDrama d, String videoTitle) {
    final t = _norm(videoTitle);
    if (t.isEmpty) return false;
    if (t.contains(_norm(d.title))) return true;
    for (final a in d.aliases) {
      if (t.contains(_norm(a))) return true;
    }
    return false;
  }

  // ==================== 详情 / 取链 ====================

  /// 详情：剧目信息 + 分集（静态登记 + 订阅频道自动并入，全部 playable）
  static Future<
      ({Drama? drama, List<Episode> episodes, List<Drama> related})>
      detail(String seriesId) async {
    await _ensureFeedCacheLoaded();
    unawaited(refreshFeeds()); // 后台补新集，下次进入即可见
    final slug =
        seriesId.startsWith(idPrefix) ? seriesId.substring(idPrefix.length) : '';
    final idx = _catalog.indexWhere((d) => d.slug == slug);
    if (idx < 0) {
      return (drama: null, episodes: const <Episode>[], related: const <Drama>[]);
    }
    final d = _catalog[idx];
    final videos = _episodesOf(d);
    final episodes = <Episode>[];
    for (var i = 0; i < videos.length; i++) {
      episodes.add(Episode(
        itemId: '$idPrefix${videos[i].videoId}',
        index: i + 1,
        title: _trimTitle(videos[i].title),
        playable: true, // 正版嵌入播放：全集免解锁
      ));
    }
    final related = <Drama>[];
    for (var j = 0; j < _catalog.length; j++) {
      if (j != idx) related.add(_toDrama(_catalog[j]));
    }
    return (drama: _toDrama(d), episodes: episodes, related: related);
  }

  /// 取链：直出 YouTube embed 地址（`isEmbedUrl` 为真，播放页走 WebView 分支）
  static Future<String> play(String episodeId) async {
    final vid = episodeId.startsWith(idPrefix)
        ? episodeId.substring(idPrefix.length)
        : '';
    if (!_videoIdRe.hasMatch(vid)) {
      throw Exception('无效的 YouTube 视频 ID: $episodeId');
    }
    return embedUrl(vid);
  }

  static final RegExp _videoIdRe = RegExp(r'^[A-Za-z0-9_-]{11}$');

  /// 标准 embed 地址（enablejsapi=1 供 IFrame API 控制）
  static String embedUrl(String videoId) =>
      'https://www.youtube.com/embed/$videoId'
      '?enablejsapi=1&playsinline=1&rel=0&modestbranding=1';

  /// 是否为本源的 embed 地址（播放页据此分流 WebView / mpv）
  static bool isEmbedUrl(String url) =>
      url.startsWith('https://www.youtube.com/embed/');

  /// 从 embed 地址解析 videoId（非法返回 null）
  static String? videoIdOf(String url) {
    if (!isEmbedUrl(url)) return null;
    final rest = url.substring('https://www.youtube.com/embed/'.length);
    final id = rest.split('?').first.split('/').first;
    return _videoIdRe.hasMatch(id) ? id : null;
  }

  static Drama _toDrama(_YtDrama d) => Drama(
        bookId: '$idPrefix${d.slug}',
        title: d.title,
        coverUrl: 'https://i.ytimg.com/vi/${d.videos.first.videoId}/hqdefault.jpg',
        abstractText: d.abstractText,
        tags: d.tags,
        episodeCount: _episodesOf(d).length, // 静态登记 + 订阅频道自动并入
        readCountText: '',
        statusText: d.statusText,
        categoryText: d.categoryText,
      );

  /// RSS 标题往往很长（含副标题/话题标签），截断用于分集列表展示
  static String _trimTitle(String s) {
    final t = s.trim();
    return t.length <= 36 ? t : '${t.substring(0, 36)}…';
  }
}

/// 目录条目：一部剧（多个整季/合集视频）
class _YtDrama {
  final String slug;
  final String title;

  /// 别名（用户按别名搜索也能命中）
  final List<String> aliases;
  final String abstractText;
  final List<String> tags;
  final String categoryText;
  final String statusText;
  final List<_YtVideo> videos;

  /// 订阅的 YouTube 官方频道（channelId，UC 开头）：
  /// 频道 RSS 中标题命中本剧的最新视频会自动并入分集
  final List<String> channels;

  const _YtDrama({
    required this.slug,
    required this.title,
    required this.aliases,
    required this.abstractText,
    required this.tags,
    required this.categoryText,
    required this.statusText,
    required this.videos,
    this.channels = const [],
  });
}

/// 目录分集：对应一个可嵌入的全集视频
class _YtVideo {
  final String title;
  final String videoId;

  const _YtVideo({required this.title, required this.videoId});
}
