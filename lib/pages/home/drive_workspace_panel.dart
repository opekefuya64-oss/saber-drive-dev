import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:saber/data/drive/drive_runtime.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/pages/home/drive_library_page.dart';

class DriveWorkspacePanel extends StatefulWidget {
  const new({super.key, required this.session});
  final DriveRuntime session;

  @override
  State<DriveWorkspacePanel> createState() => _DriveWorkspacePanelState();
}

class _DriveWorkspacePanelState extends State<DriveWorkspacePanel> {
  DriveWorkspace get space => widget.session.workspace;
  DriveStatus? status;
  var busy = false;
  String? problem;
  String? result;

  @override
  void initState() {
    super.initState();
    widget.session.changes.addListener(_refresh);
    unawaited(_refresh());
  }

  @override
  void dispose() {
    widget.session.changes.removeListener(_refresh);
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final latest = await space.status();
      if (!mounted) return;
      setState(() => status = latest);
    } catch (_) {
      if (mounted) setState(() => problem = 'storage');
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      problem = null;
      result = null;
    });
    try {
      await action();
      await _refresh();
    } catch (_) {
      if (mounted) setState(() => problem = 'interrupted');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void _options(DriveOptions next) {
    unawaited(
      _run(() async {
        await space.setOptions(next);
        await widget.session.arm();
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sample = space.space == DriveSpace.sample;
    final options = space.options;
    final jobs = status?.jobs ?? [];
    final pending = jobs.map((e) => e['note_id']).toSet().length;
    final problems = {
      ?problem,
      ?widget.session.issue,
      for (final job in jobs) ?job['last_error'] as String?,
    };
    final notes = status?.notes ?? [];
    final times = notes.map((n) => n['synced_at']).whereType<int>().toList()
      ..sort();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: 32),
        Text(
          sample ? '样本同步与恢复' : '我的 Drive 笔记',
          style: Theme.of(context).textTheme.titleLarge,
        ),
        const SizedBox(height: 6),
        Text(
          sample
              ? '在独立目录中生成一份可恢复的 .sba 源包和一份阅读用 PDF。'
              : '只登记启用后新建的笔记。Drive 可直接读取 PDF 和源包，'
                    '此处不使用 Nextcloud 端到端加密。请只在一台设备上编辑。',
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(sample ? '自动同步生成的样本' : '自动同步新建笔记'),
          value: options.automatic,
          onChanged: busy
              ? null
              : (on) => _options(options.copyWith(automatic: on)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('自动导出阅读版 PDF'),
          value: options.pdf,
          onChanged: busy ? null : (on) => _options(options.copyWith(pdf: on)),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('仅通过 Wi-Fi 同步'),
          value: options.wifiOnly,
          onChanged: busy
              ? null
              : (on) => _options(options.copyWith(wifiOnly: on)),
        ),
        Text(
          '待同步 $pending 篇  ·  最近确认 ${times.isNotEmpty ? DateTime.fromMillisecondsSinceEpoch(times.last).toLocal().toString().split(".").first : "暂无"}',
        ),
        for (final message in problems)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              driveIssueLabel(message),
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        if (busy) const LinearProgressIndicator(),
        if (result case final text?) Text(text),
        Wrap(
          spacing: 10,
          children: [
            if (sample)
              FilledButton.tonalIcon(
                onPressed: busy
                    ? null
                    : () => _run(() async {
                        final snapshot = await space.generate();
                        await widget.session.arm();
                        result = '样本版本 ${snapshot.version} 已在本机提交';
                      }),
                icon: const Icon(Icons.draw_outlined),
                label: const Text('生成或更新样本'),
              ),
            OutlinedButton.icon(
              onPressed: busy
                  ? null
                  : () => _run(() => widget.session.sync(manual: true)),
              icon: const Icon(Icons.sync),
              label: const Text('立即同步'),
            ),
            OutlinedButton.icon(
              onPressed: busy
                  ? null
                  : () => _run(() async {
                      final reader = await widget.session.openLibrary();
                      if (!context.mounted) return;
                      await Navigator.of(context).push<void>(
                        MaterialPageRoute(
                          builder: (_) => DriveLibraryPage(library: reader),
                        ),
                      );
                    }),
              icon: const Icon(Icons.cloud_download_outlined),
              label: Text(sample ? '重建列表与恢复样本' : '从 Drive 恢复笔记'),
            ),
            IconButton(
              onPressed: busy ? null : _refresh,
              icon: const Icon(Icons.refresh),
              tooltip: '刷新状态',
            ),
          ],
        ),
        for (final note in notes.take(6))
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(note['path'] as String),
            subtitle: Text(
              '本地 v${note["local_version"]}   Source v${note["source_version"]}   PDF v${note["pdf_version"]}',
            ),
            trailing: Icon(
              note['source_issue'] != null || note['pdf_issue'] != null
                  ? Icons.warning_amber_rounded
                  : note['cloud_only'] == 1
                  ? Icons.cloud_download_outlined
                  : jobs.any((j) => j['note_id'] == note['id'])
                  ? Icons.cloud_upload_outlined
                  : note['local_version'] == note['source_version'] &&
                        note['local_version'] == note['pdf_version']
                  ? Icons.cloud_done_outlined
                  : Icons.description_outlined,
            ),
          ),
      ],
    );
  }
}
