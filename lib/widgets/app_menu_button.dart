// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'package:material_ui/material_ui.dart';
import 'package:meshcore_team/screens/settings_screen.dart';
import '../l10n/app_localizations.dart';

/// Shared hamburger button used in the AppBar of Contacts, Channels, and Map
/// screens. Opens the Settings page (F-005); About lives there.
class AppMenuButton extends StatelessWidget {
  const AppMenuButton({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return IconButton(
      icon: const Icon(Icons.menu),
      tooltip: l10n.appSettings,
      onPressed: () => Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const SettingsScreen()),
      ),
    );
  }
}
