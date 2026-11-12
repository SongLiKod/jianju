import 'package:flutter_test/flutter_test.dart';
import 'package:jianju/core/services/youtube_source.dart';

/// YouTube 正版源（内置目录）离线行为：
/// 别名搜索 / 详情分集 / 取链 embed 地址 / 地址解析
void main() {
  test('按剧名与别名搜索均可命中', () async {
    // 用户原始剧名（别名）
    for (final kw in ['竹下问道', '魔主齐天', '踏道为魔']) {
      final r = await YouTubeSource.search(kw);
      expect(r, isNotEmpty, reason: '别名「$kw」应命中目录');
    }
    // 正式剧名
    for (final kw in ['神竹问道', '九天镇压', '阴阳魔帝']) {
      final r = await YouTubeSource.search(kw);
      expect(r, isNotEmpty, reason: '剧名「$kw」应命中目录');
    }
    // 无关词不命中
    expect(await YouTubeSource.search('烹饪教程'), isEmpty);
  });

  test('详情：yt: 前缀 + 分集全部 playable', () async {
    final res = await YouTubeSource.detail('yt:jiutian');
    expect(res.drama, isNotNull);
    expect(res.drama!.bookId, 'yt:jiutian');
    expect(res.episodes.length, res.drama!.episodeCount);
    expect(res.episodes.every((e) => e.playable), isTrue,
        reason: '正版嵌入源全集免解锁');
    expect(res.episodes.every((e) => e.itemId.startsWith('yt:')), isTrue);
    // 未知 slug 返回空
    final bad = await YouTubeSource.detail('yt:nonexistent');
    expect(bad.drama, isNull);
  });

  test('取链：直出 YouTube embed 地址且可反解 videoId', () async {
    final detail = await YouTubeSource.detail('yt:yinyang');
    final ep = detail.episodes.first;
    final url = await YouTubeSource.play(ep.itemId);
    expect(YouTubeSource.isEmbedUrl(url), isTrue);
    expect(YouTubeSource.videoIdOf(url), ep.itemId.substring(3));
    // 非 embed 地址不误判
    expect(YouTubeSource.isEmbedUrl('https://example.com/v.mp4'), isFalse);
    expect(YouTubeSource.videoIdOf('https://example.com/v.mp4'), isNull);
    // 非法 ID 抛错
    await expectLater(
        YouTubeSource.play('yt:bad'), throwsA(isA<Exception>()));
  });

  test('目录：三部剧均有分集与封面', () {
    final all = YouTubeSource.catalog();
    expect(all.length, greaterThanOrEqualTo(3));
    for (final d in all) {
      expect(d.episodeCount, greaterThan(0));
      expect(d.coverUrl, contains('i.ytimg.com'));
      expect(d.bookId, startsWith('yt:'));
    }
  });

  test('频道 RSS：解析 Atom Feed 并自动并入分集', () async {
    const feed = '<?xml version="1.0" encoding="UTF-8"?>\n'
        '<feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" '
        'xmlns="http://www.w3.org/2005/Atom">'
        '<title>破晓动漫社</title>'
        '<entry>'
        '<yt:videoId>abcdefghijk</yt:videoId>'
        '<title>MULTISUB《九天镇压之主角就应该无敌》第108集 全网独家</title>'
        '<published>2026-10-01T00:00:00+00:00</published>'
        '</entry>'
        '<entry>'
        '<yt:videoId>zzzzzzzzzzz</yt:videoId>'
        '<title>《太子宁川》第1集 #别的剧</title>'
        '<published>2026-09-30T00:00:00+00:00</published>'
        '</entry>'
        '</feed>';
    final parsed = YouTubeSource.parseFeed(feed);
    expect(parsed.length, 2);
    expect(parsed.first.videoId, 'abcdefghijk');
    expect(parsed.first.title, contains('九天镇压'));
    // 非法 XML 返回空
    expect(YouTubeSource.parseFeed('not xml at all'), isEmpty);

    // 注入订阅频道：命中本剧标题的并入分集，无关剧（串台）不并入
    YouTubeSource.debugSetFeed('UC80ztI40QAXzWL94eoRzWow', parsed);
    final res = await YouTubeSource.detail('yt:jiutian');
    final ids = [for (final e in res.episodes) e.itemId];
    expect(ids, contains('yt:abcdefghijk'), reason: '频道新集应自动并入');
    expect(ids, isNot(contains('yt:zzzzzzzzzzz')), reason: '其它剧不应串台');
    expect(res.episodes.length, res.drama!.episodeCount);

    // 清空缓存后恢复静态目录
    YouTubeSource.debugClearFeeds();
    final after = await YouTubeSource.detail('yt:jiutian');
    expect([for (final e in after.episodes) e.itemId],
        isNot(contains('yt:abcdefghijk')));
  });
}
