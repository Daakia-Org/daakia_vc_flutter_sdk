import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/injection.dart';
import '../service/daakia_vc_logger.dart';

/// Leave empty calls: someone who is the only participant for a while is
/// asked "Are you still here?", and removed if they don't answer.
///
/// The server owns every decision: who is alone, both timers and the removal.
/// This device only registers that it can show the prompt, shows it while the
/// server has set `auto_leave_deadline` on the local participant, and sends
/// the answer. It never starts a prompt from a local timer and never removes
/// the person itself.
class AutoLeaveSettings {
  const AutoLeaveSettings({
    required this.enabled,
    this.offReason,
    this.userEnabled,
    this.locked,
    this.lockedBy,
    this.scope,
    required this.aloneMs,
    required this.responseMs,
    required this.extendMs,
  });

  static const int defaultAloneMs = 300000;
  static const int defaultResponseMs = 120000;

  /// Whether it runs for this person in this meeting right now.
  final bool enabled;

  /// Why it is off: `platform`, `webinar`, `webinar_viewer`, `personal_room`,
  /// `recording`, `org`, `meeting` or `user`.
  final String? offReason;

  /// The person's own switch. Null for a guest without a saved choice.
  final bool? userEnabled;

  /// `org` when a company forces it on or off.
  final String? locked;

  /// `own` (the person's company) or `meeting` (the meeting's company).
  final String? lockedBy;

  /// `account` or `device` (guest).
  final String? scope;

  final int aloneMs;
  final int responseMs;
  final int extendMs;

  bool get isLocked => locked != null && locked!.isNotEmpty;

  bool get isDeviceScope => scope == 'device';

  /// What to show under a locked switch.
  String? get lockedMessage {
    if (!isLocked) return null;
    return lockedBy == 'meeting'
        ? "Managed by this meeting's organization"
        : 'Managed by your admin';
  }

  factory AutoLeaveSettings.fromJson(Map<String, dynamic> json,
      {bool? enabled}) {
    return AutoLeaveSettings(
      enabled: enabled ?? _toBool(json['enabled']) ?? false,
      offReason: json['off_reason']?.toString(),
      userEnabled: _toBool(json['user_enabled']),
      locked: json['locked']?.toString(),
      lockedBy: json['locked_by']?.toString(),
      scope: json['scope']?.toString(),
      aloneMs: _toInt(json['alone_ms']) ?? defaultAloneMs,
      responseMs: _toInt(json['response_ms']) ?? defaultResponseMs,
      extendMs: _toInt(json['extend_ms']) ?? 0,
    );
  }

  AutoLeaveSettings copyWith({bool? userEnabled, String? locked}) =>
      AutoLeaveSettings(
        enabled: enabled,
        offReason: offReason,
        userEnabled: userEnabled ?? this.userEnabled,
        locked: locked ?? this.locked,
        lockedBy: lockedBy,
        scope: scope,
        aloneMs: aloneMs,
        responseMs: responseMs,
        extendMs: extendMs,
      );

  /// Settings text for the switch, matching web.
  String description({required bool on}) {
    if (!on) {
      return "You'll stay in empty meetings until you leave. Your mic and "
          'camera may keep sharing.';
    }
    return "Remove me from a meeting if I'm alone for "
        '${formatMinutes(aloneMs)} and don\'t respond to a prompt.';
  }

  static String formatMinutes(int ms) {
    final minutes = ms / 60000;
    if (minutes >= 1 && minutes == minutes.roundToDouble()) {
      final m = minutes.round();
      return '$m ${m == 1 ? 'minute' : 'minutes'}';
    }
    final seconds = (ms / 1000).round();
    return '$seconds seconds';
  }
}

/// One answer from the auto-leave API.
class AutoLeaveAnswer {
  const AutoLeaveAnswer({
    required this.ok,
    this.data = const {},
    this.message,
    this.code,
    this.status,
  });

  final bool ok;
  final Map<String, dynamic> data;
  final String? message;

  /// `data.code` of a refusal: `locked`, `no_account`, `no_session`,
  /// `unavailable`, `MEETING_PASS_*`.
  final String? code;
  final int? status;

  /// Network trouble rather than an answer from the server.
  bool get isNetworkError => !ok && status == null;

