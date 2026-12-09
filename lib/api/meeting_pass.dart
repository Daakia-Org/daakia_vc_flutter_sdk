/// The meeting pass: the backend's long-lived, meeting-scoped proof of who
/// this device is in a meeting.
///
/// `rtc/meeting/join` returns it as `meeting_pass`. Every in-meeting call
/// sends it back as `X-Meeting-Pass`, and the backend works out host, co-host
/// or participant from it live on each request. That is what keeps a host or
/// co-host in their role after the login token expires mid-meeting, after a
/// rejoin and after an app restart with the login still valid, until the
/// meeting ends plus a grace period.
///
/// The pass is a credential: it is kept in memory only, never logged, and
/// never sent to anything but our own API (and the whiteboard page, which
/// strips it from its URL).
class MeetingPass {
  MeetingPass._();

  static const String header = 'X-Meeting-Pass';

  /// Error codes the backend puts in `data.code` of a refused request.
  static const String requiredCode = 'MEETING_PASS_REQUIRED';
  static const String invalidCode = 'MEETING_PASS_INVALID';
  static const String expiredCode = 'MEETING_PASS_EXPIRED';
  static const String revokedCode = 'MEETING_PASS_REVOKED';
  static const String authTokenExpiredCode = 'AUTH_TOKEN_EXPIRED';

  static final Map<String, String> _passes = {};
  static String? _meetingUid;

  /// A breakout room is named `<meetingUid>__<suffix>`; its pass is the main
  /// meeting's.
  static String baseMeetingUid(String uid) => uid.split('__').first;

  /// The meeting this device is joining or in. Requests carry its pass.
  static String? get meetingUid => _meetingUid;

  static void bind(String meetingUid) {
    _meetingUid = meetingUid.isEmpty ? null : baseMeetingUid(meetingUid);
  }

  /// The stored pass of the bound meeting.
  static String? get current {
    final uid = _meetingUid;
    return uid == null ? null : _passes[uid];
  }

  static String? passFor(String meetingUid) =>
      _passes[baseMeetingUid(meetingUid)];

  /// Saves the pass a join returned; every join returns it again, so the
  /// latest one always wins.
  static void save(String meetingUid, String? pass) {
    if (meetingUid.isEmpty || pass == null || pass.isEmpty) return;
    _passes[baseMeetingUid(meetingUid)] = pass;
  }

  /// Forgets [meetingUid]'s pass: the meeting ended, or the backend refused
  /// the pass. Leaving the meeting or a breakout room closing does not clear
  /// it, since a rejoin with it restores this device's role.
  static void clear(String meetingUid) {
    _passes.remove(baseMeetingUid(meetingUid));
  }

  /// Forgets every pass. Call on an explicit sign-out: otherwise someone using
  /// the app afterwards could rejoin those meetings as the signed-out host.
  /// An automatic session expiry should keep them.
  static void clearAll() {
    _passes.clear();
    _meetingUid = null;
  }
}

/// Supplies a fresh login token when the backend answers an in-meeting call
/// with `AUTH_TOKEN_EXPIRED`.
///
/// Given the token the refused request sent, return the login token to retry
/// with: a newly refreshed one, or the current one if [staleToken] was already
/// replaced. Return null when the login is gone for good; the request is then
/// retried once without a login, and the meeting pass alone keeps this
/// device's role.
typedef AuthTokenRefresher = Future<String?> Function(String staleToken);

class MeetingAuth {
  MeetingAuth._();

  static AuthTokenRefresher? _refresher;

  /// Login tokens already replaced in this meeting, mapped to their
  /// replacement. Screens hold on to the token they were given at join, so
  /// later requests with it are sent with the replacement instead.
  static final Map<String, String> _replaced = {};

  static void setRefresher(AuthTokenRefresher? refresher) {
    _refresher = refresher;
  }

  /// [token], or the token that replaced it.
  static String resolve(String token) {
    var current = token;
    // Follow a chain of refreshes; bounded in case of a cycle.
    for (var i = 0; i < 8 && _replaced.containsKey(current); i++) {
      current = _replaced[current]!;
    }
    return current;
  }

  /// The token to retry a request with after [staleToken] was refused, or
  /// null for no login. A failed refresh is not remembered, so the next
  /// refused request asks again (the failure may have been the network).
  static Future<String?> refresh(String staleToken) async {
    final replaced = resolve(staleToken);
    if (replaced != staleToken) return replaced;
    String? fresh;
    try {
      fresh = await _refresher?.call(staleToken);
    } catch (_) {
      fresh = null;
    }
    if (fresh == null || fresh.isEmpty || fresh == staleToken) return null;
    _replaced[staleToken] = fresh;
    if (_replaced.length > 16) _replaced.remove(_replaced.keys.first);
    return fresh;
  }
}
