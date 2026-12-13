import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_library.dart';
import 'package:saber/data/drive/drive_restore.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/pages/editor/editor.dart';
import 'package:saber/pages/windows/windows_pdf_reader.dart';

String driveIssueLabel(String? code) => switch (code) {
  'network' => '网络不可用、受限或请求过于频繁。任务已保留。',
  'authorization' => '请重新登录并授权 Google Drive。',
  'conflict' => '文件已变化或提交结果不确定。已保留两端数据，请先核对版本。',
  'integrity' => '内容或文件身份校验未通过。请保留本地和云端文件。',
  'format' => '无法完整读取此版本或高保真导出。如有加密或签名，原文件会保留。',
  'local_format' => '这次保存的正文或附件未通过恢复检查。已保留本地版本，修正并保存后会重试。',
  'storage' => '请检查文件是否重名、本地和云端是否有足够空间。',
  'schedule' => '后台任务未能安排，回到前台时会再次检查。',
  'foreground' => '这篇笔记的 PDF 含需要前台渲染的图层。返回应用后会继续处理。',
  'cancelled' => '已取消恢复。点击笔记可重试。',
  'busy' => '另一项恢复仍在进行。若刚刚重启，请在两分钟后重试。',
  _ => '操作未完成，本地笔记已保留。请稍后重试。',
};

String driveSize(int bytes) => bytes < 1024
    ? '$bytes B'
    : bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KiB'
    : '${(bytes / 1048576).toStringAsFixed(1)} MiB';

/// Only an explicit tap copies a synthetic test into the editable notebook.
/// Local edits to this copy are never sent to the demonstration workspace.
Future<void> openRecoveredEditor(
  BuildContext context, {
  required NoteFileGroupStore store,
  required NoteSnapshot snapshot,
  required bool sample,
  required void Function() check,
}) async {
  final destination = FileManager.noteGroups;
  void ensureLocal() {
    check();
    if (!FileManager.useLocalNoteGroups ||
        FileManager.documentsDirectory != destination.root.path) {
      throw const DriveFailure(
        DriveFailureCode.conflict,
        'Local library unavailable',
      );
    }
  }

  ensureLocal();
  final installed = sample
      ? await copyDemoForEditor(
          source: store,
          snapshot: snapshot,
          destination: destination,
          check: ensureLocal,
        )
      : snapshot;
  ensureLocal();
  await FileManager.acceptRestoredNote(installed);
  if (!context.mounted) return;
  ensureLocal();
  await Navigator.of(
    context,
  ).push<void>(MaterialPageRoute(builder: (_) => Editor(path: installed.path)));
}

class DriveLibraryPage extends StatefulWidget {
  const new({super.key, required this.library, this.desktopPreview = false});
  final DriveLibrary library;
  final bool desktopPreview;
  @override
  State<DriveLibraryPage> createState() => _DriveLibraryPageState();
}

class _DriveLibraryPageState extends State<DriveLibraryPage> {
  DriveLibrary get library => widget.library;
  List<LibraryItem>? _items;
  String? _issue, _opening;
  var _query = '';
  String? _status;
  var _busy = false, _cancel = false, _preview = false;
  RestoreStep? _step;
  double? _fraction;
  var _lastPaint = 0;

  @override
  void initState() {
    super.initState();
    unawaited(
      _run(() async {
        await _reload();
        await library.recover();
        if (widget.desktopPreview && mounted) await library.refresh();
      }),
    );
  }

  @override
  void dispose() {
    _cancel = true;
    super.dispose();
  }

  Future<void> _reload() async {
    final entries = await library.listing();
    if (mounted) setState(() => _items = entries);
  }

  String _label(Object error) => driveIssueLabel(switch (error) {
    DriveFailure() => error.code.name,
    DriveDownloadCancelled() => 'cancelled',
    RestoreInProgress() => 'busy',
    FileSystemException() => 'storage',
    FormatException() => 'format',
    StateError() => 'conflict',
    _ => null,
  });