  /// The server doesn't have the feature: an environment it hasn't reached
  /// yet answers 404, or says so with `unavailable`.
  bool get isUnavailable => status == 404 || code == 'unavailable';
}

/// `v2.0/rtc/meeting/autoLeave/*`. Requests made from inside a meeting carry
/// the meeting pass, added by [apiDio]'s interceptor like every other call.
class AutoLeaveApi {
  AutoLeaveApi._();

  static const String _base = 'v2.0/rtc/meeting/autoLeave';

  /// `source` values the server accepts on PUT setting.
  static const String sourceInMeeting = 'in_meeting';
  static const String sourcePrejoin = 'prejoin';
  static const String sourceExitScreen = 'exit_screen';

  static Future<AutoLeaveAnswer> register({
    required String meetingUid,
    bool? devicePref,
    String? authorization,
  }) =>
      _send('POST', '$_base/register',
          body: {'device_pref': devicePref, 'meeting_uid': meetingUid},
          authorization: authorization);

  /// [action] is `stay`, `leave` or `timeout`.
  static Future<AutoLeaveAnswer> respond({
    required String meetingUid,
    required String action,
    String? authorization,
    Duration? timeout,
  }) =>
      _send('POST', '$_base/respond',
          body: {'action': action, 'meeting_uid': meetingUid},
          authorization: authorization,
          timeout: timeout);

  static Future<AutoLeaveAnswer> getSetting({
    String? meetingUid,
    String? authorization,
  }) =>
      _send('GET', '$_base/setting',
          query: meetingUid == null ? null : {'meeting_uid': meetingUid},
          authorization: authorization);

  static Future<AutoLeaveAnswer> putSetting({
    required bool enabled,
    required String source,
    String? meetingUid,
    String? authorization,
  }) =>
      _send('PUT', '$_base/setting',
          body: {
            'enabled': enabled,
            'meeting_uid': ?meetingUid,
            'source': source,
          },
          authorization: authorization);

  static Future<AutoLeaveAnswer> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
    Map<String, dynamic>? query,
    String? authorization,
    Duration? timeout,
  }) async {
    try {
      final response = await apiDio.request<dynamic>(
        path,
        data: body,
        queryParameters: query,
        options: Options(
          method: method,
          headers: {
            if (authorization != null && authorization.isNotEmpty)
              'Authorization': authorization,
          },
          sendTimeout: timeout,
          receiveTimeout: timeout,
        ),
      );
      return _parse(response.data, response.statusCode);
    } on DioException catch (e) {
      final response = e.response;
      if (response == null) return const AutoLeaveAnswer(ok: false);
      return _parse(response.data, response.statusCode, failed: true);
    } catch (e, st) {
      DaakiaVcLogger.captureException(e, stackTrace: st);
      return const AutoLeaveAnswer(ok: false);
    }
  }

  static AutoLeaveAnswer _parse(Object? body, int? status,
      {bool failed = false}) {
    if (body is! Map) {
      return AutoLeaveAnswer(ok: false, status: status ?? 0);
    }
    final data = body['data'] is Map
        ? Map<String, dynamic>.from(body['data'] as Map)
        : <String, dynamic>{};
    final success = !failed && _toInt(body['success']) == 1;
    return AutoLeaveAnswer(
      ok: success,
      data: data,
      message: body['message']?.toString(),
      code: data['code']?.toString(),
      status: status ?? 0,
    );
  }
}

/// The guest's own choice, kept on the device and sent as `device_pref`.
class AutoLeaveDevicePref {
  AutoLeaveDevicePref._();

  static const String _key = 'daakia_vc_flutter_sdk.auto_leave_device_pref';

  static Future<bool?> read() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_key);
  }

  static Future<void> write(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_key, enabled);
  }
}

/// What the "Are you still here?" prompt shows, in this device's clock.
@immutable
class AutoLeavePrompt {
  const AutoLeavePrompt({
    required this.serverDeadlineMs,
    required this.deadline,
    required this.window,
  });

  /// `auto_leave_deadline` as the server wrote it.
  final int serverDeadlineMs;

  /// When the prompt runs out, corrected for this device's clock.
  final DateTime deadline;

  /// Prompt start to deadline, for the progress bar.
  final Duration window;

