import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../resources/colors/color.dart';
import '../../rtc/auto_leave.dart';
import '../../utils/utils.dart';

/// Which version of the prompt and removed-screen text to show.
enum AutoLeaveContext { meeting, webinar, breakout }

const Color _sheetColor = Color(0xFF1E1E1E);
const Color _dangerColor = Color(0xFFD32F2F);

/// Shows "Are you still here?" as a bottom sheet that blocks the meeting
/// until it is answered or the server takes it away.
///
/// The countdown always runs to [prompt]'s deadline, which the server set;
/// [onCountdownZero] fires once per deadline when it reaches 0:00. The caller
/// closes the sheet through the context [onOpened] hands back.
Future<void> showAutoLeavePrompt(
  BuildContext context, {
  required ValueListenable<AutoLeavePrompt?> prompt,
  required VoidCallback onStay,
  required VoidCallback onLeave,
  required VoidCallback onCountdownZero,
  AutoLeaveContext kind = AutoLeaveContext.meeting,
  ValueChanged<BuildContext>? onOpened,
}) {
  return Utils.showAdaptiveSheet<void>(
    context,
    isDismissible: false,
    enableDrag: false,
    backgroundColor: _sheetColor,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
    ),
    scrollable: true,
    builder: (sheetContext) {
      onOpened?.call(sheetContext);
      return PopScope(
        canPop: false,
        child: AutoLeavePromptSheet(
          prompt: prompt,
          kind: kind,
          onStay: onStay,
          onLeave: onLeave,
          onCountdownZero: onCountdownZero,
        ),
      );
    },
  );
}

class AutoLeavePromptSheet extends StatefulWidget {
  const AutoLeavePromptSheet({
    super.key,
    required this.prompt,
    required this.kind,
    required this.onStay,
    required this.onLeave,
    required this.onCountdownZero,
  });

  final ValueListenable<AutoLeavePrompt?> prompt;
  final AutoLeaveContext kind;
  final VoidCallback onStay;
  final VoidCallback onLeave;
  final VoidCallback onCountdownZero;

  @override
  State<AutoLeavePromptSheet> createState() => _AutoLeavePromptSheetState();
}

class _AutoLeavePromptSheetState extends State<AutoLeavePromptSheet> {
  Timer? _ticker;

  /// The deadline whose 0:00 was already reported.
  int? _zeroReportedFor;

  /// The last prompt shown, kept while the sheet closes.
  AutoLeavePrompt? _last;

  @override
  void initState() {
    super.initState();
    _last = widget.prompt.value;
    widget.prompt.addListener(_onPromptChanged);
    // Faster than once a second, repainting only when the shown second
    // changes: a 1s timer started mid-second would trail the real clock.
    _ticker = Timer.periodic(const Duration(milliseconds: 250), (_) => _tick());
  }

  @override
  void dispose() {
    _ticker?.cancel();
    widget.prompt.removeListener(_onPromptChanged);
    super.dispose();
  }

  void _onPromptChanged() {
    final next = widget.prompt.value;
    if (next == null || !mounted) return;
    setState(() => _last = next);
  }

  void _tick() {
    if (!mounted) return;
    final current = _last;
    if (current == null) return;
    if (current.timeLeft == Duration.zero &&
        _zeroReportedFor != current.serverDeadlineMs) {
      _zeroReportedFor = current.serverDeadlineMs;
      widget.onCountdownZero();
    }
    setState(() {});
  }

  String _body(String time) {
    switch (widget.kind) {
      case AutoLeaveContext.webinar:
        return "You're the only host or speaker in this webinar. You'll be "
            'removed in $time unless you stay.';
      case AutoLeaveContext.breakout:
        return "You're the only person in this breakout room. You'll go back "
            'to the main room in $time unless you stay.';
      case AutoLeaveContext.meeting:
        return "You're the only person in this meeting. You'll be removed in "
            '$time unless you stay.';
    }
  }

  @override
  Widget build(BuildContext context) {
    final current = _last;
    final left = current?.timeLeft ?? Duration.zero;
    final windowMs = current?.window.inMilliseconds ?? 1;
    final progress =
        windowMs <= 0 ? 0.0 : (left.inMilliseconds / windowMs).clamp(0.0, 1.0);
    final time = formatAutoLeaveTime(left);

    // Android picture-in-picture: too small to answer, so only the countdown.
    if (MediaQuery.sizeOf(context).width < 300) {
      return Padding(
        padding: const EdgeInsets.all(8),
        child: Text(
          'Still here? $time',
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white, fontSize: 14),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Are you still here?',
            style: TextStyle(
              color: Colors.white,
              fontSize: 18,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 8),
          Semantics(
            liveRegion: true,
            child: Text(
              _body(time),
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 14,
                height: 1.4,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
          const SizedBox(height: 16),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: progress,
              minHeight: 6,
              color: themeColor,
              backgroundColor: Colors.white12,
            ),
          ),
          const SizedBox(height: 20),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: themeColor,
              padding: const EdgeInsets.symmetric(vertical: 14),
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: widget.onStay,
            child: const Text('Stay in meeting',
                style: TextStyle(color: Colors.white, fontSize: 15)),
          ),
          const SizedBox(height: 6),
          TextButton(
            onPressed: widget.onLeave,
            child: const Text('Leave now',
                style: TextStyle(color: Colors.white70, fontSize: 15)),
          ),
        ],
      ),
    );
  }
}

/// What the person picked on the removed screen.
enum AutoLeaveRemovedChoice { rejoin, home }

