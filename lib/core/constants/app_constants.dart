/// 应用级常量（版本、存储 key、播放倍速档位等）
class AppConstants {
  AppConstants._();

  static const String appName = '简剧';
  static const String appTagline = '纯净短剧 · 无广告';

  // ==================== 倍速档位（最高 5x，需求硬性规定） ====================
  static const List<double> playbackSpeeds = [
    0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0, 5.0,
  ];
  static const double defaultPlaybackSpeed = 1.0;

  // ==================== 本地存储 key（shared_preferences） ====================
  // 主题
  static const String keyThemeMode = 'settings.theme_mode'; // system/light/dark
  static const String keyPrimaryColor = 'settings.primary_color'; // 色板索引
  // 播放
  static const String keyDefaultSpeed = 'settings.default_speed';
  // 播放体验（预载/缓冲/进度条）
  static const String keyPreloadNext = 'settings.preload_next';
  static const String keyPreloadLead = 'settings.preload_lead_sec';
  static const String keyBufferSecs = 'settings.buffer_secs';
  static const String keySlimProgress = 'settings.slim_progress';
  // 字幕翻译（内嵌字幕轨自动识别源语言后译成目标语言）
  static const String keySubtitleTranslate = 'settings.subtitle_translate';
  static const String keySubtitleTargetLang = 'settings.subtitle_target_lang';
  static const String keySubtitleShowOriginal =
      'settings.subtitle_show_original';
  // 清晰度（详见 docs/简剧 - 清晰度增强方案.md）
  static const String keyLineQualityFirst = 'settings.line_quality_first';
  // 播放去广告
  static const String keyStripAds = 'settings.strip_ads';
  // 数据源
  static const String keyDataSource = 'settings.data_source'; // web/api52/line:<id>
  static const String keyApi52Key = 'settings.api52_key';
  // 搜索
  static const String keySearchLimit = 'settings.search_limit'; // 结果条数
  static const String keySearchScope = 'settings.search_scope'; // 跨站/本站/指定
  static const String keyPickedSearchSites =
      'settings.picked_search_sites'; // 指定站点 id JSON 数组
  // 播放线路
  static const String keyPinnedLine = 'settings.pinned_line'; // ''=自动（最快）
  static const String keyPlayLineStats = 'local.play_line_stats'; // 线路测速统计 JSON
  static const String keyCustomLines = 'local.custom_lines'; // 自定义站点 JSON
  static const String keyDisabledSites =
      'local.disabled_sites'; // 已停用站点 id JSON 数组

  // ==================== 数据源 ====================
  /// 数据源：官方网页源（默认，前 3 集可播）
  static const String dataSourceWeb = 'web';
  /// 数据源：52api 聚合源（全集，需 apikey）
  static const String dataSourceApi52 = 'api52';
  /// 数据源：YouTube 正版源（内置正版目录，embed 嵌入播放，全集免费）
  static const String dataSourceYouTube = 'youtube';

  /// 数据源前缀：整站数据源（`line:<线路id>`，首页/分类/搜索/详情/播放全走该站）
  static const String dataSourceLinePrefix = 'line:';

  /// 整站数据源数据源 id：`line:<线路id>` → 线路 id（非整站源返回空串）
  static String dataSourceLineId(String dataSource) =>
      dataSource.startsWith(dataSourceLinePrefix)
          ? dataSource.substring(dataSourceLinePrefix.length)
          : '';

  /// 生成整站数据源 id
  static String dataSourceOfLine(String lineId) => '$dataSourceLinePrefix$lineId';

  static const String api52BaseUrl = 'https://www.52api.cn/api/hg_duanju';
  static const String api52DocUrl = 'https://www.52api.cn';
  // 账号与设备
  static const String keyToken = 'account.token';
  static const String keyInstallId = 'device.install_id';
  static const String keyDeviceId = 'device.device_id';
  static const String keyCdid = 'device.cdid';
  static const String keyDeviceType = 'device.device_type';
  static const String keyDeviceBrand = 'device.device_brand';
  // 本地数据
  static const String keyFavorites = 'local.favorites';
  static const String keyHistory = 'local.history';
  static const String keySearchHistory = 'local.search_history';
  static const String keyDownloads = 'local.downloads';

  // ==================== 本地数据限制 ====================
  /// 历史/收藏最多保留条数（防本地数据无限膨胀）
  static const int maxLocalRecords = 500;

  // ==================== 观看进度记忆 ====================
  /// 播放中保存进度的间隔
  static const Duration progressSaveInterval = Duration(seconds: 5);
  /// 开头进度小于该值不记忆
  static const Duration progressMinKeep = Duration(seconds: 3);
  /// 结尾剩余小于该值视为看完，清除记忆
  static const Duration progressEndTrim = Duration(seconds: 10);