  Duration get timeLeft {
    final left = deadline.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  @override
  bool operator ==(Object other) =>
      other is AutoLeavePrompt &&
      other.serverDeadlineMs == serverDeadlineMs &&
      other.deadline == deadline &&
      other.window == window;

  @override
  int get hashCode => Object.hash(serverDeadlineMs, deadline, window);
}

/// Formats a remaining time as M:SS.
String formatAutoLeaveTime(Duration left) {
  final seconds = (left.inMilliseconds / 1000).ceil().clamp(0, 359999);
  final m = seconds ~/ 60;
  final s = (seconds % 60).toString().padLeft(2, '0');
  return '$m:$s';
}

/// Talks to the server for one meeting screen: registers after every connect,
/// follows the local participant's `auto_leave_*` attributes, and sends the
/// person's answer.
///
/// Owns no UI. The screen shows the prompt while [prompt] is set, and checks
/// [wasRemoved] when the room disconnects.
class AutoLeaveController {
  AutoLeaveController({
    required this.room,
    required this.meetingUid,
    required this.authorization,
    required bool isGuest,
    this.onUnavailable,
  }) : _guest = isGuest;

  final Room room;

  /// The LiveKit room this device is in right now.
  String meetingUid;

  /// The login token, read fresh for every call; empty without one.
  final String Function() authorization;

  final bool _guest;

  /// No account: the choice lives on this device and goes with register as
  /// `device_pref`. Also true once the server says the setting is per device.
  bool get isGuest => _guest || settings.value?.isDeviceScope == true;

  /// The server doesn't support the feature (an environment it hasn't reached
  /// yet). The screen may fall back to the older client-side prompt.
  final VoidCallback? onUnavailable;

  static const String attrDeadline = 'auto_leave_deadline';
  static const String attrPromptedAt = 'auto_leave_prompted_at';
  static const String attrRemoved = 'auto_leave_removed';

  /// Set while the server is asking. Null hides the prompt.
  final ValueNotifier<AutoLeavePrompt?> prompt = ValueNotifier(null);

  /// The last settings the server returned, for the Settings switch.
  final ValueNotifier<AutoLeaveSettings?> settings = ValueNotifier(null);

  /// Server clock minus this device's clock, measured at register.
  int _offsetMs = 0;

  /// Whether the server took the registration: from then on the server's
  /// prompt is the only one.
  bool _registered = false;
  bool _unavailable = false;
  bool _disposed = false;

  /// A deadline the person already answered Stay to, kept hidden until the
  /// server takes the attribute away or writes a new one.
  int? _answeredDeadline;

  bool _removed = false;
  int _registerGeneration = 0;
  int _registerRetries = 0;
  Timer? _registerRetry;
  Timer? _timeoutRetry;
  EventsListener<RoomEvent>? _listener;

  bool get isRegistered => _registered;

  bool get isUnavailable => _unavailable;

  /// The server removed this session for being alone, or the prompt ran out:
  /// the disconnect that follows is shown as "You were removed".
  bool get wasRemoved {
    if (_removed) return true;
    if (room.localParticipant?.attributes[attrRemoved] == 'alone') return true;
    final shown = prompt.value;
    return shown != null && shown.timeLeft == Duration.zero;
  }

  void start() {
    _listener ??= room.createListener()
      ..on<ParticipantAttributesChanged>((event) {
        if (event.participant is LocalParticipant) readAttributes();
      });
    readAttributes();
    unawaited(register());
  }

