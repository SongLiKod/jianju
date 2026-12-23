import 'package:flutter/material.dart';

import '../../core/models/download_task.dart';
import '../../core/models/drama.dart';
import '../../core/models/episode.dart';
import '../../core/services/cache_service.dart';
import '../../core/services/download_service.dart';
import '../../core/services/export_service.dart';
import '../../core/theme/responsive.dart';
import '../../widgets/cover_image.dart';
import '../../widgets/state_views.dart';
import '../player/player_page.dart';

/// 离线下载管理页
///
/// - 展示全部下载任务（排队 / 下载中 / 已完成 / 失败）与实时进度；
/// - 支持取消、重试、单条删除、清空全部；
/// - 点击已完成分集直接本地离线播放（不依赖网络与详情页）；
/// - 同剧多个已下载分集自动合并为可连播的分集列表。
class DownloadsPage extends StatefulWidget {
  const DownloadsPage({super.key});

  @override
  State<DownloadsPage> createState() => _DownloadsPageState();
}

class _DownloadsPageState extends State<DownloadsPage> {
  bool _exporting = false;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: DownloadService.instance,
      builder: (context, _) {
        final svc = DownloadService.instance;
        final tasks = [...svc.tasks]
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
        return Scaffold(
          appBar: AppBar(
            title: const Text('离线下载'),
            actions: [
              if (svc.completedCount > 0)
                _exporting
                    ? const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14),
                        child: Center(
                          child: SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        ),
                      )
                    : IconButton(
                        tooltip: '选择分集导出到公共目录',
                        icon: const Icon(Icons.drive_folder_upload_outlined),
                        onPressed: _exporting ? null : _openExportPicker,
                      ),
              if (tasks.isNotEmpty)
                IconButton(
                  tooltip: '清空全部下载',
                  icon: const Icon(Icons.delete_sweep_outlined),
                  onPressed: _exporting
                      ? null
                      : () => _confirmClearAll(context),
                ),
            ],
          ),
          body: CenteredContent(
            child: tasks.isEmpty
                ? const EmptyView(
                    message: '暂无离线下载\n可在短剧详情页或选集面板下载分集',
                  )
                : Column(
                    children: [
                      _summary(context, svc),
                      Expanded(
                        child: ListView.separated(
                          padding: EdgeInsets.only(
                            top: 2,
                            bottom: AppLayout.scrollBottom(context,
                                mobileInset: 32),
                          ),
                          itemCount: tasks.length,
                          separatorBuilder: (_, _) =>
                              const Divider(height: 1, indent: 78),
                          itemBuilder: (context, i) =>
                              _taskTile(context, tasks[i]),
                        ),
                      ),
                    ],
                  ),
          ),
        );
      },
    );
  }

  Widget _summary(BuildContext context, DownloadService svc) {
    final outline = Theme.of(context).colorScheme.outline;
    final active = svc.activeCount;
    final parts = <String>[
      '已完成 ${svc.completedCount} 集',
      if (active > 0) '进行中 $active 集',
      '共 ${CacheService.formatSize(svc.totalBytes)}',
    ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
      child: Row(
        children: [
          Icon(Icons.offline_pin_rounded, size: 16, color: outline),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              parts.join(' · '),
              style: TextStyle(fontSize: 12, color: outline),
            ),
          ),
        ],
      ),
    );
  }

  Widget _taskTile(BuildContext context, DownloadTask task) {
    final seed = Theme.of(context).colorScheme.primary;
    final outline = Theme.of(context).colorScheme.outline;
    final completed = task.isCompleted;
    final failed = task.status == DownloadStatus.failed;
    final downloading = task.status == DownloadStatus.downloading;
    final queued = task.status == DownloadStatus.queued;

    final String subtitle;
    if (completed) {
      subtitle = '已完成 · ${CacheService.formatSize(task.receivedBytes)} · 点击离线播放';
    } else if (downloading) {
      subtitle = task.receivedBytes > 0
          ? '下载中 ${(task.progress * 100).round()}% · '
              '${CacheService.formatSize(task.receivedBytes)}'
              '${task.totalBytes > 0 ? ' / ${CacheService.formatSize(task.totalBytes)}' : ''}'
          : '正在解析播放地址…';
    } else if (queued) {
      subtitle = '排队等待下载';
    } else {
      subtitle = task.error.isEmpty ? '下载失败，点击重试' : task.error;
    }

    return ListTile(
      contentPadding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
      leading: task.coverUrl.isEmpty
          ? Container(
              width: 52,
              height: 70,
              decoration: BoxDecoration(
                color: outline.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(Icons.movie_outlined, color: outline, size: 22),
            )
          : CoverImage(url: task.coverUrl, width: 52, height: 70),
      title: Text(
        task.dramaTitle.isEmpty ? '未知短剧' : task.dramaTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 3),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '第${task.episodeIndex}集'
              '${task.episodeTitle.isNotEmpty && task.episodeTitle != '第${task.episodeIndex}集' ? ' · ${task.episodeTitle}' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: outline),
            ),
            const SizedBox(height: 2),
            Text(
              subtitle,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.5,
                color: failed ? Colors.redAccent : (completed ? seed : outline),
              ),
            ),
            if (downloading || queued) ...[
              const SizedBox(height: 6),
              LinearProgressIndicator(
                value: downloading && task.totalBytes > 0
                    ? task.progress
                    : null,
                minHeight: 3,
                borderRadius: BorderRadius.circular(4),
              ),
            ],
          ],
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (failed)
            IconButton(
              tooltip: '重试',
              icon: Icon(Icons.refresh_rounded, size: 21, color: seed),
              onPressed: () => DownloadService.instance.retry(task.id),
            ),
          if (downloading || queued)
            IconButton(
              tooltip: '取消下载',
              icon: Icon(Icons.close_rounded, size: 21, color: outline),
              onPressed: () => DownloadService.instance.cancel(task.id),
            )
          else
            IconButton(
              tooltip: '删除下载',
              icon: Icon(Icons.delete_outline_rounded,
                  size: 21, color: outline),
              onPressed: () => DownloadService.instance.remove(task.id),
            ),
          if (completed)
            Icon(Icons.chevron_right_rounded, color: outline.withValues(alpha: 0.5)),
        ],
      ),
      onTap: () {
        if (completed) {
          _playOffline(context, task);
        } else if (failed) {
          DownloadService.instance.retry(task.id);
        }
      },
    );
  }

  void _playOffline(BuildContext context, DownloadTask task) {
    final svc = DownloadService.instance;
    final downloaded = svc.tasks
        .where((t) =>
            t.bookId == task.bookId &&
            svc.completedPathFor(t.bookId, t.episodeIndex) != null)
        .toList()
      ..sort((a, b) => a.episodeIndex.compareTo(b.episodeIndex));
    if (downloaded.isEmpty) return;
    final episodes = [
      for (final t in downloaded)
        Episode(
          itemId: t.episodeItemId,
          index: t.episodeIndex,
          title: t.episodeTitle,
          playable: true,
        ),
    ];
    final initial = episodes.firstWhere(
      (e) => e.index == task.episodeIndex,
      orElse: () => episodes.first,
    );
    final drama = Drama(
      bookId: task.bookId,
      title: task.dramaTitle.isEmpty ? '未知短剧' : task.dramaTitle,
      coverUrl: task.coverUrl,
      abstractText: '',
      tags: const [],
      episodeCount:
          task.episodeCount > 0 ? task.episodeCount : episodes.length,
      readCountText: '',
      statusText: '',
      categoryText: '',
    );
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlayerPage(
          drama: drama,
          episodes: episodes,
          initialEpisode: initial,
        ),
      ),
    );
  }

  /// 打开分集选择面板：勾选要导出的已完成分集（支持全选/取消全选）
  Future<void> _openExportPicker() async {
    final svc = DownloadService.instance;
    final tasks = svc.tasks
        .where((t) =>
            t.isCompleted &&
            svc.completedPathFor(t.bookId, t.episodeIndex) != null)
        .toList()
      ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (tasks.isEmpty || _exporting) return;
    final seed = Theme.of(context).colorScheme.primary;
    final outline = Theme.of(context).colorScheme.outline;
    final selected = <String>{};
    final picked = await showModalBottomSheet<Set<String>>(
      context: context,
      isScrollControlled: true,
      constraints: sheetConstraints(context),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) {
        return StatefulBuilder(
          builder: (sheetContext, setSheet) {
            final allSelected =
                tasks.isNotEmpty && selected.length == tasks.length;
            return SafeArea(
              child: SizedBox(
                height: MediaQuery.sizeOf(sheetContext).height * 0.72,
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '选择要导出的分集',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color: seed,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '已选 ${selected.length}/${tasks.length} 集'
                                  ' · 导出到公共「下载/简剧」目录',
                                  style: TextStyle(
                                      fontSize: 12, color: outline),
                                ),
                              ],
                            ),
                          ),
                          TextButton(
                            onPressed: () {
                              setSheet(() {
                                if (allSelected) {
                                  selected.clear();
                                } else {
                                  selected.addAll(tasks.map((t) => t.id));
                                }
                              });
                            },
                            child: Text(allSelected ? '取消全选' : '全选'),
                          ),
                        ],
                      ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.builder(
                        itemCount: tasks.length,
                        itemBuilder: (context, i) {
                          final t = tasks[i];
                          final checked = selected.contains(t.id);
                          final epTitle = t.episodeTitle ==
                                  '第${t.episodeIndex}集'
                              ? ''
                              : ' ${t.episodeTitle}';
                          return CheckboxListTile(
                            value: checked,
                            dense: true,
                            onChanged: (v) {
                              setSheet(() {
                                if (v == true) {
                                  selected.add(t.id);
                                } else {
                                  selected.remove(t.id);
                                }
                              });
                            },
                            title: Text(
                              t.dramaTitle.isEmpty ? '未知短剧' : t.dramaTitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontSize: 14, fontWeight: FontWeight.w600),
                            ),
                            subtitle: Text(
                              '第${t.episodeIndex}集$epTitle · '
                              '${CacheService.formatSize(t.receivedBytes)} · '
                              '${ExportService.fileNameFor(t)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.5, color: outline),
                            ),
                          );
                        },
                      ),
                    ),
                    const Divider(height: 1),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                      child: SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: selected.isEmpty
                              ? null
                              : () => Navigator.pop(
                                  sheetContext, Set<String>.from(selected)),
                          icon: const Icon(Icons.drive_folder_upload_outlined,
                              size: 19),
                          label: Text('导出已选（${selected.length} 集）'),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    if (picked == null || picked.isEmpty || !mounted) return;
    final chosen = tasks.where((t) => picked.contains(t.id)).toList();
    if (chosen.isNotEmpty) await _doExport(chosen);
  }

  Future<void> _doExport(List<DownloadTask> tasks) async {
    if (tasks.isEmpty || _exporting) return;
    setState(() => _exporting = true);
    try {
      final result = await ExportService.exportTasks(tasks);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已导出 ${result.count} 集到：${result.directory}',
          ),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 4),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '导出失败：${e.toString().replaceFirst('Exception: ', '')}',
          ),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _confirmClearAll(BuildContext context) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空离线下载', style: TextStyle(fontSize: 17)),
        content: const Text('将删除全部已下载视频与未完成的任务，确定清空吗？',
            style: TextStyle(fontSize: 14)),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('清空'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await DownloadService.instance.clearAll();
  }
}
