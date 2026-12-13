import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/windows/windows_export.dart';
import 'package:saber/pages/windows/windows_pdf_reader.dart';

/// Export the committed versions the user picked, without selecting a
/// destination filename that could replace another file.
Future<void> exportWindowsNotes(
  BuildContext context,
  List<String> paths, {
  required bool pdf,
  NoteSnapshot? captured,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final scaffold = Scaffold.maybeOf(context);
  void message(String text, {File? open}) {
    if (!messenger.mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          action: open == null || scaffold == null
              ? null
              : SnackBarAction(
                  label: '阅读 PDF',
                  onPressed: () {
                    if (scaffold.mounted)
                      WindowsPdfReader.show(scaffold.context, open.path);
                  },
                ),
        ),
      );
  }

  if (!FileManager.useLocalNoteGroups || paths.isEmpty) {
    message('请在开发版的本地笔记库中选择已保存的笔记。');
    return;
  }
  final store = FileManager.noteGroups;
  final format = pdf ? 'PDF' : 'SBA';
  try {
    final versions = <NoteSnapshot>[];
    for (final path in List.of(paths)) {
      final version = captured ?? await store.open(path, adopt: true);
      if (version == null || version.path != path) {
        message('找不到完整的已保存版本。请先在编辑器中保存这篇笔记。');
        return;
      }
      versions.add(version);
    }
    if (!context.mounted) return;
    final selected = await FilePicker.pickDirectory(
      dialogTitle: '选择 $format 导出文件夹 · 同名文件将自动编号',
    );
    if (selected == null || !context.mounted) return;
    if (selected.scheme != 'file' ||
        !FileManager.useLocalNoteGroups ||
        store.root.path != FileManager.documentsDirectory) {
      message('笔记库或保存位置已变化，请重新选择。');
      return;
    }
    final folder = Directory.fromUri(selected);
    message('正在从已保存的版本生成 $format…');
    final result = await WindowsExport().write(
      store: store,
      versions: versions,
      folder: folder,
      pdf: pdf,
    );
    message(
      result.length == 1
          ? '已导出 ${p.basename(result.single.path)}  ·  ${folder.path}'
          : '已导出 ${result.length} 份 $format 到 ${folder.path}',
      open: pdf ? result.singleOrNull : null,
    );
  } on ExportInsideLibrary {
    message('请选择笔记库以外的文件夹，例如“下载”。');
  } on FileSystemException {
    message('导出未全部完成。请检查剩余空间、目录权限或换一个较短的路径。');
  } catch (_) {
    message('无法完整生成 $format。请检查附件或受保护的 PDF。已保存的笔记不受影响。');
  }
}
