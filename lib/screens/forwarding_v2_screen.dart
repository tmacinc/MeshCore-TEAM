// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meshcore_team/l10n/app_localizations.dart';
import 'package:meshcore_team/models/app_settings.dart';
import 'package:meshcore_team/services/forwarding/cap_slots.dart';
import 'package:meshcore_team/services/forwarding/forwarding_v2.dart';
import 'package:meshcore_team/services/forwarding_policy_service.dart';
import 'package:meshcore_team/services/peer_directory.dart';
import 'package:meshcore_team/services/settings_service.dart';
import 'package:meshcore_team/viewmodels/connection_viewmodel.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

/// Diagnostics for forwarding V2: what this radio repeats, who hears whom, and
/// a recording for later. Debug and beta builds only.
class ForwardingV2Screen extends StatefulWidget {
  const ForwardingV2Screen({super.key});

  @override
  State<ForwardingV2Screen> createState() => _ForwardingV2ScreenState();
}

class _ForwardingV2ScreenState extends State<ForwardingV2Screen> {
  late final Timer _refresh; // for the ages
  int _recordings = 0;

  @override
  void initState() {
    super.initState();
    _refresh =
        Timer.periodic(const Duration(seconds: 5), (_) => setState(() {}));
    unawaited(_countRecordings());
  }

  @override
  void dispose() {
    _refresh.cancel();
    super.dispose();
  }

