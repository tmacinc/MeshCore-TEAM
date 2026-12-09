// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'package:material_ui/material_ui.dart';
import 'package:meshcore_team/ble/ble_responses.dart';
import 'package:meshcore_team/models/tracker_alias.dart';
import 'package:meshcore_team/widgets/themed_dropdown.dart';
import '../l10n/app_localizations.dart';

/// A private channel the radio holds, as the firmware names it: the first
/// byte of sha256(key).
class TrackerChannelOption {
  final String name;
  final int hashByte;

  const TrackerChannelOption({required this.name, required this.hashByte});
}

/// What the Tracker sheet asks the radio to store.
class TrackerSettings {
  final bool enabled;
  final int channelHashByte;
  final int intervalSec;
  final int minDistanceMeters;

  /// The tracker name ('' = the radio name), or null when the radio's
  /// firmware can't store one.
  final String? alias;

  const TrackerSettings({
    required this.enabled,
    required this.channelHashByte,
    required this.intervalSec,
    required this.minDistanceMeters,
    this.alias,
  });
}

enum TrackerSaveError {
  noGpsUnit,
  nameRejected,
  verifyFailed,
  didNotStick,
  failed,
}

/// Why saving failed, from [ConnectionViewModel.lastAutonomousSettingsErrorCode].
/// The radio answers ERR 6 both for "no GPS unit" (only when enabling) and for
/// a tracker name it refuses (D-048).
TrackerSaveError trackerSaveError({
  required int? errorCode,
  required bool enabling,
}) {
  switch (errorCode) {
    case 6:
      return enabling
          ? TrackerSaveError.noGpsUnit
          : TrackerSaveError.nameRejected;
    case -2:
      return TrackerSaveError.verifyFailed;
    case -3:
      return TrackerSaveError.didNotStick;
    default:
      return TrackerSaveError.failed;
  }
}

/// The connected radio's autonomous tracker settings (F-002): on/off, the
/// channel it beacons on, interval, minimum distance and its own name.
/// [onSave] returns null once the radio has stored them.
class TrackerSheet extends StatefulWidget {
  final String radioName;
  final AutonomousSettingsResponse current;
  final List<TrackerChannelOption> channels;

  /// Preselected when the radio has no channel of its own yet: the phone's
  /// tracking channel.
  final int? preferredChannelHashByte;
  final bool hasGpsFix;
  final Future<TrackerSaveError?> Function(TrackerSettings settings) onSave;

  const TrackerSheet({
    super.key,
    required this.radioName,
    required this.current,
    required this.channels,
    required this.hasGpsFix,
    required this.onSave,
    this.preferredChannelHashByte,
  });

  @override
  State<TrackerSheet> createState() => _TrackerSheetState();
}

class _TrackerSheetState extends State<TrackerSheet> {
  // Same ranges and 10-unit steps as the Location Tracking sliders (D-050).
  static const _minInterval = 30, _maxInterval = 180;
  static const _minDistance = 50, _maxDistance = 500;

  late bool _enabled = widget.current.enabled;
  late int? _channel = _initialChannel();
  late int _interval = _snap(
    widget.current.intervalSec,
    _minInterval,
    _maxInterval,
  );
  late int _distance = _snap(
    widget.current.minDistanceMeters,
    _minDistance,
    _maxDistance,
  );
  late final _alias = TextEditingController(text: widget.current.alias ?? '');
  bool _saving = false;
  TrackerSaveError? _error;

  bool get _aliasSupported => widget.current.alias != null;

  int? _initialChannel() {
    bool held(int? b) =>
        b != null && widget.channels.any((c) => c.hashByte == b);
    if (held(widget.current.channelHash)) return widget.current.channelHash;
    if (held(widget.preferredChannelHashByte)) {
      return widget.preferredChannelHashByte;
    }
    return widget.channels.isEmpty ? null : widget.channels.first.hashByte;
  }

  /// Rounded to 10 and kept in range, as the sliders show it.
  static int _snap(num v, int min, int max) =>
      ((v / 10).round() * 10).clamp(min, max);

  @override
  void dispose() {
    _alias.dispose();
    super.dispose();
  }

