// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../l10n/app_localizations.dart';

/// The About row at the bottom of the Settings page: shows the app version,
/// and opens the About dialog.
class AboutSettingsTile extends StatelessWidget {
  const AboutSettingsTile({super.key});

  static const _appName = 'MeshCore TEAM';

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return FutureBuilder<PackageInfo>(
      future: PackageInfo.fromPlatform(),
      builder: (context, snapshot) {
        final version = snapshot.hasData ? 'v${snapshot.data!.version}' : null;
        return ListTile(
          leading: const Icon(Icons.info_outline),
          title: Text(l10n.about),
          trailing: version == null ? null : Text(version),
          onTap: () => showAboutDialog(
            context: context,
            applicationName: _appName,
            applicationVersion: version,
          ),
        );
      },
    );
  }
}
