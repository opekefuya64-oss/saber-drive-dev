import 'dart:io';

import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:saber/data/is_this_a_test.dart';
import 'package:saber/i18n/strings.g.dart';
import 'package:saber/pages/windows/windows_desk.dart';
import 'package:saber/pages/windows/windows_pdf_reader.dart';

class const Welcome({super.key}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final textTheme = TextTheme.of(context);
    return Center(
      child: Padding(
        padding: const .all(8),
        child: Column(
          mainAxisAlignment: .center,
          children: [
            SvgPicture.asset(
              'assets/images/undraw_learning_sketching_nd4f.svg',
              width: 300,
              height: 188,
              excludeFromSemantics: true,
            ),
            SizedBox(height: Platform.isWindows && !isThisATest ? 30 : 64),
            Text(
              Platform.isWindows && !isThisATest
                  ? 'Saber Drive Dev'
                  : t.home.welcome,
              style: textTheme.headlineMedium,
            ),
            const SizedBox(height: 8),
            Text(t.home.createNewNote, style: textTheme.bodyLarge),
            if (Platform.isWindows && !isThisATest) ...[
              const SizedBox(height: 22),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: () => WindowsPdfReader.pick(context),
                    icon: const Icon(Icons.menu_book_outlined),
                    label: const Text('打开 PDF'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => WindowsDesk.show(context),
                    icon: const Icon(Icons.cloud_outlined),
                    label: const Text('阅读与恢复'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
