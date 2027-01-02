// Copyright (c) 2026 tmacinc
// Licensed under CC BY-NC-SA 4.0

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Records what forwarding does during a field or bench test, to a file that
/// outlives the app: one JSON object per line, with the time in ms since 1970
/// (`t`) and the event (`e`).
///
/// - `run`: start of the recording
/// - `tx`: our own #T: was sent
/// - `rx`: a location update was received
/// - `copy`: the radio heard a copy of a team message, with who repeated it
/// - `repeater`: a fixed repeater was found, has stopped, or works again
/// - `cap`: somebody announced a slot
/// - `slot`: this phone took, left or kept a slot
/// - `fwd`: the radio was told what to repeat, or didn't accept it
/// - `end`: the recording was stopped
///
/// Callers must not pass names or positions: people are the first 4 hex digits
/// of their radio's key, and in `copy` the 2 to 6 digits the message has.
class ForwardingRecorder extends ChangeNotifier {
  final Future<Directory> Function() _baseDirectory;
  File? _file;

  ForwardingRecorder({Future<Directory> Function()? baseDirectory})
      : _baseDirectory = baseDirectory ?? getApplicationDocumentsDirectory;

  bool get isRecording => _file != null;
  int _lines = 0;
  int get lines => _lines;

  Future<Directory> _directory() async =>
      Directory('${(await _baseDirectory()).path}/forwarding_recordings')
          .create(recursive: true);

  Future<void> start(String phone, Map<String, Object?> about) async {
    if (isRecording) return;
    final time = DateTime.now().toIso8601String().split('.').first;
    _file = File('${(await _directory()).path}/'
        'team_forwarding_${phone}_${time.replaceAll(':', '-')}.jsonl');
    _lines = 0;
    add('run', {'format': 1, 'me': phone, ...about});
  }

  void add(String event, Map<String, Object?> fields) {
    final file = _file;
    if (file == null) return;
    final line = jsonEncode({
      't': DateTime.now().millisecondsSinceEpoch,
      'e': event,
      ...fields,
    });
    try {
      // Only some short lines a minute, and each is safe if the app is killed.
      file.writeAsStringSync('$line\n', mode: FileMode.append);
      _lines++;
    } on FileSystemException catch (e) {
      _file = null;
      debugPrint('[ForwardingV2] ❌ Recording stopped: $e');
    }
    notifyListeners();
  }

  void stop() {
    add('end', const {});
    _file = null;
    notifyListeners();
  }

  /// All recordings on this phone, oldest first.
  Future<List<File>> recordings() async => [
        await for (final f in (await _directory()).list())
          if (f is File && f.path.endsWith('.jsonl')) f,
      ]..sort((a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()));
}
