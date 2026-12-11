// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:meshcore_team/services/mesh_connection_service.dart';
import 'package:meshcore_team/services/settings_service.dart';
import 'package:meshcore_team/viewmodels/connection_viewmodel.dart';
import '../l10n/app_localizations.dart';

/// Shown at the top of the connection page while an auto-reconnect is in
/// progress, so a stuck reconnect (e.g. the radio's battery died) can be
/// stopped without waiting. Empty otherwise.
class ReconnectingBanner extends StatelessWidget {
  const ReconnectingBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    if (!context.watch<MeshConnectionService>().isReconnecting) {
      return const SizedBox.shrink();
    }
    final device =
        context.watch<SettingsService>().settings.lastConnectedDevice ??
            l10n.meshDevice;

    return MaterialBanner(
      leading: const Icon(Icons.bluetooth_searching),
      content: Text(l10n.reconnectingToDevice(device)),
      actions: [
        TextButton.icon(
          icon: const Icon(Icons.stop_circle_outlined),
          label: Text(l10n.stopReconnecting),
          onPressed: () => context.read<ConnectionViewModel>().manualDisconnect(),
        ),
      ],
    );
  }
}