  /// Tells the server this device can show the prompt. Called after every
  /// connect and reconnect, and safe to call again at any time.
  Future<void> register({bool isRetry = false}) async {
    if (_disposed || _unavailable) return;
    _registerRetry?.cancel();
    if (!isRetry) _registerRetries = 0;
    final generation = ++_registerGeneration;
    final devicePref = isGuest ? await AutoLeaveDevicePref.read() : null;
    final sentAt = DateTime.now().millisecondsSinceEpoch;
    final answer = await AutoLeaveApi.register(
      meetingUid: meetingUid,
      devicePref: devicePref,
      authorization: _auth(),
    );
    final receivedAt = DateTime.now().millisecondsSinceEpoch;
    if (_disposed || generation != _registerGeneration) return;

    if (answer.ok) {
      _registered = true;
      final serverNow = _toInt(answer.data['server_now']);
      if (serverNow != null) {
        _offsetMs = serverNow - ((sentAt + receivedAt) ~/ 2);
      }
      settings.value = AutoLeaveSettings.fromJson(answer.data);
      // The deadline may have been written before the clock offset was known.
      readAttributes(recompute: true);
      return;
    }
    if (answer.isUnavailable) {
      _unavailable = true;
      onUnavailable?.call();
      return;
    }
    DaakiaVcLogger.logWarning('Leave empty calls: register failed',
        attributes: {
          'meeting_uid': meetingUid,
          'code': answer.code,
          'status': answer.status,
        },
        reportToSentry: false);
    // Network trouble, or the seat isn't there yet right after a join.
    // A few tries; after that the next reconnect registers again.
    if ((answer.isNetworkError || answer.code == 'no_session') &&
        _registerRetries < 5) {
      _registerRetries++;
      _registerRetry = Timer(Duration(seconds: 3 * _registerRetries),
          () => register(isRetry: true));
    }
  }

  /// Reads the attributes the server keeps on the local participant.
  ///
  /// [recompute] redraws a prompt already showing, after the clock offset
  /// changed.
  void readAttributes({bool recompute = false}) {
    if (_disposed) return;
    final attributes = room.localParticipant?.attributes ?? const {};
    if (attributes[attrRemoved] == 'alone') _removed = true;

    final deadline = int.tryParse(attributes[attrDeadline] ?? '');
    if (deadline == null) {
      _answeredDeadline = null;
      _timeoutRetry?.cancel();
      prompt.value = null;
      return;
    }
    if (deadline == _answeredDeadline) return;
    _answeredDeadline = null;
    // Already showing this deadline (possibly pushed back by a timeout
    // answer): leave its countdown alone.
    if (!recompute && prompt.value?.serverDeadlineMs == deadline) return;

    final promptedAt = int.tryParse(attributes[attrPromptedAt] ?? '');
    _show(deadline, promptedAt);
  }

  void _show(int serverDeadline, int? serverPromptedAt,
      {DateTime? localDeadline}) {
    final responseMs =
        settings.value?.responseMs ?? AutoLeaveSettings.defaultResponseMs;
    final windowMs = serverPromptedAt != null && serverPromptedAt < serverDeadline
        ? serverDeadline - serverPromptedAt
        : responseMs;
    prompt.value = AutoLeavePrompt(
      serverDeadlineMs: serverDeadline,
      deadline: localDeadline ??
          DateTime.fromMillisecondsSinceEpoch(serverDeadline - _offsetMs),
      window: Duration(milliseconds: windowMs),
    );
  }

  /// Stay in meeting. Hides the prompt at once; if the server can't be
  /// reached the prompt comes back and the call is tried again.
  Future<void> stay() async {
    final current = prompt.value;
    if (current == null) return;
    _answeredDeadline = current.serverDeadlineMs;
    _timeoutRetry?.cancel();
    prompt.value = null;

    const retryDelays = [Duration.zero, Duration(seconds: 1), Duration(seconds: 3)];
    for (var i = 0; i < retryDelays.length; i++) {
      if (retryDelays[i] > Duration.zero) await Future.delayed(retryDelays[i]);
      if (_disposed) return;
      final answer =
          await AutoLeaveApi.respond(meetingUid: meetingUid, action: 'stay', authorization: _auth());
      if (_disposed) return;
      if (answer.ok) {
        // A retry that got through after the prompt came back.
        if (prompt.value?.serverDeadlineMs == current.serverDeadlineMs) {
          _answeredDeadline = current.serverDeadlineMs;
          prompt.value = null;
        }
        return;
      }
      if (i == 0) {
        // Show it again while retrying, with whatever time is really left.
        _answeredDeadline = null;
        readAttributes();
      }
    }
  }

  /// Leave now: tells the server, then the screen leaves the normal way.
  /// Never waits long; leaving must not hang on the network.
  Future<void> leave() async {
    _timeoutRetry?.cancel();
    prompt.value = null;
    await AutoLeaveApi.respond(
      meetingUid: meetingUid,
      action: 'leave',
      authorization: _auth(),
      timeout: const Duration(seconds: 3),
    );
  }

