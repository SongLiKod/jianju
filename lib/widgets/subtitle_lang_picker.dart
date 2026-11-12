import 'package:flutter/material.dart';

import '../core/constants/app_constants.dart';
import '../core/theme/responsive.dart';

/// 字幕目标语言选择器（设置页与播放器字幕弹层共用）。
///
/// 返回所选语言 code（`AppConstants.subtitleLangLabels`），取消返回 null。
/// 项目约定：所有枚举选择一律用 bottom sheet + ListTile，不用 Dropdown。
Future<String?> pickSubtitleTargetLang(BuildContext context, String current) {
  return showModalBottomSheet<String>(
    context: context,
    constraints: sheetConstraints(context),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetContext) {
      final seed = Theme.of(sheetContext).colorScheme.primary;
      final outline = Theme.of(sheetContext).colorScheme.outline;
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Row(
                children: [
                  Text('字幕目标语言',
                      style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: seed)),
                  const Spacer(),
                  Text('自动识别源语言',
                      style: TextStyle(fontSize: 12, color: outline)),
                ],
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                children: [
                  for (final entry in AppConstants.subtitleLangLabels.entries)
                    ListTile(
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      leading: entry.key == current
                          ? Icon(Icons.check_rounded, color: seed, size: 20)
                          : const SizedBox(width: 20),
                      title: Text(entry.value),
                      selected: entry.key == current,
                      selectedColor: seed,
                      onTap: () => Navigator.pop(sheetContext, entry.key),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      );
    },
  );
}
