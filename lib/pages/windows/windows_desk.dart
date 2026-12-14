import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/pages/editor/editor.dart';
import 'package:saber/pages/home/drive_self_check.dart';
import 'package:saber/pages/windows/windows_drive_panel.dart';
import 'package:saber/pages/windows/windows_pdf_reader.dart';

class WindowsDesk extends StatefulWidget {
  const new({super.key});

  static Future<void> show(BuildContext context) =>
      Navigator.of(context)
          .push<void>(MaterialPageRoute(builder: (_) => const WindowsDesk()));

  @override
  State<WindowsDesk> createState() => _WindowsDeskState();
}

class _WindowsDeskState extends State<WindowsDesk> {
  var _busy = false;

  Future<void> _import() async {
    if (_busy || !FileManager.useLocalNoteGroups) return;
    setState(() => _busy = true);
    try {
      final file = await FilePicker.pickFile(
        dialogTitle: '选择一份 .sba 笔记备份',
        type: FileType.custom,
        allowedExtensions: const ['sba'],
      );
      final path = file?.path;
      if (path == null || !mounted) return;
      if (!path.toLowerCase().endsWith('.sba') ||
          !FileManager.useLocalNoteGroups) {
        throw const FormatException();
      }
      final installed = await FileManager.importFile(path, '/');
      if (!mounted || installed == null) return;
      await Navigator.of(
        context,
      ).push<void>(MaterialPageRoute(builder: (_) => Editor(path: installed)));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('未能恢复这份备份。请确认它包含完整的 main.sbn2 和附件，并检查磁盘空间。'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _folder() async {
    try {
      final directory = FileManager.documentsDirectory;
      await Directory(directory).create(recursive: true);
      final system = Platform.environment['SystemRoot'];
      if (system == null) throw const FileSystemException();
      await Process.start('$system\\explorer.exe', [
        directory,
      ], mode: ProcessStartMode.detached);
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法打开笔记文件夹。请检查本机的存储目录。')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final local = FileManager.useLocalNoteGroups;
    return Scaffold(
      appBar: AppBar(title: const Text('阅读与恢复')),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: ListView(
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 36),
              children: [
                Card(
                  margin: EdgeInsets.zero,
                  elevation: 0,
                  color: colors.primaryContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(22),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.menu_book_outlined,
                              color: colors.onPrimaryContainer,
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                '阅读 PDF',
                                style: theme.textTheme.titleLarge?.copyWith(
                                  color: colors.onPrimaryContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          local
                              ? '只读打开课件，按 F3 查找文字。要写笔记，点击“新建批注副本”从当前页开始，原文件保持不变。'
                              : '只读打开电脑上的课件，按 F3 查找文字。',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: colors.onPrimaryContainer,
                          ),
                        ),
                        const SizedBox(height: 18),
                        FilledButton.icon(
                          onPressed: () => WindowsPdfReader.pick(context),
                          icon: const Icon(Icons.folder_open_outlined),
                          label: const Text('选择 PDF'),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 22),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text('本机笔记', style: theme.textTheme.titleMedium),
                ),
                const SizedBox(height: 8),
                ListTile(
                  leading: const Icon(Icons.restore_page_outlined),
                  title: const Text('从 .sba 恢复副本'),
                  subtitle: Text(
                    local
                        ? '校验正文与附件后，新建一份可编辑的本地笔记。同名笔记会自动编号。'
                        : '当前笔记库正在使用其他同步后端。',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  enabled: local && !_busy,
                  onTap: _import,
                ),
                if (_busy) const LinearProgressIndicator(),
                ListTile(
                  leading: const Icon(Icons.folder_outlined),
                  title: const Text('打开开发版笔记目录'),
                  subtitle: Text(
                    FileManager.documentsDirectory,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.open_in_new),
                  onTap: _folder,
                ),
                if (local)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                    child: Text(
                      '要导出当前笔记，打开编辑器按 Ctrl+Shift+S，再选择 PDF 或 SBA。',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                const SizedBox(height: 14),
                const DriveSelfCheck(),
                if (local) ...[
                  const SizedBox(height: 16),
                  const WindowsDrivePanel(),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