/// "You were removed from the meeting", shown after the server removed this
/// session for being alone. Change settings opens the switch in place.
Future<AutoLeaveRemovedChoice> showAutoLeaveRemovedScreen(
  BuildContext context, {
  required bool recordingWasRunning,
  required Future<AutoLeaveSettings?> Function() loadSettings,
  required Future<String?> Function(bool enabled) saveSetting,
  AutoLeaveContext kind = AutoLeaveContext.meeting,
}) async {
  final choice = await showGeneralDialog<AutoLeaveRemovedChoice>(
    context: context,
    barrierDismissible: false,
    barrierColor: Colors.black,
    pageBuilder: (dialogContext, _, _) => PopScope(
      canPop: false,
      child: _AutoLeaveRemovedScreen(
        kind: kind,
        recordingWasRunning: recordingWasRunning,
        loadSettings: loadSettings,
        saveSetting: saveSetting,
      ),
    ),
  );
  return choice ?? AutoLeaveRemovedChoice.home;
}

class _AutoLeaveRemovedScreen extends StatelessWidget {
  const _AutoLeaveRemovedScreen({
    required this.kind,
    required this.recordingWasRunning,
    required this.loadSettings,
    required this.saveSetting,
  });

  final AutoLeaveContext kind;
  final bool recordingWasRunning;
  final Future<AutoLeaveSettings?> Function() loadSettings;
  final Future<String?> Function(bool enabled) saveSetting;

  void _close(BuildContext context, AutoLeaveRemovedChoice choice) {
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    Navigator.of(context).pop(choice);
  }

  Future<void> _openSettings(BuildContext context) {
    return Utils.showAdaptiveSheet<void>(
      context,
      backgroundColor: _sheetColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      scrollable: true,
      builder: (_) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 24),
        child: AutoLeaveSettingTile(load: loadSettings, save: saveSetting),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final webinar = kind == AutoLeaveContext.webinar;
    final title =
        'You were removed from the ${webinar ? 'webinar' : 'meeting'}';
    final body = webinar
        ? 'You were removed because no other host or speaker was in the '
            'webinar.'
        : 'You were removed because you were alone in the meeting.';
    return Material(
      color: Colors.black,
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Icon(Icons.person_off_outlined,
                      color: Colors.white54, size: 48),
                  const SizedBox(height: 16),
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                      height: 1.3,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    body,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Colors.white70, fontSize: 14, height: 1.4),
                  ),
                  if (recordingWasRunning) ...[
                    const SizedBox(height: 10),
                    const Text(
                      "The recording was stopped and saved. You'll find it in "
                      'Recordings.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: Colors.white70, fontSize: 14, height: 1.4),
                    ),
                  ],
                  const SizedBox(height: 28),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: themeColor,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10)),
                    ),
                    onPressed: () =>
                        _close(context, AutoLeaveRemovedChoice.rejoin),
                    child: const Text('Rejoin',
                        style: TextStyle(color: Colors.white, fontSize: 15)),
                  ),
                  const SizedBox(height: 10),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      side: const BorderSide(color: Colors.white38),
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10)),
                    ),
                    onPressed: () => _openSettings(context),
                    child: const Text('Change settings',
                        style: TextStyle(color: Colors.white, fontSize: 15)),
                  ),
                  const SizedBox(height: 4),
                  TextButton(
                    onPressed: () =>
                        _close(context, AutoLeaveRemovedChoice.home),
                    child: const Text('Back to home',
                        style: TextStyle(color: Colors.white70, fontSize: 15)),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The "Leave empty calls" switch: on by default, locked when a company
/// forces it, with the server's timers in its text.
class AutoLeaveSettingTile extends StatefulWidget {
  const AutoLeaveSettingTile({
    super.key,
    required this.load,
    required this.save,
    this.textColor = Colors.white,
  });

  /// Reads the current settings; null when they can't be had.
  final Future<AutoLeaveSettings?> Function() load;

  /// Saves the switch; resolves to null on success, else the message to show.
  final Future<String?> Function(bool enabled) save;

  final Color textColor;

  @override
  State<AutoLeaveSettingTile> createState() => _AutoLeaveSettingTileState();
}

class _AutoLeaveSettingTileState extends State<AutoLeaveSettingTile> {
  AutoLeaveSettings? _settings;
  bool _loading = true;
  bool _saving = false;
  bool _on = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final settings = await widget.load();
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _on = settings?.userEnabled ?? true;
      _loading = false;
    });
  }

  Future<void> _toggle(bool value) async {
    final previous = _on;
    setState(() {
      _on = value;
      _saving = true;
      _error = null;
    });
    final error = await widget.save(value);
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (error != null) {
        _on = previous;
        _error = error;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    final locked = settings?.isLocked == true;
    final description = settings?.lockedMessage ??
        (settings ??
                const AutoLeaveSettings(
                  enabled: true,
                  aloneMs: AutoLeaveSettings.defaultAloneMs,
                  responseMs: AutoLeaveSettings.defaultResponseMs,
                  extendMs: 0,
                ))
            .description(on: _on);
    final muted = widget.textColor.withValues(alpha: 0.7);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                'Leave empty calls',
                style: TextStyle(
                  color: widget.textColor,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (_loading || _saving)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 14),
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              )
            else
              Switch(
                value: _on,
                activeTrackColor: themeColor,
                onChanged: locked ? null : _toggle,
              ),
          ],
        ),
        const SizedBox(height: 4),
        Text(description,
            style: TextStyle(color: muted, fontSize: 13, height: 1.4)),
        if (locked && settings != null) ...[
          const SizedBox(height: 4),
          Text(settings.description(on: _on),
              style: TextStyle(color: muted, fontSize: 13, height: 1.4)),
        ],
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(_error!,
              style: const TextStyle(color: _dangerColor, fontSize: 13)),
        ],
      ],
    );
  }
}