  // ==================== 播放体验（预载 / 缓冲 / 进度条） ====================
  /// 预载下一集默认开关
  static const bool defaultPreloadNext = true;
  /// 距结尾多少秒开始预载下一集（默认 10 秒）
  static const int defaultPreloadLeadSec = 10;
  /// 预载提前量候选项（秒）
  static const List<int> preloadLeadOptions = [5, 10, 15, 30, 60];
  /// 网络缓冲默认秒数（mpv cache-secs）
  static const int defaultBufferSecs = 20;
  /// 缓冲档位候选项（秒）：小 / 标准 / 大 / 超大
  static const List<int> bufferOptions = [10, 20, 60, 180];
  /// 底部细进度条默认开启
  static const bool defaultSlimProgress = true;
  /// 播放去广告默认开启（片头/中插/片尾广告会让 mpv 把流重启回 00:00）
  static const bool defaultStripAds = true;

  // ==================== 字幕翻译 ====================
  /// 字幕翻译默认关闭（片源无字幕轨时打开也无内容可译）
  static const bool defaultSubtitleTranslate = false;
  /// 翻译结果上方默认同时显示原字幕
  static const bool defaultSubtitleShowOriginal = true;
  /// 默认目标语言（简体中文）
  static const String defaultSubtitleTargetLang = 'zh-CN';
  /// 目标语言候选：code → 中文名（map 保序，遍历即为选项列表）
  static const Map<String, String> subtitleLangLabels = {
    'zh-CN': '简体中文',
    'zh-TW': '繁体中文',
    'en': '英语',
    'ja': '日语',
    'ko': '韩语',
    'ru': '俄语',
    'fr': '法语',
    'de': '德语',
    'es': '西班牙语',
    'it': '意大利语',
    'pt': '葡萄牙语',
    'vi': '越南语',
    'th': '泰语',
  };

  /// 目标语言显示名（未知 code 原样返回）
  static String subtitleLangLabel(String code) =>
      subtitleLangLabels[code] ?? code;

  // ==================== 清晰度（路径 A） ====================
  /// 路径 A：清晰度优先选线路（后台探测各线路码率，播放时按码率排序）
  static const bool defaultLineQualityFirst = true;
  /// 未探测到码率的线路在排序中的占位值（kbps）。
  /// 实测各源码率 469~1102，取中位偏上：首播全部未知时彼此相等，
  /// 退化为纯耗时排序（与未开启本功能时行为一致）。
  static const int unknownBitrateKbps = 800;
  /// 码率探测结果的持久化 key（线路统计 JSON 内，单位 kbps，0=探测失败）
  static const String statBitrateKey = 'br';

  // ==================== 搜索历史 ====================
  /// 搜索历史最多保留条数
  static const int maxSearchHistory = 20;

  // ==================== 搜索结果 ====================
  /// 跨站搜索默认展示条数（同名剧不跨站合并，各站各算一条）
  static const int defaultSearchLimit = 10;
  /// 搜索结果条数候选项（设置 → 搜索 → 搜索结果条数）
  static const List<int> searchLimitOptions = [10, 20, 30, 50, 100];

  // ==================== 搜索范围 ====================
  /// 跨站：当前源 + 官方 + 52api + 全部启用中的整站站点并发查询
  static const String searchScopeCross = 'cross';
  /// 本站：只查当前所选数据源
  static const String searchScopeLocal = 'local';
  /// 指定：只查用户勾选的站点
  static const String searchScopePicked = 'picked';
  static const String defaultSearchScope = searchScopeCross;
  /// 搜索范围候选项（label 见搜索页）
  static const List<String> searchScopeOptions = [
    searchScopeCross,
    searchScopeLocal,
    searchScopePicked,
  ];

  // ==================== 使用声明（关于页「使用声明」全文） ====================
  static const String usageStatement = '''
本软件为个人兴趣爱好开发产物，仅供个人学习、娱乐、非商业性质免费使用。

本人对本软件享有全部合法知识产权，未经作者本人书面许可，任何单位及个人不得对本软件进行二次开发、修改、复刻、衍生创作，不得将本软件及相关资源用于商业盈利、引流变现、付费售卖等一切牟利行为，严禁任何违规商用、二次开发及非法传播行为。

本软件无任何商业用途及商业服务属性，使用者在使用本软件的过程中，需自觉遵守当地法律法规及网络使用规范。因违规使用、私自篡改软件内容、非法商用、不当操作软件所造成的一切直接或间接损失、法律责任、纠纷风险等，均由使用者本人自行承担，软件作者不承担任何连带法律责任与相关后果。

凡下载、安装、使用本软件，即代表本人已完整阅读、理解并自愿接受本声明全部条款。''';
}