  String? _aliasError(AppLocalizations l10n) {
    switch (trackerAliasProblem(_alias.text.trim())) {
      case TrackerAliasProblem.tooLong:
        return l10n.trackerNameTooLong;
      case TrackerAliasProblem.controlCharacter:
        return l10n.trackerNameInvalid;
      case null:
        return null;
    }
  }

  String _saveErrorText(AppLocalizations l10n, TrackerSaveError e) =>
      switch (e) {
        TrackerSaveError.noGpsUnit => l10n.trackerNoGpsUnit,
        TrackerSaveError.nameRejected => l10n.trackerNameRejected,
        TrackerSaveError.verifyFailed => l10n.autonomousVerifyFailed,
        TrackerSaveError.didNotStick => l10n.autonomousSettingsDidNotStick,
        TrackerSaveError.failed => l10n.trackerSaveFailed,
      };

  Future<void> _save() async {
    final settings = TrackerSettings(
      enabled: _enabled,
      channelHashByte: _channel!,
      intervalSec: _interval,
      minDistanceMeters: _distance,
      alias: _aliasSupported ? _alias.text.trim() : null,
    );
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await widget.onSave(settings);
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _saving = false;
      _error = error;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final aliasError = _aliasSupported ? _aliasError(l10n) : null;
    final canSave = !_saving && _channel != null && aliasError == null;

    // SafeArea: keep Save above the Android navigation bar, like the app's other sheets.
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          16,
          16,
          16 + MediaQuery.of(context).viewInsets.bottom,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.trackerTitle,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              const SizedBox(height: 8),
              Text(l10n.trackerDescription),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _saveErrorText(l10n, _error!),
                  style: const TextStyle(color: Colors.red),
                ),
              ],
              SwitchListTile.adaptive(
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.trackerEnabled),
                value: _enabled,
                onChanged: _saving ? null : (v) => setState(() => _enabled = v),
              ),
              if (_aliasSupported)
                TextField(
                  key: const Key('trackerName'),
                  controller: _alias,
                  enabled: !_saving,
                  decoration: InputDecoration(
                    labelText: l10n.trackerName,
                    helperText: l10n.trackerNameHint(widget.radioName),
                    errorText: aliasError,
                  ),
                  onChanged: (_) => setState(() {}),
                )
              else
                Text(
                  l10n.trackerNameUnsupported,
                  style: const TextStyle(color: Colors.grey),
                ),
              const SizedBox(height: 8),
              if (_enabled && !widget.hasGpsFix)
                Text(
                  l10n.noGpsFixWarning,
                  style: const TextStyle(color: Colors.orange),
                ),
              const SizedBox(height: 8),
              if (widget.channels.isEmpty)
                Text(
                  l10n.trackerNoPrivateChannel,
                  style: const TextStyle(color: Colors.orange),
                )
              else
                ThemedDropdown<int>(
                  value: _channel,
                  decoration: InputDecoration(labelText: l10n.channel),
                  items: [
                    for (final c in widget.channels)
                      DropdownMenuItem(value: c.hashByte, child: Text(c.name)),
                  ],
                  onChanged: _saving
                      ? null
                      : (v) => setState(() => _channel = v),
                ),
              const SizedBox(height: 8),
              Text(l10n.intervalSeconds('$_interval')),
              Slider(
                key: const Key('trackerInterval'),
                value: _interval.toDouble(),
                min: _minInterval.toDouble(),
                max: _maxInterval.toDouble(),
                divisions: (_maxInterval - _minInterval) ~/ 10,
                onChanged: _saving
                    ? null
                    : (v) => setState(
                        () => _interval = _snap(v, _minInterval, _maxInterval),
                      ),
              ),
              Text(l10n.minDistanceMeters('$_distance')),
              Slider(
                key: const Key('trackerDistance'),
                value: _distance.toDouble(),
                min: _minDistance.toDouble(),
                max: _maxDistance.toDouble(),
                divisions: (_maxDistance - _minDistance) ~/ 10,
                onChanged: _saving
                    ? null
                    : (v) => setState(
                        () => _distance = _snap(v, _minDistance, _maxDistance),
                      ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text(l10n.cancel),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: canSave ? _save : null,
                    child: _saving
                        ? const SizedBox(
                            height: 16,
                            width: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(l10n.save),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
