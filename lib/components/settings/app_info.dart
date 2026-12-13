import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/is_this_a_test.dart';
import 'package:saber/data/prefs.dart';
import 'package:saber/data/version.dart';
import 'package:saber/i18n/strings.g.dart';
import 'package:url_launcher/url_launcher.dart';

class const AppInfo({super.key}) extends StatelessWidget {
  static final Uri sponsorUrl = Uri.parse(
    'https://github.com/sponsors/adil192',
  );
  static final Uri privacyPolicyUrl = Uri.parse(
    'https://saber.adil.hanney.org/privacy-policy/',
  );
  static final Uri licenseUrl = Uri.parse(
    'https://github.com/saber-notes/saber/blob/main/LICENSE.md',
  );
  static final Uri releasesUrl = Uri.parse(
    'https://github.com/saber-notes/saber/releases',
  );

  // Android dev builds use --build-number independently of the upstream
  // release constants. Use the values Flutter sent to Gradle for this APK.
  static const _apkName = String.fromEnvironment(
    'FLUTTER_BUILD_NAME',
    defaultValue: buildName,
  );
  static const _apkNumber = String.fromEnvironment(
    'FLUTTER_BUILD_NUMBER',
    defaultValue: '$buildNumber',
  );
  static final _isDriveDev = Platform.isAndroid && !isThisATest;

  static String get info => [
    // Tests use static values to improve reducibility
    if (_isDriveDev) 'Saber Drive Dev',
    if (isThisATest) 'v1.35.1' else 'v${_isDriveDev ? _apkName : buildName}',
    if (FlavorConfig.flavor.isNotEmpty) FlavorConfig.flavor,
    if (kDebugMode && !isThisATest) t.appInfo.debug,
    if (isThisATest)
      '(135010)'
    else
      '(${_isDriveDev ? _apkNumber : buildNumber})',
  ].join(' ');

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: () => _showAboutDialog(context),
      child: ValueListenableBuilder(
        valueListenable: stows.locale,
        builder: (context, _, _) => Text(info),
      ),
    );
  }

  void _showAboutDialog(BuildContext context) => showAboutDialog(
    context: context,
    applicationVersion: info,
    applicationIcon: SvgPicture.asset(
      'assets/icon/icon.svg',
      width: 50,
      height: 50,
    ),
    applicationLegalese: t.appInfo.licenseNotice(buildYear: buildYear),
    children: [
      const SizedBox(height: 10),
      if (!Platform.isIOS && !Platform.isMacOS)
        // Apple rejected the app for having donations not through the App Store
        TextButton(
          onPressed: () => launchUrl(sponsorUrl),
          child: SizedBox(
            width: double.infinity,
            child: Text(t.appInfo.sponsorButton),
          ),
        ),
      TextButton(
        onPressed: () => launchUrl(licenseUrl),
        child: SizedBox(
          width: double.infinity,
          child: Text(t.appInfo.licenseButton),
        ),
      ),
      TextButton(
        onPressed: () => launchUrl(privacyPolicyUrl),
        child: SizedBox(
          width: double.infinity,
          child: Text(t.appInfo.privacyPolicyButton),
        ),
      ),
    ],
  );
}