  /// The countdown reached 0:00. The server removes the person only if its
  /// own deadline has passed.
  Future<void> countdownEnded() async {
    _timeoutRetry?.cancel();
    final current = prompt.value;
    if (current == null || _disposed) return;
    final answer = await AutoLeaveApi.respond(
        meetingUid: meetingUid, action: 'timeout', authorization: _auth());
    if (_disposed || prompt.value?.serverDeadlineMs != current.serverDeadlineMs) {
      return;
    }
    if (!answer.ok) {
      // The server removes at its deadline anyway; keep asking meanwhile.
      _timeoutRetry = Timer(const Duration(seconds: 3), countdownEnded);
      return;
    }
    if (_toBool(answer.data['removed']) == true) {
      _removed = true;
      return;
    }
    final newDeadline = _toInt(answer.data['deadline']);
    if (newDeadline == null) {
      // Someone joined, or Stay was pressed on another device.
      _answeredDeadline = current.serverDeadlineMs;
      prompt.value = null;
      return;
    }
    // This device's clock ran ahead: keep counting to the server's deadline,
    // then send timeout again. Never less than a couple of seconds, so a clock
    // that is still off can't turn this into a tight loop.
    final promptedAt = newDeadline - current.window.inMilliseconds;
    final earliest = DateTime.now().add(const Duration(seconds: 2));
    var local = DateTime.fromMillisecondsSinceEpoch(newDeadline - _offsetMs);
    if (local.isBefore(earliest)) local = earliest;
    _show(newDeadline, promptedAt, localDeadline: local);
  }

  /// Fresh settings for the Settings switch, following this meeting's
  /// company; the ones from register when the server can't be reached.
  Future<AutoLeaveSettings?> loadSettings() async {
    final answer = await AutoLeaveApi.getSetting(
        meetingUid: meetingUid, authorization: _auth());
    if (_disposed) return null;
    if (!answer.ok) return settings.value;
    var fresh = AutoLeaveSettings.fromJson(answer.data,
        enabled: settings.value?.enabled ?? true);
    if (fresh.userEnabled == null && isGuest) {
      fresh = fresh.copyWith(userEnabled: await AutoLeaveDevicePref.read());
    }
    settings.value = fresh;
    return fresh;
  }

  /// The person changed the switch in the meeting. Returns null when saved,
  /// or the message to show.
  Future<String?> setEnabled(bool enabled, {required String source}) async {
    final inMeeting = source == AutoLeaveApi.sourceInMeeting;
    if (isGuest) await AutoLeaveDevicePref.write(enabled);
    final answer = await AutoLeaveApi.putSetting(
      enabled: enabled,
      source: source,
      meetingUid: inMeeting ? meetingUid : null,
      authorization: _auth(),
    );
    if (answer.ok) {
      final current = settings.value;
      final userEnabled = _toBool(answer.data['user_enabled']) ?? enabled;
      if (current != null) {
        settings.value = current.copyWith(userEnabled: userEnabled);
      }
      if (!enabled && inMeeting) {
        // The server closes an open prompt; don't wait for the attribute.
        _answeredDeadline = prompt.value?.serverDeadlineMs;
        prompt.value = null;
      }
      return null;
    }
    // A guest's choice is kept on the device even when there is no account.
    if (isGuest && answer.code == 'no_account') {
      final current = settings.value;
      if (current != null) {
        settings.value = current.copyWith(userEnabled: enabled);
      }
      return null;
    }
    if (answer.isNetworkError) return 'Could not save. Check your connection.';
    return answer.message ?? 'Could not save the setting.';
  }

  String? _auth() {
    final token = authorization();
    return token.isEmpty ? null : token;
  }

  void dispose() {
    _disposed = true;
    _registerRetry?.cancel();
    _timeoutRetry?.cancel();
    unawaited(_listener?.dispose());
    _listener = null;
    prompt.dispose();
    settings.dispose();
  }
}

int? _toInt(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value) ?? double.tryParse(value)?.toInt();
  return null;
}

bool? _toBool(Object? value) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    if (value == 'true' || value == '1') return true;
    if (value == 'false' || value == '0') return false;
  }
  return null;
}
