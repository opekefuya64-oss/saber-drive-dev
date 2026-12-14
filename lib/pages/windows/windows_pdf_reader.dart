import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/windows/windows_pdf_note.dart';
import 'package:saber/pages/editor/editor.dart';

/// A viewer by default. Only a user-picked local PDF offers a separate,
/// explicit copy action. Temporary and Drive previews always stay read-only.
class WindowsPdfReader extends StatefulWidget {
  const new({
    super.key,
    required this.document,
    required this.title,
    this.annotate,
  });
  final PdfDocument document;
  final String title;
  final Future<String> Function(int pageNumber, int pageCount)? annotate;

  static Future<void> pick(BuildContext context) async {
    try {
      final picked = await FilePicker.pickFile(
        type: FileType.custom,
        allowedExtensions: const ['pdf'],
        dialogTitle: '选择要阅读的 PDF',
      );
      final path = picked?.path;
      if (!context.mounted || path == null) return;
      if (p.extension(path).toLowerCase() != '.pdf' ||
          !File(path).existsSync()) {
        throw const FormatException();
      }
      await show(context, path, localFile: true);
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('未能打开文件，请选择本机可读取的 PDF。')));
      }
    }
  }

  static Future<void> show(
    BuildContext context,
    String path, {
    String? title,
    bool localFile = false,
  }) async {
    PdfDocument? opened;
    try {
      await pdfrxFlutterInitialize();
      final source = File(path);
      final stat = localFile ? source.statSync() : null;
      final document = opened = await PdfDocument.openFile(
        path,
        useProgressiveLoading: true,
      );
      if (!context.mounted) return;
      final route = MaterialPageRoute<void>(
        builder: (_) => WindowsPdfReader(
          document: document,
          title: title ?? p.basename(path),
          annotate: stat != null && FileManager.useLocalNoteGroups
              ? (page, count) => _localCopy(source, stat, page, count)
              : null,
        ),
      );
      await Navigator.of(context).push(route);
      // Keep the file available for the closing animation and release the
      // native handle before a temporary preview is removed on Windows.
      await route.completed;
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('无法打开 PDF。请确认文件完整且未受密码保护。')),
        );
      }
    } finally {
      await opened?.dispose();
    }
  }

  static Future<String> _localCopy(
    File input,
    FileStat opened,
    int page,
    int count,
  ) async {
    final store = FileManager.noteGroups;
    void check() {
      if (!FileManager.useLocalNoteGroups ||
          FileManager.documentsDirectory != store.root.path) {
        throw StateError('Local library changed');
      }
    }

    check();
    final name = p.basenameWithoutExtension(input.path).trim();
    final title =
        name.length <= 84 &&
            FileManager.validateFilename(name) == null &&
            !Editor.isReservedPath('/$name') &&
            !name.startsWith('.')
        ? '$name · 批注'
        : 'PDF 批注';
    final path = await FileManager.suffixFilePathToMakeItUnique('/$title');
    final result = await createWindowsPdfNote(
      input: input,
      opened: opened,
      pageNumber: page,
      pageCount: count,
      store: store,
      path: path,
      check: check,
      installed: FileManager.acceptRestoredNote,
    );
    check();
    return result.path;
  }

  @override
  State<WindowsPdfReader> createState() => _WindowsPdfReaderState();
}

class _WindowsPdfReaderState extends State<WindowsPdfReader> {
  final _viewer = PdfViewerController();
  late final _search = PdfTextSearcher(_viewer);
  final _focus = FocusNode();
  final _text = TextEditingController();
  var _page = 1, _total = 0;
  var _find = false, _copying = false;

  Future<void> _annotate() async {
    final action = widget.annotate;
    if (action == null || _copying || _total == 0) return;
    setState(() => _copying = true);
    String? path;
    try {
      path = await action(_page, _total);
    } catch (error) {
      if (mounted) {
        final message = error is PdfInputChanged
            ? '原 PDF 已发生变化，请重新打开后再批注。'
            : '未能打开批注副本。请检查剩余空间和文件完整性。原 PDF 不受影响。';
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      }
    } finally {
      if (mounted) setState(() => _copying = false);
    }
    if (!mounted || path == null || ModalRoute.of(context)?.isCurrent != true)
      return;
    await Navigator.of(context)
        .push<void>(MaterialPageRoute(builder: (_) => Editor(path: path)));
  }