  Future<void> _countRecordings() async {
    final files =
        await context.read<ForwardingPolicyService>().recorder.recordings();
    if (mounted) setState(() => _recordings = files.length);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final forwarding = context.watch<ForwardingPolicyService>();
    final peers = context.watch<PeerDirectory>();
    final ownName = context.watch<ConnectionViewModel>().deviceName;
    final status = forwarding.v2Status;

    String name(V2MemberStatus m) {
      if (m.isMe) return l10n.fwdV2You(ownName);
      final peer = peers.byRadioKeyPrefix(m.id);
      return peer == null ? m.id.substring(0, 4) : peers.displayName(peer);
    }

    final inUse =
        forwarding.effectiveAlgorithmMode == ForwardingAlgorithmMode.topology;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.fwdV2Diagnostics)),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          if (!inUse || status.isEmpty)
            _card(l10n.fwdV2ThisPhone, [Text(l10n.fwdV2NotInUse)])
          else ...[
            _card(l10n.fwdV2ThisPhone, _role(l10n, forwarding, status, name)),
            _card(l10n.fwdV2WhoHearsWhom, [
              _bitmap(l10n, status.where((m) => m.isMember).toList(), name),
              const SizedBox(height: 8),
              Text(l10n.fwdV2Legend,
                  style: Theme.of(context).textTheme.bodySmall),
            ]),
            _card(l10n.fwdV2People, [_people(l10n, status, name)]),
            _card(l10n.fwdV2Repeaters,
                [_repeaters(l10n, forwarding.v2Repeaters, status, name)]),
            _card(l10n.fwdV2Slots, _slots(l10n, forwarding, status, name)),
          ],
          ListenableBuilder(
            listenable: forwarding.recorder,
            builder: (context, _) => _recording(l10n, forwarding),
          ),
        ],
      ),
    );
  }

  Widget _card(String title, List<Widget> children) => Card(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              ...children,
            ],
          ),
        ),
      );

  /// What the radio was last told.
  List<Widget> _role(
    AppLocalizations l10n,
    ForwardingPolicyService forwarding,
    List<V2MemberStatus> status,
    String Function(V2MemberStatus) name,
  ) {
    final applied = forwarding.appliedRoles;
    if (applied == null) return [Text(l10n.fwdV2NothingSent)];
    String names(Iterable<String> ids) => ids
        .map((id) {
          final known = status.where((m) => m.id == id);
          return known.isEmpty ? id.substring(0, 4) : name(known.first);
        })
        .join(', ');
    final repeat = applied.repeat;
    final error = forwarding.lastPolicyError;
    return [
      if (applied.maxHops == 0)
        Text(l10n.fwdV2Off)
      else ...[
        Text(repeat == null
            ? l10n.fwdV2RepeatsEveryone
            : repeat.isEmpty
                ? l10n.fwdV2RepeatsNobody
                : l10n.fwdV2Repeats(names(repeat))),
        for (final e in applied.backup.entries)
          Text(l10n.fwdV2BacksUp(names([e.key]), names(e.value))),
        Text(l10n.forwardingLastMaxHops('${applied.maxHops}')),
      ],
      if (forwarding.backupListAccepted == false)
        Text(l10n.fwdV2BackupRefused),
      Text(l10n.fwdV2Reason(applied.reason)),
      if (error != null) Text(l10n.forwardingLastError(error)),
    ];
  }

  List<Widget> _slots(
    AppLocalizations l10n,
    ForwardingPolicyService forwarding,
    List<V2MemberStatus> status,
    String Function(V2MemberStatus) name,
  ) {
    final settings = context.watch<SettingsService>();
    final slot = forwarding.slot;
    String who(SlotHolder h) {
      final known = status.where((m) => m.id == h.key);
      return known.isEmpty ? h.name : name(known.first);
    }

    final rows = [
      if (slot != null)
        (slot, l10n.fwdV2You(context.read<ConnectionViewModel>().deviceName), ''),
      for (final (h, s, source) in forwarding.slotHolders)
        (
          s,
          who(h),
          switch (source) {
            SlotSource.announced => l10n.fwdV2SlotAnnounced,
            SlotSource.observed => l10n.fwdV2SlotObserved,
            SlotSource.seenOnce => l10n.fwdV2SlotSeenOnce,
          }
        ),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    return [
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(l10n.fwdV2UseSlots),
        value: settings.settings.v2SlotsEnabled,
        onChanged: (on) => unawaited(settings.setV2SlotsEnabled(on)),
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(l10n.fwdV2UseTurns),
        value: settings.settings.v2TurnsEnabled,
        onChanged: (on) => unawaited(settings.setV2TurnsEnabled(on)),
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(l10n.fwdV2UseFastDiscovery),
        value: settings.settings.v2FastDiscoveryEnabled,
        onChanged: (on) => unawaited(settings.setV2FastDiscoveryEnabled(on)),
      ),
      if (forwarding.turnListAccepted == false) Text(l10n.fwdV2TurnsRefused),
      Text(l10n.fwdV2SendsEvery('${forwarding.intervalSeconds}')),
      if (forwarding.slotsInUse && slot == null) Text(l10n.fwdV2NoSlotYet),
      if (rows.isNotEmpty)
        _table(
          [
            Text(l10n.fwdV2Slot),
            Text(l10n.fwdV2SlotTime),
            const SizedBox(),
            Text(l10n.fwdV2SlotSource),
          ],
          [
            for (final (s, who, source) in rows)
              [
                Text('$s'),
                Text('${2 * s}–${2 * s + 2} s'),
                _name(who),
                Text(source),
              ],
          ],
        ),
    ];
  }

  Widget _table(List<Widget> header, List<List<Widget>> rows) =>
      SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          defaultVerticalAlignment: TableCellVerticalAlignment.middle,
          border: TableBorder(
            horizontalInside:
                BorderSide(color: Theme.of(context).dividerColor, width: 0.5),
          ),
          children: [
            for (final row in [header, ...rows])
              TableRow(children: [
                for (final cell in row)
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                    child: cell,
                  ),
              ]),
          ],
        ),
      );

  Widget _name(String text) => ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 130),
        child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
      );

  /// One row per phone: the members it says it receives directly.
  Widget _bitmap(AppLocalizations l10n, List<V2MemberStatus> members,
          String Function(V2MemberStatus) name) =>
      _table(
        [
          const SizedBox(),
          for (final m in members)
            RotatedBox(quarterTurns: 3, child: _name(name(m))),
          Text(l10n.fwdV2Age),
          Text(l10n.fwdV2List),
        ],
        [
          for (final m in members)
            [
              _name(name(m)),
              for (final a in members)
                Text(
                  a.id == m.id
                      ? '–'
                      : m.direct == null
                          ? '?'
                          : m.direct!.contains(a.id)
                              ? '✓'
                              : '·',
                  textAlign: TextAlign.center,
                ),
              Text(_age(m.age)),
              Text(switch (m.list) {
                V2List.same => l10n.fwdV2ListSame,
                V2List.differs => l10n.fwdV2ListDiffers,
                V2List.none => l10n.fwdV2ListNone,
                V2List.tracker => l10n.fwdV2ListTracker,
              }),
            ],
        ],
      );

  Widget _people(AppLocalizations l10n, List<V2MemberStatus> status,
          String Function(V2MemberStatus) name) =>
      _table(
        [
          const SizedBox(),
          Text(l10n.fwdV2Key),
          Text(l10n.fwdV2Direct),
          Text(l10n.fwdV2Repeated),
          Text(l10n.fwdV2Missed),
          Text(l10n.fwdV2Hops),
          Text(l10n.fwdV2Distance),
          Text(l10n.fwdV2LastHeard),
        ],
        [
          for (final m in status)
            if (!m.isMe)
              [
                _name(name(m)),
                Text(m.id.substring(0, 4)),
                Text('${m.heardDirect}'),
                Text('${m.heardRepeated}'),
                Text('${m.missed}'),
                Text('${m.hops}'),
                Text(m.metres == null ? '–' : '${m.metres!.round()} m'),
                Text(_age(m.age)),
              ],
        ],
      );

  Widget _repeaters(
          AppLocalizations l10n,
          List<V2RepeaterStatus> repeaters,
          List<V2MemberStatus> status,
          String Function(V2MemberStatus) name) =>
      repeaters.isEmpty
          ? Text(l10n.fwdV2NoRepeaters)
          : _table(
              [
                Text(l10n.fwdV2Key),
                Text(l10n.fwdV2RepeaterState),
                Text(l10n.fwdV2LastHeard),
                Text(l10n.fwdV2RepeaterRepeats),
              ],
              [
                for (final r in repeaters)
                  [
                    Text(r.id),
                    Text(r.stopped
                        ? l10n.fwdV2RepeaterStopped
                        : l10n.fwdV2RepeaterWorks),
                    Text(_age(r.age)),
                    Text([
                      for (final m in status)
                        if (r.senders.contains(m.id)) name(m),
                    ].join(', ')),
                  ],
              ],
            );

  String _age(Duration? age) => age == null
      ? '–'
      : age.inSeconds < 120
          ? '${age.inSeconds} s'
          : '${age.inMinutes} min';

  Widget _recording(AppLocalizations l10n, ForwardingPolicyService forwarding) {
    final recorder = forwarding.recorder;
    return _card(l10n.fwdV2Recording, [
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(recorder.isRecording
            ? l10n.fwdV2RecordingLines(recorder.lines)
            : l10n.fwdV2RecordingOff),
        subtitle: Text(l10n.fwdV2RecordingAbout),
        value: recorder.isRecording,
        onChanged: (on) => unawaited(_setRecording(forwarding, on)),
      ),
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: TextButton.icon(
          icon: const Icon(Icons.share),
          label: Text(l10n.fwdV2ShareRecordings(_recordings)),
          onPressed: _recordings == 0 ? null : () => unawaited(_share(l10n)),
        ),
      ),
    ]);
  }

  Future<void> _setRecording(
      ForwardingPolicyService forwarding, bool on) async {
    if (on) {
      final info = await PackageInfo.fromPlatform();
      await forwarding.startRecording(
          appVersion: '${info.version}+${info.buildNumber}');
    } else {
      forwarding.recorder.stop();
    }
    await _countRecordings();
  }

  Future<void> _share(AppLocalizations l10n) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final files =
          await context.read<ForwardingPolicyService>().recorder.recordings();
      await SharePlus.instance.share(
          ShareParams(files: [for (final f in files) XFile(f.path)]));
    } catch (e) {
      messenger.showSnackBar(
          SnackBar(content: Text(l10n.exportFailedError('$e'))));
    }
  }
}
