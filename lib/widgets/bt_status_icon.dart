// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:meshcore_team/models/app_settings.dart';
import 'package:meshcore_team/screens/connection_screen.dart';
import 'package:meshcore_team/services/settings_service.dart';
import 'package:meshcore_team/theme/night_theme.dart';
import 'package:meshcore_team/viewmodels/connection_viewmodel.dart';
import '../l10n/app_localizations.dart';

/// BLE status in the status bar. A tap opens the connection page in every
/// state; disconnecting and stopping a reconnect happen there (F-005).
class BtStatusIcon extends StatelessWidget {
  const BtStatusIcon({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final isConnected = context.watch<ConnectionViewModel>().isConnected;
    final isNighttime = context.watch<SettingsService>().settings.appTheme ==
        AppThemeMode.nighttime;

    final color = isNighttime
        ? (isConnected ? NightColors.statusConnected : NightColors.primary)
        : (isConnected ? Colors.blue : Colors.red);

    return Opacity(
      opacity: 0.7,
      child: IconButton(
        tooltip: isConnected ? l10n.connected : l10n.notConnected,
        icon: Icon(
          isConnected ? Icons.bluetooth_connected : Icons.bluetooth_disabled,
          color: color,
        ),
        onPressed: () => Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const ConnectionScreen()),
        ),
      ),
    );
  }
}