  late final _document = PdfViewer(
    PdfDocumentRefDirect(widget.document, autoDispose: false),
    controller: _viewer,
    params: PdfViewerParams(
      textSelectionParams: const PdfTextSelectionParams(),
      pagePaintCallbacks: [_search.pageTextMatchPaintCallback],
      onViewerReady: (document, controller) {
        if (mounted) {
          setState(() {
            _total = document.pages.length;
            _page = controller.pageNumber ?? 1;
          });
        }
      },
      onPageChanged: (page) {
        if (mounted && page != null && page != _page)
          setState(() => _page = page);
      },
      errorBannerBuilder: (_, _, _, _) => const Center(
        child: Card(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text('无法读取此 PDF。请检查文件是否完整或受密码保护。'),
          ),
        ),
      ),
    ),
  );

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_findKey);
    _search.addListener(_update);
  }

  // The PDF view and its selection layer each manage a focus scope. Dispatch
  // Find before the focused canvas and only for the top-most reader.
  KeyEventResult _findKey(KeyEvent event) {
    if (event is! KeyDownEvent ||
        !mounted ||
        ModalRoute.of(context)?.isCurrent != true) {
      return KeyEventResult.ignored;
    }
    final keyboard = HardwareKeyboard.instance;
    if (((event.logicalKey == LogicalKeyboardKey.keyF ||
                event.physicalKey == PhysicalKeyboardKey.keyF) &&
            keyboard.isControlPressed &&
            !keyboard.isAltPressed) ||
        event.logicalKey == LogicalKeyboardKey.f3) {
      if (event.logicalKey == LogicalKeyboardKey.f3 && _search.hasMatches) {
        if (keyboard.isShiftPressed) {
          _search.goToPrevMatch();
        } else {
          _search.goToNextMatch();
        }
      } else {
        _showFind();
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _update() {
    if (mounted && _find) setState(() {});
  }

  void _showFind() {
    setState(() => _find = true);
    _focus.requestFocus();
    _text.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _text.text.length,
    );
  }

  void _closeFind() {
    _search.resetTextSearch();
    _text.clear();
    _focus.unfocus();
    setState(() => _find = false);
  }

  void _go(int page) {
    if (_viewer.isReady && page >= 1 && page <= _total) {
      _viewer.goToPage(pageNumber: page);
    }
  }

  Future<void> _jump() async {
    final number = await showDialog<int>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('跳转到页面'),
        content: TextField(
          autofocus: true,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          decoration: InputDecoration(hintText: '1 – $_total，按回车跳转'),
          onSubmitted: (value) {
            final page = int.tryParse(value) ?? 0;
            if (page >= 1 && page <= _total) Navigator.pop(dialog, page);
          },
        ),
      ),
    );
    if (mounted && number != null) _go(number);
  }

  @override
  Widget build(BuildContext context) {
    final ready = _total > 0;
    final colors = Theme.of(context).colorScheme;
    final count = _search.matches.length;
    final result = _search.searchError != null
        ? '搜索出错'
        : _text.text.isEmpty
        ? ''
        : count == 0
        ? (_search.isSearching ? '查找中' : '无结果')
        : '${(_search.currentIndex ?? 0) + 1} / $count';
    return PopScope(
      canPop: !_copying,
      child: CallbackShortcuts(
        bindings: {
          if (_find)
            const SingleActivator(LogicalKeyboardKey.escape): _closeFind,
          if (!_find) ...{
            const SingleActivator(LogicalKeyboardKey.pageDown): () =>
                _go(_page + 1),
            const SingleActivator(LogicalKeyboardKey.pageUp): () =>
                _go(_page - 1),
          },
        },
        child: Focus(
          autofocus: true,
          child: Scaffold(
            appBar: AppBar(
              title: Text(widget.title, overflow: TextOverflow.ellipsis),
              actions: [
                if (widget.annotate != null)
                  if (MediaQuery.sizeOf(context).width >= 620)
                    TextButton.icon(
                      onPressed: ready && !_copying ? _annotate : null,
                      icon: const Icon(Icons.edit_note),
                      label: const Text('新建批注副本'),
                    )
                  else
                    IconButton(
                      tooltip: '新建本机批注副本',
                      onPressed: ready && !_copying ? _annotate : null,
                      icon: const Icon(Icons.edit_note),
                    ),
                IconButton(
                  tooltip: '查找文字  F3 / Ctrl+F',
                  icon: const Icon(Icons.search),
                  onPressed: _find ? _closeFind : _showFind,
                ),
                IconButton(
                  tooltip: '缩小',
                  icon: const Icon(Icons.remove),
                  onPressed: ready ? () => _viewer.zoomDown() : null,
                ),
                IconButton(
                  tooltip: '放大',
                  icon: const Icon(Icons.add),
                  onPressed: ready ? () => _viewer.zoomUp() : null,
                ),
                const SizedBox(width: 8),
              ],
            ),
            body: Column(
              children: [
                if (_find)
                  Material(
                    color: colors.surfaceContainerLow,
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 640),
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(12, 6, 8, 8),
                          child: Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  autofocus: true,
                                  focusNode: _focus,
                                  controller: _text,
                                  enabled: ready,
                                  decoration: const InputDecoration(
                                    isDense: true,
                                    hintText: '查找 PDF 文字',
                                    border: OutlineInputBorder(),
                                  ),
                                  onChanged: (value) {
                                    if (value.isEmpty) {
                                      _search.resetTextSearch();
                                    } else {
                                      _search.startTextSearch(value);
                                    }
                                    _update();
                                  },
                                  onSubmitted: (s) {
                                    if (_search.hasMatches) {
                                      _search.goToNextMatch();
                                    } else if (s.isNotEmpty) {
                                      _search.startTextSearch(
                                        s,
                                        searchImmediately: true,
                                      );
                                    }
                                    _focus.requestFocus();
                                  },
                                ),
                              ),
                              const SizedBox(width: 12),
                              Text(
                                result,
                                style: Theme.of(context).textTheme.labelMedium,
                              ),
                              IconButton(
                                tooltip: '上一个匹配项',
                                onPressed: count > 0
                                    ? _search.goToPrevMatch
                                    : null,
                                icon: const Icon(Icons.keyboard_arrow_up),
                              ),
                              IconButton(
                                tooltip: '下一个匹配项',
                                onPressed: count > 0
                                    ? _search.goToNextMatch
                                    : null,
                                icon: const Icon(Icons.keyboard_arrow_down),
                              ),
                              IconButton(
                                tooltip: '关闭查找',
                                onPressed: _closeFind,
                                icon: const Icon(Icons.close),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                if (_copying) ...[
                  const LinearProgressIndicator(),
                  const Padding(
                    padding: EdgeInsets.all(8),
                    child: Text('正在保存本机副本，原 PDF 保持不变…'),
                  ),
                ],
                Expanded(child: _document),
                if (ready)
                  SafeArea(
                    top: false,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        IconButton(
                          tooltip: '上一页',
                          onPressed: _page > 1 ? () => _go(_page - 1) : null,
                          icon: const Icon(Icons.chevron_left),
                        ),
                        TextButton(
                          onPressed: _jump,
                          child: Text('第 $_page / $_total 页'),
                        ),
                        IconButton(
                          tooltip: '下一页',
                          onPressed: _page < _total
                              ? () => _go(_page + 1)
                              : null,
                          icon: const Icon(Icons.chevron_right),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_findKey);
    _search.removeListener(_update);
    _search.dispose();
    _focus.dispose();
    _text.dispose();
    super.dispose();
  }
}
