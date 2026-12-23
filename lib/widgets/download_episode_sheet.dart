import 'package:flutter/material.dart';

import '../core/models/download_task.dart';
import '../core/models/drama.dart';
import '../core/models/episode.dart';
import '../core/services/cache_service.dart';
import '../core/services/download_service.dart';
import '../core/services/youtube_source.dart';
import '../core/theme/responsive.dart';
import '../pages/downloads/downloads_page.dart';

/// 分集下载选择面板（详情页 / 播放页的下载入口共用）
///
/// 逐集展示下载状态（未下载 / 排队 / 下载中进度 / 已完成 / 失败）并支持
/// 单集下载、取消、重试、删除与「下载全部可播集」。YouTube 正版源为在线
/// 嵌入播放，面板内明确提示不支持离线下载。
Future<void> showEpisodeDownloadSheet({
  required BuildContext context,
  required Drama drama,
  required List<Episode> episodes,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    constraints: sheetConstraints(context),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _EpisodeDownloadSheet(
      drama: drama,
      episodes: episodes,
    ),
  );
}

class _EpisodeDownloadSheet extends StatelessWidget {
  final Drama drama;
  final List<Episode> episodes;

  const _EpisodeDownloadSheet({
    required this.drama,
    required this.episodes,
  });

  bool get _unsupported => episodes.isNotEmpty &&
      episodes.every((e) => YouTubeSource.hasPrefix(e.itemId));

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.68,
        child: ListenableBuilder(
          listenable: DownloadService.instance,
          builder: (context, _) {
            final svc = DownloadService.instance;
            final seed = Theme.of(context).colorScheme.primary;
            final outline = Theme.of(context).colorScheme.outline;
            final playable = episodes.where((e) => e.playable).length;
            final tasks = svc.tasks.where((t) => t.bookId == drama.bookId);
            final done = tasks
                .where((t) =>
                    t.isCompleted &&
                    svc.completedPathFor(t.bookId, t.episodeIndex) != null)
                .length;
            final active = tasks.where((t) => t.isActive).length;
            return Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '下载分集',
                              style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: seed,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              _unsupported
                                  ? '${drama.title} · 当前源不支持离线下载'
                                  : '${drama.title} · 已下载 $done/$playable 集'
                                      '${active > 0 ? ' · 进行中 $active 集' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12, color: outline),
                            ),
                          ],
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          Navigator.of(context).push(
                            MaterialPageRoute(
                              builder: (_) => const DownloadsPage(),
                            ),
                          );
                        },
                        child: const Text('下载管理'),
                      ),
                    ],
                  ),
                ),
                if (_unsupported)
                  Container(
                    width: double.infinity,
                    margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: seed.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      'YouTube 正版源为在线嵌入播放，音频/视频流由 YouTube 托管，'
                      '仅支持在线观看，不支持离线下载。',
                      style: TextStyle(fontSize: 12, color: outline, height: 1.4),
                    ),
                  )
                else
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: episodes.isEmpty
                            ? null
                            : () => _downloadAll(context),
                        icon: const Icon(Icons.download_for_offline_outlined,
                            size: 19),
                        label: Text(
                          '下载本剧全部可播集（$playable 集）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ),
                const Divider(height: 1),
                Expanded(
                  child: episodes.isEmpty
                      ? Center(
                          child: Text(
                            '暂无分集信息',
                            style: TextStyle(fontSize: 13, color: outline),
                          ),
                        )
                      : ListView.builder(
                          itemCount: episodes.length,
                          itemBuilder: (context, i) =>
                              _episodeRow(context, episodes[i]),
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _episodeRow(BuildContext context, Episode ep) {
    final svc = DownloadService.instance;
    final task = svc.taskOf(drama.bookId, ep.index);
    final seed = Theme.of(context).colorScheme.primary;
    final outline = Theme.of(context).colorScheme.outline;
    final locked = !ep.playable;
    final unsupported =
        YouTubeSource.hasPrefix(ep.itemId) || _unsupported;

    String status = '未下载';
    Color statusColor = outline;
    Widget? trailing;

    if (locked) {
      status = '官方未解锁';
    } else if (unsupported) {
      status = '在线观看（不支持下载）';
      trailing = Icon(Icons.lock_outline_rounded, size: 18, color: outline);
    } else if (task == null) {
      trailing = IconButton(
        tooltip: '下载本集',
        icon: Icon(Icons.download_rounded, color: seed, size: 22),
        onPressed: () => _enqueueOne(context, ep),
      );
    } else if (task.status == DownloadStatus.completed) {
      final exists = svc.completedPathFor(task.bookId, task.episodeIndex) != null;
      status = exists
          ? '已完成 · ${CacheService.formatSize(task.receivedBytes)}'
          : '文件已丢失，请重新下载';
      statusColor = exists ? seed : Colors.redAccent;
      trailing = IconButton(
        tooltip: '删除下载',
        icon: Icon(Icons.delete_outline_rounded, color: outline, size: 21),
        onPressed: () => svc.remove(task.id),
      );
    } else if (task.status == DownloadStatus.downloading) {
      status = task.totalBytes > 0
          ? '下载中 ${(task.progress * 100).round()}%'
          : '正在解析播放地址…';
      statusColor = seed;
      trailing = IconButton(
        tooltip: '取消下载',
        icon: Icon(Icons.close_rounded, color: outline, size: 21),
        onPressed: () => svc.cancel(task.id),
      );
    } else if (task.status == DownloadStatus.queued) {
      status = '排队等待下载';
      statusColor = seed;
      trailing = IconButton(
        tooltip: '取消下载',
        icon: Icon(Icons.close_rounded, color: outline, size: 21),
        onPressed: () => svc.cancel(task.id),
      );
    } else {
      status = task.error.isEmpty ? '下载失败' : task.error;
      statusColor = Colors.redAccent;
      trailing = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: '重试',
            icon: Icon(Icons.refresh_rounded, color: seed, size: 21),
            onPressed: () => svc.retry(task.id),
          ),
          IconButton(
            tooltip: '删除任务',
            icon: Icon(Icons.delete_outline_rounded, color: outline, size: 21),
            onPressed: () => svc.remove(task.id),
          ),
        ],
      );
    }

    return ListTile(
      dense: true,
      enabled: !locked,
      contentPadding: const EdgeInsets.only(left: 16, right: 6),
      leading: SizedBox(
        width: 34,
        child: Center(
          child: locked
              ? Icon(Icons.lock_outline_rounded, size: 16, color: outline)
              : Text(
                  '${ep.index}',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: task?.isCompleted == true ? seed : outline,
                  ),
                ),
        ),
      ),
      title: Text(
        ep.title.isEmpty || ep.title == '第${ep.index}集'
            ? '第${ep.index}集'
            : '第${ep.index}集 · ${ep.title}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14),
      ),
      subtitle: Text(
        status,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 11.5, color: statusColor),
      ),
      trailing: trailing,
    );
  }

  Future<void> _enqueueOne(BuildContext context, Episode ep) async {
    try {
      await DownloadService.instance.enqueue(drama, ep);
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(e is UnsupportedError
              ? e.toString().replaceFirst('Unsupported operation: ', '')
              : '加入下载失败：$e'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  Future<void> _downloadAll(BuildContext context) async {
    try {
      final added =
          await DownloadService.instance.enqueueAll(drama, episodes);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(added > 0 ? '已加入下载队列：$added 集' : '没有可下载的新分集'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('批量下载失败：$e'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }
}