  Future<void> _run(
    Future<void> Function() operation, {
    String? opening,
    bool preview = false,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _issue = null;
      _status = null;
      _cancel = false;
      _opening = opening;
      _preview = preview;
      _step = null;
      _fraction = null;
    });
    try {
      await operation();
    } catch (error) {
      if (mounted)
        setState(
          () => _issue = preview && error is DriveDownloadCancelled
              ? '已取消 PDF 下载。'
              : _label(error),
        );
    } finally {
      if (mounted) {
        try {
          await _reload();
        } catch (error) {
          if (mounted)
            setState(() {
              _items = null;
              _issue = _label(error);
            });
        }
      }
      if (mounted)
        setState(() {
          _busy = false;
          _opening = null;
          _step = null;
          _fraction = null;
        });
    }
  }

  void _refresh() => unawaited(
    _run(() async {
      final count = await library.refresh();
      if (mounted) setState(() => _status = '已核对 $count 篇云端笔记，未下载正文。');
    }),
  );

  void _progress(RestoreStep step, int done, int total) {
    if (!mounted) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_step == step && done < total && now - _lastPaint < 100) return;
    _lastPaint = now;
    setState(() {
      _step = step;
      _fraction = step == .download && total > 0 ? done / total : null;
    });
  }

  void _viewPdf(LibraryItem item) => unawaited(
    _run(
      () => library.viewSamplePdf(
        item.id,
        (pdf) async {
          if (!mounted || _cancel) return;
          setState(() {
            _step = null;
            _fraction = null;
          });
          await WindowsPdfReader.show(
            context,
            pdf.path,
            title: '${item.path.substring(1)}.pdf',
          );
        },
        cancelled: () => _cancel,
        progress: (done, total) => _progress(.download, done, total),
      ),
      opening: item.id,
      preview: true,
    ),
  );

  void _open(LibraryItem item) => unawaited(
    _run(() async {
      final saved = await library.open(
        item.id,
        cancelled: () => _cancel,
        progress: _progress,
      );
      if (!mounted) return;
      setState(() {
        _step = .installed;
        _fraction = null;
      });
      await openRecoveredEditor(
        context,
        store: library.workspace.store,
        snapshot: saved,
        sample: library.workspace.reader,
        check: library.check,
      );
    }, opening: item.id),
  );

  void _pin(LibraryItem item) => unawaited(
    _run(() async {
      if (!item.pinned && item.local == 0) {
        await library.open(
          item.id,
          cancelled: () => _cancel,
          progress: _progress,
        );
      }
      await library.pin(item.id, !item.pinned);
    }, opening: item.id),
  );

  static (String, IconData) _symbol(LibraryState state) => switch (state) {
    .local => ('仅本机', Icons.description_outlined),
    .remote => ('仅云端', Icons.cloud_download_outlined),
    .restoring => ('恢复中', Icons.downloading),
    .pending => ('待同步', Icons.schedule),
    .uploading => ('上传中', Icons.cloud_upload_outlined),
    .partial => ('部分同步', Icons.sync),
    .synced => ('已同步', Icons.cloud_done_outlined),
    .conflict => ('需核对版本', Icons.warning_amber_rounded),
    .error => ('可重试', Icons.error_outline),
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final all = _items ?? const <LibraryItem>[];
    final shown = all
        .where((item) => item.path.toLowerCase().contains(_query))
        .toList();
    final local = all.where((item) => item.local > 0).length;
    final total = all.fold<int>(0, (sum, item) => sum + item.bytes);
    final sample = library.workspace.reader;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.desktopPreview
              ? 'Drive 示例'
              : sample
              ? '样本恢复库'
              : 'Drive 笔记',
        ),
        actions: [
          IconButton(
            onPressed: _busy ? null : _refresh,
            tooltip: '重新读取 Drive 目录',
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 880),
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
              itemCount: shown.length + 1,
              itemBuilder: (context, i) {
                if (i == 0)
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        widget.desktopPreview
                            ? '只读访问 Saber Drive Dev Tests。点击 PDF 图标阅读同版本的 PDF，点击标题则在本机 Drive Demo 文件夹恢复独立副本。'
                            : sample
                            ? '模拟新设备，用独立索引读取测试目录。点开时会在 Drive Demo 文件夹生成可编辑副本，之后的修改只保存在本机。'
                            : '先读取目录，再点开需要的笔记。离线时仍可使用已恢复的本机版本。',
                        style: theme.textTheme.bodyMedium,
                      ),
                      const SizedBox(height: 15),
                      Wrap(
                        spacing: 16,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          FilledButton.tonalIcon(
                            onPressed: _busy ? null : _refresh,
                            icon: const Icon(Icons.cloud_sync_outlined),
                            label: Text(
                              all.isEmpty ? '从 Drive 重建列表' : '核对云端版本',
                            ),
                          ),
                          Text(
                            '本机 $local 篇   ·   仅云端 ${all.length - local} 篇   ·   正文和附件 ${driveSize(total)}',
                          ),
                        ],
                      ),
                      if (_issue case final message?)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(
                            message,
                            style: TextStyle(color: theme.colorScheme.error),
                          ),
                        ),
                      if (_status case final message?)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Text(message),
                        ),
                      const SizedBox(height: 14),
                      if (_busy) ...[
                        LinearProgressIndicator(value: _fraction),
                        if (_step != null)
                          Row(
                            children: [
                              Expanded(
                                child: Text(switch (_step) {
                                  .download =>
                                    '正在下载${_preview ? " PDF" : "源包"}  ${((_fraction ?? 0) * 100).round()}%',
                                  .verify || .unpacked => '正在校验正文和附件',
                                  _ => '正在安装已验证的版本',
                                }),
                              ),
                              if (_step == .download || _step == .verify)
                                TextButton(
                                  onPressed: _cancel
                                      ? null
                                      : () => setState(() => _cancel = true),
                                  child: Text(_cancel ? '取消中' : '取消'),
                                ),
                            ],
                          ),
                      ],
                      if (all.isNotEmpty) ...[
                        TextField(
                          decoration: const InputDecoration(
                            prefixIcon: Icon(Icons.search),
                            hintText: '搜索笔记或文件夹',
                          ),
                          onChanged: (s) =>
                              setState(() => _query = s.trim().toLowerCase()),
                        ),
                        const SizedBox(height: 10),
                        if (shown.isEmpty) const Text('没有匹配的笔记'),
                      ] else if (!_busy &&
                          (_issue == null || widget.desktopPreview))
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 36),
                          child: Text(
                            widget.desktopPreview
                                ? '未找到可用的示例。请确认平板开发版已上传测试样本，并使用同一 Google 账号和项目。也可返回后直接打开本地文件。'
                                : sample
                                ? '还没有恢复记录。请先在同步页生成样本并完成上传。'
                                : '本机列表为空，请先读取云端目录。',
                            textAlign: TextAlign.center,
                          ),
                        ),
                    ],
                  );
                final item = shown[i - 1];
                final (label, icon) = _symbol(item.state);
                final status = item.local == 0
                    ? '云端源包 v${item.source}'
                    : '本机 v${item.local}  ·  源包 v${item.source}';
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    _opening == item.id ? Icons.hourglass_top : icon,
                    color: item.state == .conflict || item.state == .error
                        ? theme.colorScheme.error
                        : theme.colorScheme.primary,
                  ),
                  title: Text(item.path.substring(1)),
                  subtitle: Text(
                    '$label  ·  $status  ·  PDF v${item.pdf}'
                    '${item.error == null ? "" : "\n${driveIssueLabel(item.error)}"}',
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (widget.desktopPreview &&
                          item.pdf > 0 &&
                          item.pdf == item.source &&
                          item.state != .conflict)
                        IconButton(
                          tooltip: '只读查看 PDF',
                          onPressed: _busy ? null : () => _viewPdf(item),
                          icon: const Icon(Icons.picture_as_pdf_outlined),
                        ),
                      IconButton(
                        tooltip: item.pinned ? '取消离线保留' : '始终离线保留',
                        onPressed: _busy ? null : () => _pin(item),
                        icon: Icon(
                          item.pinned
                              ? Icons.push_pin
                              : Icons.push_pin_outlined,
                        ),
                      ),
                    ],
                  ),
                  onTap: _busy ? null : () => _open(item),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
