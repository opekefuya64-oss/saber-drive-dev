import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdfrx/pdfrx.dart' show PdfViewer;
import 'package:saber/data/drive/drive_demo.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/pages/home/drive_library_page.dart';
import 'package:saber/pages/windows/windows_pdf_reader.dart';

class DriveSelfCheck extends StatefulWidget {
  const new({super.key});

  @override
  State<DriveSelfCheck> createState() => _DriveSelfCheckState();
}

class _DriveSelfCheckState extends State<DriveSelfCheck>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  DemoCheck? _result;
  var _busy = false;
  String? _error;

  Future<void> _run() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await DriveDemo.check(await getTemporaryDirectory());
      final old = _result;
      if (mounted) {
        setState(() => _result = result);
      } else {
        await result.dispose();
      }
      await old?.dispose();
    } catch (error) {
      if (mounted)
        setState(() => _error = '本机自检未通过（${error.runtimeType}）。请保留原始文件。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _edit(DemoCheck result) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await openRecoveredEditor(
        context,
        store: result.store,
        snapshot: result.snapshot,
        sample: true,
        check: () {
          if (!mounted) throw StateError('Page closed');
        },
      );
    } catch (_) {
      if (mounted) setState(() => _error = '未能打开独立副本。请检查剩余空间和笔记库设置。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    unawaited(_result?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final result = _result;
    final theme = Theme.of(context);
    return Card(
      margin: EdgeInsets.zero,
      color: theme.colorScheme.surfaceContainerLow,
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('离线自检', style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              result == null
                  ? '用内置讲义验证保存、PDF 导出和源包恢复。无需登录，不会读取已有笔记。'
                  : '已验证 1 页 PDF 的可搜索文字、${result.strokes} 条笔迹与高亮、附件和文件组摘要。'
                        '\n源包 ${driveSize(result.sourceLength)}  ·  PDF ${driveSize(result.pdfLength)}  ·  仅在本机运行'
                        '${result.nativeVerified ? '\nAndroid 大文件校验通过' : ''}',
            ),
            const SizedBox(height: 10),
            if (_busy) const LinearProgressIndicator(),
            if (_error case final message?)
              Text(message, style: TextStyle(color: theme.colorScheme.error)),
            Wrap(
              spacing: 10,
              children: [
                if (result != null) ...[
                  FilledButton.tonalIcon(
                    icon: const Icon(Icons.picture_as_pdf_outlined),
                    label: const Text('查看导出的 PDF'),
                    onPressed: _busy
                        ? null
                        : Platform.isWindows
                        ? () => WindowsPdfReader.show(
                            context,
                            result.pdf.path,
                            title: '线性代数 · 阅读版',
                          )
                        : () => Navigator.of(context).push<void>(
                            MaterialPageRoute(
                              builder: (_) => Scaffold(
                                appBar: AppBar(title: const Text('阅读版 PDF')),
                                body: PdfViewer.file(result.pdf.path),
                              ),
                            ),
                          ),
                  ),
                  if (FileManager.useLocalNoteGroups)
                    OutlinedButton.icon(
                      icon: const Icon(Icons.edit_note),
                      label: const Text('打开可编辑副本'),
                      onPressed: _busy ? null : () => _edit(result),
                    ),
                ],
                TextButton.icon(
                  icon: Icon(
                    result == null ? Icons.play_circle_outline : Icons.refresh,
                  ),
                  label: Text(result == null ? '运行本机自检' : '重新检查'),
                  onPressed: _busy ? null : _run,
                ),
              ],
            ),
            if (result != null && FileManager.useLocalNoteGroups)
              Text(
                '打开副本会将这份样本保存到本机 Drive Demo 文件夹。',
                style: theme.textTheme.bodySmall,
              ),
          ],
        ),
      ),
    );
  }
}
