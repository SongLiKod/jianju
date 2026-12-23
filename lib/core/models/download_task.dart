/// 离线下载任务状态
enum DownloadStatus {
  /// 排队等待下载
  queued,

  /// 下载中
  downloading,

  /// 已完成（本地文件可离线播放）
  completed,

  /// 失败（可重试）
  failed,
}

/// 离线下载任务（持久化到本地，不上传）
///
/// 一个任务对应「某部剧的某一集」；本地文件完成后 [path] 指向可直接
/// 交给播放器的本地文件，播放器优先本地起播（免解析、免网络）。
class DownloadTask {
  final String id;
  final String bookId;
  final String dramaTitle;
  final String coverUrl;
  final int episodeIndex;
  final String episodeItemId;
  final String episodeTitle;

  /// 所属剧集总集数（离线播放页构造分集元数据用）
  final int episodeCount;

  /// 本地完成文件路径（未完成时为空）
  String path;

  /// 已下载字节数
  int receivedBytes;

  /// 预估/实际总字节数（0 = 尚不可知）
  int totalBytes;

  DownloadStatus status;

  /// 失败原因（中文，直接展示）
  String error;

  /// 播放器已解析好的播放直链（运行时复用，不持久化；失效时自动回退重新解析）
  String? sourceUrl;

  /// 可直接复用的本地文件（播放器本地缓存 / 跨集预缓存，运行时字段，不持久化）
  String? localSourcePath;

  final int createdAt;
  int updatedAt;

  DownloadTask({
    required this.id,
    required this.bookId,
    required this.dramaTitle,
    required this.coverUrl,
    required this.episodeIndex,
    required this.episodeItemId,
    required this.episodeTitle,
    required this.episodeCount,
    this.path = '',
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.status = DownloadStatus.queued,
    this.error = '',
    this.sourceUrl,
    this.localSourcePath,
    required this.createdAt,
    required this.updatedAt,
  });

  /// 0~1 进度（完成 = 1；总大小未知时按 0 展示）
  double get progress {
    if (status == DownloadStatus.completed) return 1;
    if (totalBytes <= 0) return 0;
    return (receivedBytes / totalBytes).clamp(0.0, 1.0);
  }

  bool get isActive =>
      status == DownloadStatus.queued || status == DownloadStatus.downloading;

  bool get isCompleted => status == DownloadStatus.completed;

  Map<String, dynamic> toJson() => {
        'id': id,
        'book_id': bookId,
        'drama_title': dramaTitle,
        'cover_url': coverUrl,
        'episode_index': episodeIndex,
        'episode_item_id': episodeItemId,
        'episode_title': episodeTitle,
        'episode_count': episodeCount,
        'path': path,
        'received_bytes': receivedBytes,
        'total_bytes': totalBytes,
        'status': status.name,
        'error': error,
        'created_at': createdAt,
        'updated_at': updatedAt,
      };

  static DownloadTask? fromJson(Map<dynamic, dynamic> m) {
    String s(String k) => m[k]?.toString() ?? '';
    int i(String k) => (m[k] as num?)?.toInt() ?? 0;
    final id = s('id');
    final bookId = s('book_id');
    if (id.isEmpty || bookId.isEmpty) return null;
    DownloadStatus status = DownloadStatus.failed;
    for (final v in DownloadStatus.values) {
      if (v.name == s('status')) {
        status = v;
        break;
      }
    }
    return DownloadTask(
      id: id,
      bookId: bookId,
      dramaTitle: s('drama_title'),
      coverUrl: s('cover_url'),
      episodeIndex: i('episode_index'),
      episodeItemId: s('episode_item_id'),
      episodeTitle: s('episode_title'),
      episodeCount: i('episode_count'),
      path: s('path'),
      receivedBytes: i('received_bytes'),
      totalBytes: i('total_bytes'),
      status: status,
      error: s('error'),
      createdAt: i('created_at'),
      updatedAt: i('updated_at'),
    );
  }
}
