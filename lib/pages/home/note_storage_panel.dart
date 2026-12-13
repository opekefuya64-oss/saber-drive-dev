import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/note_storage/note_storage_usage.dart';
import 'package:saber/pages/home/drive_library_page.dart';

/// Opened on demand without OAuth. The dialog has no file mutation actions.
class NoteStoragePanel extends StatelessWidget {
  const new({super.key});

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    icon: const Icon(Icons.storage_outlined),
    label: const Text('查看本机笔记占用'),
    onPressed: () {
      final usage = NoteStorageUsage.measure(FileManager.getRootDirectory());
      unawaited(
        showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('本机笔记占用'),
            scrollable: true,
            content: FutureBuilder(
              future: usage,
              builder: (context, state) {
                if (state.hasError) return const Text('暂时无法读取当前笔记目录。');
                final result = state.data;
                if (result == null) return const LinearProgressIndicator();
                return _UsageDetails(result);
              },
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('关闭'),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _UsageDetails extends StatelessWidget {
  const new(this.stats);
  final NoteStorageUsage stats;

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme;
    return SizedBox(
      width: 380,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '${stats.notes} 篇  ·  ${driveSize(stats.total)}',
            style: style.headlineSmall,
          ),
          const SizedBox(height: 12),
          if (FileManager.hadIndexWarning) ...[
            Text(
              '本次运行曾遇到索引或同步队列异常。请保留本机文件，重新打开应用并核对版本。暂时不要依赖云端副本。',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            const SizedBox(height: 12),
          ],
          for (final (label, size) in [
            ('笔记正文', stats.body),
            ('PDF 底稿及其他附件', stats.attachments),
            ('预览图', stats.previews),
            ('受保护的版本与共享附件', stats.blobs),
            ('索引与恢复日志', stats.metadata),
            ('写入、上传及恢复暂存', stats.working),
            ('其他文件', stats.other),
          ])
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 3),
              child: Row(
                children: [
                  Expanded(child: Text(label)),
                  const SizedBox(width: 12),
                  Text(driveSize(size)),
                ],
              ),
            ),
          const SizedBox(height: 8),
          Text(
            '按当前笔记目录的文件长度估算，不含独立云端测试区。'
            '${stats.skipped == 0 ? "" : "有 ${stats.skipped} 项未计入。"}',
            style: style.bodySmall,
          ),
          const Divider(height: 24),
          const SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('自动释放本地正本'),
            subtitle: Text('关闭，等待真机同步与重装恢复验收'),
            value: false,
            onChanged: null,
          ),
          const Text('尚未确认可安全释放的空间。所有本地正本都会保留。'),
        ],
      ),
    );
  }
}
