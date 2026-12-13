import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/windows/windows_drive.dart';
import 'package:saber/data/windows/windows_oauth.dart';
import 'package:saber/pages/home/drive_library_page.dart';
import 'package:url_launcher/url_launcher.dart';

class WindowsDrivePanel extends StatefulWidget {
  const new({super.key, this.reader});
  final WindowsDrive? reader;

  @override
  State<WindowsDrivePanel> createState() => _WindowsDrivePanelState();
}

class _WindowsDrivePanelState extends State<WindowsDrivePanel> {
  static WindowsDrive? _session;
  late final WindowsDrive _reader =
      widget.reader ??
      (_session ??= WindowsDrive(
        support: Directory(
          p.join(FileManager.getRootDirectory().parent.path, 'Reader'),
        ),
        oauth: WindowsOAuth(
          browser: (url) =>
              launchUrl(url, mode: LaunchMode.externalApplication),
        ),
      ));
  var _busy = true, _remember = false, _loggingIn = false, _vaultIssue = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _run(_reader.restore);
  }

  @override
  void dispose() {
    if (_loggingIn) _reader.cancel();
    super.dispose();
  }

  String _label(Object error) => switch (error) {
    WindowsLoginIssue.configuration =>
      '请选择 Google Cloud 下载的“桌面应用”客户端 JSON。Android 和 Web 客户端不适用。',
    WindowsLoginIssue.browser => '无法启动系统浏览器或本机回调，请重试。',
    WindowsLoginIssue.denied => '未获得仅限本应用文件的授权。没有读取 Drive 文件。',
    WindowsLoginIssue.timedOut => '登录已超时，可重新连接。',
    WindowsLoginIssue.cancelled => '已取消登录。',
    WindowsLoginIssue.network => '连接 Google 失败，请检查网络后重试。',
    WindowsLoginIssue.credentials => '授权凭据无效或已失效，请重新连接。',
    WindowsLoginIssue.vault => '无法使用本机保存的登录信息。可以清除本机登录后重新连接。',
    WindowsLoginIssue.account => '账号已变化，请先断开再连接。',
    DriveFailure() => driveIssueLabel(error.code.name),
    _ => '未能连接。请核对桌面客户端、Drive API 和本机存储空间。',
  };

  Future<void> _run(Future<void> Function() work) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await work();
      _vaultIssue = false;
    } catch (error) {
      _error = _label(error);
      _vaultIssue = error == WindowsLoginIssue.vault;
    } finally {
      if (mounted)
        setState(() {
          _busy = false;
          _loggingIn = false;
        });
    }
  }

  Future<void> _connect() => _run(() async {
    final file = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: const ['json'],
      dialogTitle: '选择 Google OAuth 桌面客户端 JSON',
    );
    if (file?.path == null || !mounted) return;
    final client = await DesktopClient.read(File(file!.path!));
    if (!mounted) return;
    setState(() => _loggingIn = true);
    await _reader.connect(client, remember: _remember);
  });

  Future<void> _open() => _run(() async {
    final library = _reader.library();
    await library.workspace.prepare();
    if (!mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) =>
            DriveLibraryPage(library: library, desktopPreview: true),
      ),
    );
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final connected = _reader.connected;
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: colors.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.cloud_outlined, color: colors.primary),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Google Drive',
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.secondaryContainer,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 5,
                    ),
                    child: Text(
                      '只读测试',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colors.onSecondaryContainer,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              connected
                  ? '${_reader.verified ? "已验证" : "本机已记住"}账号 ${_reader.accountLabel}  ·  ${_reader.remembered ? "可在本机续期" : "仅本次运行"}'
                  : '可选。使用与平板同一项目的 Google OAuth 桌面客户端 JSON，通过系统浏览器登录。',
            ),
            const SizedBox(height: 5),
            Text(
              '仅查看 Saber Drive Dev Tests 中的示例，支持阅读 PDF 和恢复本地副本。不会向 Drive 写入文件。',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            if (!connected && !_loggingIn && !_vaultIssue)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _remember,
                onChanged: _busy
                    ? null
                    : (v) => setState(() => _remember = v ?? false),
                title: const Text('在此电脑记住登录'),
                subtitle: const Text('使用 Windows 当前用户的加密存储保管续期凭据。'),
              ),
            if (_loggingIn)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 10),
                child: Text('请在系统浏览器中确认账号和权限。三分钟内有效。'),
              ),
            if (_busy) const LinearProgressIndicator(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(_error!, style: TextStyle(color: colors.error)),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 10,
              runSpacing: 6,
              children: [
                if (_loggingIn)
                  OutlinedButton(
                    onPressed: _reader.cancel,
                    child: const Text('取消登录'),
                  )
                else if (connected)
                  FilledButton.tonalIcon(
                    onPressed: _busy ? null : _open,
                    icon: const Icon(Icons.snippet_folder_outlined),
                    label: const Text('查看 Drive 示例'),
                  )
                else if (!_vaultIssue)
                  FilledButton.tonalIcon(
                    onPressed: _busy ? null : _connect,
                    icon: const Icon(Icons.login),
                    label: const Text('选择 JSON 并登录'),
                  ),
                if (connected || _vaultIssue)
                  TextButton(
                    onPressed: _busy ? null : () => _run(_reader.disconnect),
                    child: const Text('清除本机登录'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
