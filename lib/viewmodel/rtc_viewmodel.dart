import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:daakia_vc_flutter_sdk/model/daakia_meeting_configuration.dart';
import 'package:daakia_vc_flutter_sdk/api/injection.dart';
import 'package:daakia_vc_flutter_sdk/rtc/auto_leave.dart';
import 'package:daakia_vc_flutter_sdk/events/rtc_events.dart';
import 'package:daakia_vc_flutter_sdk/model/consent_participant.dart';
import 'package:daakia_vc_flutter_sdk/model/edit_message.dart';
import 'package:daakia_vc_flutter_sdk/model/invited_participant.dart';
import 'package:daakia_vc_flutter_sdk/model/participant_attendance_data.dart';
import 'package:daakia_vc_flutter_sdk/model/reaction_model.dart';
import 'package:daakia_vc_flutter_sdk/model/remote_activity_data.dart';
import 'package:daakia_vc_flutter_sdk/model/reply_message.dart';
import 'package:daakia_vc_flutter_sdk/model/transcription_action_model.dart';
import 'package:daakia_vc_flutter_sdk/model/transcription_model.dart';
import 'package:daakia_vc_flutter_sdk/resources/json/language_json.dart';
import 'package:daakia_vc_flutter_sdk/utils/storage_helper.dart';
import 'package:daakia_vc_flutter_sdk/utils/utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_background/flutter_background.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:uuid/uuid.dart';

import '../model/annotation_stroke.dart';
import '../enum/chat_type_enum.dart';
import '../enum/attendance_role_enum.dart';
import '../model/action_model.dart';
import '../model/caption_data.dart';
import '../model/emoji_message.dart';
import '../model/language_model.dart';
import '../model/meeting_details.dart';
import '../model/white_board_data.dart';
import '../model/private_chat_model.dart';
import '../model/raised_hand.dart';
import '../model/send_message_model.dart';
import '../rtc/widgets/participant_info.dart';
import '../utils/chat_message_mapper.dart';
import '../utils/consent_status_enum.dart';
import '../utils/constants.dart';
import '../utils/annotation_actions.dart';
import '../utils/meeting_actions.dart';
import '../utils/meeting_end_time.dart';
import '../rtc/audio_routing.dart';

class RtcViewmodel extends ChangeNotifier {
  final List<RemoteActivityData> _messageList = [];
  final List<RemoteActivityData> _lobbyRequestList = [];
  final Map<String, PrivateChatModel> _privateChat = {};
  late Room room;
  late MeetingDetails meetingDetails;

  final List<ParticipantTrack> _participantTracks = [];

  final Map<String, bool> _raisedHandMap = {};
  final List<RaisedHand> _raisedHandQueue = [];

  bool _isMyHandRaised = false;

  bool isChatOpen = false;
  int _unreadMessageCount = 0;

  bool isPrivateChatOpen = false;
  int _unreadMessageCountPrivateChat = 0;

  bool _isCoHost = false;

  bool _isRecording = false;

  bool _isMeetingEnded = false;

  // True while an iOS audio session interruption (e.g. phone call) is active.
  // The mic button is disabled during this window.
  bool isAudioInterrupted = false;

  void setAudioInterrupted(bool value) {
    isAudioInterrupted = value;
    notifyListeners();
  }

  // Getter
  bool get isMeetingEnded => _isMeetingEnded;

// Setter
  set isMeetingEnded(bool value) {
    _isMeetingEnded = value;
    notifyListeners();
  }

  void setCoHost(bool isCoHost) {
    _isCoHost = isCoHost;
    notifyListeners();
  }

  bool getCoHost() => _isCoHost;

  int getUnReadCount() {
    return _unreadMessageCount;
  }

  void increaseUnreadCount() {
    if (isChatOpen) return;
    _unreadMessageCount++;
    sendMainChatControllerEvent(UpdateView());
    notifyListeners();
  }

  void resetUnreadCount() {
    _unreadMessageCount = 0;
    sendMainChatControllerEvent(UpdateView());
    notifyListeners();
  }

  int getUnreadCountPrivateChat() {
    return _unreadMessageCountPrivateChat;
  }

  void increaseUnreadPrivateChatCount() {
    _unreadMessageCountPrivateChat++;
    sendMainChatControllerEvent(UpdateView());
    notifyListeners();
  }

  void resetUnreadPrivateChatCount(PrivateChatModel person) {
    if (_unreadMessageCountPrivateChat == 0) return;
    _unreadMessageCountPrivateChat -= person.unreadCount;
    person.unreadCount = 0;
    sendMainChatControllerEvent(UpdateView());
    notifyListeners();
  }

  final DaakiaMeetingConfiguration? sdkConfiguration;

  bool get saveAttachmentToDownloads => sdkConfiguration?.saveAttachmentToDownloads == true;
  bool get useCallTerminology => sdkConfiguration?.useCallTerminology == true;

  RtcViewmodel(this.room, this.meetingDetails, {this.sdkConfiguration});

  List<RemoteActivityData> getMessageList() {
    return _messageList;
  }

  void addMessage(RemoteActivityData message) {
    _messageList.add(message);
    increaseUnreadCount();
    notifyListeners();
    sendPublicChatEvent(UpdateView());
  }

  void addAllMessage(List<RemoteActivityData> message) {
    _messageList.addAll(message);
    notifyListeners();
    sendPublicChatEvent(UpdateView());
  }

  void addPrivateMessage(RemoteActivityData message) {
    if (message.identity != null) {
      final identity = message.identity?.identity ?? "";
      final name = message.identity?.name ?? "Unknown";

      checkAndCreatePrivateChat(identity, name);
      _privateChat[identity]?.chats.add(message);

      final chatModel = _privateChat[identity];
      if (chatModel == null) return;

      // ✅ FIXED LOGIC
      // Increase unread if:
      // - Chat page is closed (normal case)
      // - OR Chat page is open but this particular chat is not selected
      if ((chatModel.identity != _privateChatIdentity) || !isPrivateChatOpen) {
        chatModel.unreadCount++;
        increaseUnreadPrivateChatCount();
      }
    } else {
      final identity = message.userIdentity ?? "Unknown";
      final name = message.userName ?? "Unknown";

      _privateChat.putIfAbsent(
        identity,
        () => PrivateChatModel(identity: identity, name: name, chats: []),
      );
      _privateChat[identity]?.chats.add(message);
    }

    notifyListeners();
    sendPrivateChatEvent(UpdateView());
  }

  void checkAndCreatePrivateChat(String? identity, String? name) {
    _privateChat.putIfAbsent(
        identity ?? "Unknown",
        () => PrivateChatModel(
            identity: identity ?? "Unknown",
            name: name ?? "Unknown",
            chats: []));
    notifyListeners();
    sendPrivateChatEvent(UpdateView());
  }

  Map<String, PrivateChatModel> getPrivateMessage() {
    return _privateChat;
  }

  List<RemoteActivityData> getPrivateChatForParticipant(String identity) {
    return _privateChat[identity]?.chats ?? [];
  }

  bool hasPrivateChat(String identity) {
    return _privateChat[identity]?.chats.isNotEmpty ?? false;
  }

  Future<void> sendPublicMessage(String userMessage) async {
    if (!Utils.isMessageSizeValid(userMessage)) {
      sendMessageToUI("Message is too long! Please shorten it and try again.");
      return;
    }
    // Create a message
    final message = SendMessageModel(
      action: MeetingActions.sendPublicMessage,
      id: const Uuid().v4(),
      // Generate a unique ID
      message: userMessage,
      timestamp: DateTime.now().millisecondsSinceEpoch,
      // Current timestamp
      isReplied: _publicReplyDraft != null,
      replyMessage: _publicReplyDraft,
    );

    // Publish the data to the LiveKit room
    await room.localParticipant?.publishData(
      utf8.encode(jsonEncode(message)), // Convert to bytes,
      reliable: true,
    );

    // Update the message list
    addMessage(
      RemoteActivityData(
          identity: null,
          fromUserId: room.localParticipant?.identity,
          id: message.id,
          message: message.message,
          timestamp: message.timestamp,
          action: MeetingActions.sendPublicMessage,
          // Assuming no action is provided
          isSender: true,
          // isSender
          replyMessage: message.replyMessage),
    );
    publicReplyDraft = null;
  }

  Future<void> sendPrivateMessage(
      String? identity, String? name, String userMessage) async {
    if (!Utils.isMessageSizeValid(userMessage)) {
      sendMessageToUI("Message is too long! Please shorten it and try again.");
      return;
    }
    // Create a message
    final message = SendMessageModel(
      action: MeetingActions.sendPrivateMessage,
      id: const Uuid().v4(),
      // Generate a unique ID
      message: userMessage,
      timestamp: DateTime.now().millisecondsSinceEpoch,
      // Current timestamp
      isReplied: privateReplyDraft != null,
      replyMessage: privateReplyDraft,
    );

    if (identity != null) {
      List<String> participantList = [identity];
      try {
        // Publish the data to the LiveKit room
        await room.localParticipant?.publishData(
          utf8.encode(jsonEncode(message)), // Convert to bytes,
          reliable: true,
          destinationIdentities: participantList,
        );

        // Update the message list
        addPrivateMessage(
          RemoteActivityData(
              identity: null,
              id: message.id,
              message: message.message,
              timestamp: message.timestamp,
              action: MeetingActions.sendPrivateMessage,
              // Assuming no action is provided
              isSender: true,
              // isSender
              userIdentity: identity,
              userName: name,
              replyMessage: message.replyMessage),
        );
        privateReplyDraft = null;
      } catch (e) {
        if (kDebugMode) {
          print('Error sending private action: $e');
        }
      }
    }
  }

  Future<void> sendPrivateAction(ActionModel action, String? identity) async {
    if (!MeetingActions.isValidAction(action.action)) {
      sendMessageToUI("Action not allowed.");
      return;
    }

    if (identity != null) {
      List<String> participantList = [identity];
      try {
        String jsonData = jsonEncode(action.toJson());
        await room.localParticipant?.publishData(
          utf8.encode(jsonData),
          reliable: true,
          destinationIdentities: participantList,
        );
      } catch (e) {
        if (kDebugMode) {
          print('Error sending private action: $e');
        }
      }
    }
  }

  Future<void> sendAction(ActionModel action) async {
    if (!MeetingActions.isValidAction(action.action)) {
      sendMessageToUI("Action not allowed.");
      return;
    }

    try {
      String jsonData = jsonEncode(action.toJson());
      await room.localParticipant?.publishData(
        utf8.encode(jsonData),
        reliable: true,
      );
      setHandRaisedForLocal(action);
    } catch (e) {
      if (kDebugMode) {
        print('Error sending action: $e');
      }
    }
  }

  void addParticipant(List<ParticipantTrack> participants) {
    // Clear the existing list
    _participantTracks.clear();

    // Create a map to store unique participants by identity
    final Map<String, ParticipantTrack> uniqueParticipants = {};

    for (var participantTrack in participants) {
      final identity = participantTrack.participant.identity;

      if (participantTrack.type == ParticipantTrackType.kScreenShare) {
        // If it's a screen share, update or add the entry
        uniqueParticipants[identity] = ParticipantTrack(
          participant: participantTrack.participant,
          type: ParticipantTrackType.kScreenShare,
        );
      } else {
        // If it's a user media track, add it only if no screen share exists for the participant
        uniqueParticipants.putIfAbsent(identity, () => participantTrack);
      }
    }

    // Sort participants to ensure local participant comes first
    ParticipantTrack? localParticipant =
        uniqueParticipants.values.firstWhereOrNull(
      (participantTrack) =>
          participantTrack.participant.identity ==
          room.localParticipant?.identity,
    );

    // Add local participant first if it exists
    if (localParticipant != null) {
      _participantTracks.add(localParticipant);
    }

    // Add the remaining participants excluding the local participant
    _participantTracks.addAll(
      uniqueParticipants.values.where(
        (participantTrack) =>
            participantTrack.participant.identity !=
            room.localParticipant?.identity,
      ),
    );

    updateIdentityToNameMap();
    requestForTranscriptionState();
    // Notify listeners of the update
    notifyListeners();
  }

  List<ParticipantTrack> getParticipantList() {
    return _participantTracks;
  }

  void addParticipantInLobby(RemoteActivityData participant) {
    _lobbyRequestList.add(participant);
  }

  List<RemoteActivityData> getLobbyRequestList() {
    return _lobbyRequestList;
  }

  //===========================RTC Controls====================

  bool _isAudioPermissionEnable = true;
  bool _isVideoPermissionEnable = true;

  LocalParticipant get participant => room.localParticipant!;

  String get selfIdentity => room.localParticipant?.identity ?? "";

  Future<void> disableAudio() async {
    await _setMicrophoneLogged(false);
    notifyListeners();
  }

  Future<void> enableAudio() async {
    // Talking without hearing anyone makes no sense, so unmuting (the mic
    // button, or accepting the host's request) brings audio back first.
    if (_isAudioDisconnected) await joinAudio(announce: false);
    await _setMicrophoneLogged(true);
    notifyListeners();
  }

  //===============================[Meeting audio off]===============================

  bool _isAudioDisconnected = false;

  /// Meeting audio off on this device ("leave computer audio"): still in the
  /// meeting, but the mic is off, nobody else is heard and the SDK's own
  /// sounds stay quiet until [joinAudio]. For a second device in the same room
  /// as one that is already in the meeting.
  bool get isAudioDisconnected => _isAudioDisconnected;

  EventsListener<RoomEvent>? _audioDisconnectListener;

  /// Turns the mic off and unsubscribes from every remote audio track,
  /// including ones published or re-subscribed (after a reconnect) later.
  Future<void> disconnectAudio() async {
    if (_isAudioDisconnected) return;
    _isAudioDisconnected = true;
    notifyListeners();
    if (participant.isMicrophoneEnabled()) {
      await _setMicrophoneLogged(false);
    }
    for (final remote in room.remoteParticipants.values) {
      for (final publication in remote.audioTrackPublications) {
        await publication.unsubscribe();
      }
    }
    // Auto-subscribe brings new audio tracks in; drop them as they arrive.
    _audioDisconnectListener ??= room.createListener()
      ..on<TrackSubscribedEvent>((event) {
        if (_isAudioDisconnected && event.track is RemoteAudioTrack) {
          event.publication.unsubscribe();
        }
      });
    notifyListeners();
  }

  /// Hears everyone again. The mic stays off: joining audio isn't unmuting.
  /// [announce] says so in a room notice; off when unmuting comes next.
  Future<void> joinAudio({bool announce = true}) async {
    if (!_isAudioDisconnected) return;
    _isAudioDisconnected = false;
    await _audioDisconnectListener?.dispose();
    _audioDisconnectListener = null;
    for (final remote in room.remoteParticipants.values) {
      for (final publication in remote.audioTrackPublications) {
        await publication.subscribe();
      }
    }
    notifyListeners();
    if (announce) sendMessageToUI('Audio reconnected. Your mic is muted.');
  }

  // Diagnostics: records each mic toggle and the resulting publication state,
  // so a "mic button on but nobody hears me" report can be traced in Datadog.
  // Errors are logged and re-thrown, keeping the existing behaviour.
  Future<void> _setMicrophoneLogged(bool enabled) async {
    DaakiaAudioRouting.diag('mic', {'requested': enabled});
    try {
      await participant.setMicrophoneEnabled(enabled);
    } catch (e) {
      DaakiaAudioRouting.diag('micError', {
        'requested': enabled,
        'error': e.toString(),
      });
      rethrow;
    }
    // LiveKit settles the mute state asynchronously; read it a moment later so
    // the record shows the real outcome, without delaying the caller.
    unawaited(Future.delayed(const Duration(milliseconds: 500), () {
      final pub =
          participant.getTrackPublicationBySource(TrackSource.microphone);
      DaakiaAudioRouting.diag('micResult', {
        'requested': enabled,
        'isMicrophoneEnabled': participant.isMicrophoneEnabled(),
        'published': pub != null,
        'muted': pub?.muted,
        'engineRecording':
            // ignore: experimental_member_use
            AudioManager.instance.audioEngineState.isRecordingEnabled,
      });
    }));
  }

  Future<void> disableVideo() async {
    await participant.setCameraEnabled(false);
    notifyListeners();
  }

  Future<void> enableVideo() async {
    await participant.setCameraEnabled(true);
    notifyListeners();
  }

  /// Releases the LiveKit camera so the native camera UI can use it.
  /// Returns whether the camera was active, so the caller can restore it.
  Future<bool> pauseCameraForHandoff() async {
    final wasEnabled = participant.isCameraEnabled();
    if (wasEnabled) {
      await participant.setCameraEnabled(false);
      notifyListeners();
    }
    return wasEnabled;
  }

  Future<void> resumeCameraAfterHandoff(bool wasEnabled) async {
    if (wasEnabled) {
      await participant.setCameraEnabled(true);
      notifyListeners();
    }
  }

  double getMicAlpha() {
    if (isAudioInterrupted) return 0.5;
    if (isHost() || isCoHost()) return 1.0;
    if (!isAudioPermissionEnable) {
      return isMicPermissionGranted ? 1.0 : 0.5;
    }
    return 1.0;
  }

  double getCameraAlpha() {
    if (isHost() || isCoHost()) return 1.0;
    if (!isVideoPermissionEnable) {
      return isVideoPermissionGranted ? 1.0 : 0.5;
    }
    return 1.0;
  }

  bool isVisibleForHost(String role, String targetRole) {
    return role == "moderator";
  }

  bool isVisibleForCoHost(String role, String targetRole) {
    return role == "cohost" && targetRole != "moderator";
  }

  void removeFromCall(String identity) {
    Map<String, dynamic> body = {
      "participant_id": identity,
      "meeting_uid": meetingDetails.meetingUid
    };
    networkRequestHandler(
      apiCall: () =>
          apiClient.removeParticipant(meetingDetails.authorizationToken, selfIdentity, body),
      onSuccess: (_) => sendMessageToUI("Participant Removed"),
      onError: (message) => sendMessageToUI(message),
    );
  }

  final Set<String> _movingToLobby = {};

  /// Whether a move to the lobby for [identity] is still in flight.
  bool isMovingToLobby(String identity) => _movingToLobby.contains(identity);

  /// Whether this host / co-host may send [participant] back to the lobby.
  /// Mirrors the web's `canMoveParticipantToLobby`. Participants on the
  /// mobile apps are included, since the apps handle being moved.
  bool canMoveToLobby(Participant participant) {
    final local = room.localParticipant;
    if (local == null || participant.identity == local.identity) return false;
    if (meetingDetails.meetingBasicDetails?.isLobbyMode != true) return false;
    if (!isHost() && !isCoHost()) return false;
    if (participant.kind != ParticipantKind.STANDARD) return false;
    if (Utils.isHost(participant.metadata) ||
        Utils.isCoHost(participant.metadata)) {
      return false;
    }
    return true;
  }

  void moveToLobby(Participant participant) {
    final identity = participant.identity;
    if (!_movingToLobby.add(identity)) return;
    notifyListeners();
    final name = participant.name.isNotEmpty ? participant.name : identity;
    networkRequestHandler(
      apiCall: () => apiClient.moveParticipantToLobby(
        meetingDetails.authorizationToken,
        {
          "meeting_uid": meetingDetails.meetingUid,
          "participant_identity": identity,
        },
      ),
      onSuccess: (_) => sendMessageToUI("$name moved to the lobby."),
      onError: (message) => sendMessageToUI(message),
    ).whenComplete(() {
      _movingToLobby.remove(identity);
      if (!isMeetingEnded) notifyListeners();
    });
  }

  int _coHostCount = 0;

  // Getter
  int get coHostCount => _coHostCount;

// Setter
  set coHostCount(int value) {
    _coHostCount = value;
    notifyListeners();
  }

  /// [onDone] runs once the new co-host has been told, so a caller about to
  /// leave the meeting doesn't disconnect before the message goes out.
  /// [onFailed], when given, receives the backend's message instead of it
  /// being shown as a room notice.
  void makeCoHost(String identity, bool isCoHost,
      {VoidCallback? onDone, ValueChanged<String>? onFailed}) {
    Map<String, dynamic> body = {
      "participant_identity": identity,
      "meeting_uid": meetingDetails.meetingUid,
      "is_co_host": isCoHost
    };
    networkRequestHandler(
      apiCall: () =>
          apiClient.makeCoHost(meetingDetails.authorizationToken, selfIdentity, body),
      onSuccess: (_) async {
        if (!meetingDetails.features!.isAllowMultipleCoHost()) {
          if (isCoHost) {
            coHostCount++;
          } else {
            coHostCount--;
          }
        }
        await sendPrivateAction(
            ActionModel(
                action: !isCoHost
                    ? MeetingActions.removeCoHost
                    : MeetingActions.makeCoHost,
                user: {"name": room.localParticipant?.name}),
            identity);
        onDone?.call();
      },
      onError: (message) {
        if (onFailed != null) {
          onFailed(message);
        } else {
          sendMessageToUI(message);
        }
      },
    );
  }

  void setRecording(bool isRecording) {
    _isRecording = isRecording;
    notifyListeners();
  }

  bool get isRecording => _isRecording;

  bool _isRecordingActionInProgress = false;

  bool get isRecordingActionInProgress => _isRecordingActionInProgress;

  set isRecordingActionInProgress(bool value) {
    if (_isRecordingActionInProgress == value) return; // avoid redundant rebuilds
    _isRecordingActionInProgress = value;

    if (!value) cancelResetRecordingAction();

    notifyListeners();
  }

  bool isRecordingStartByMe = false;

  bool _isScreenShareActionInProgress = false;

  bool get isScreenShareActionInProgress => _isScreenShareActionInProgress;

  set isScreenShareActionInProgress(bool value) {
    if (_isScreenShareActionInProgress == value) return;
    _isScreenShareActionInProgress = value;
    notifyListeners();
  }

  String? dispatchId;
  bool _stopRecordingRetried = false;

  void startRecording({bool isNeedToShowError = true}) {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
    };
    networkRequestHandler(
      apiCall: () =>
          apiClient.startRecording(meetingDetails.authorizationToken, selfIdentity, body),
      onSuccess: (data) {
        isRecordingStartByMe = true;
        dispatchId = data?.dispatchId.id;
        resetRecordingActionInProgressAfterDelay(10);
        sendMessageToUI("Recording is starting...");
        sendAction(ActionModel(
          action: MeetingActions.startRecording,
          dispatchId: dispatchId,
        ));
      },
      onError: (message) {
        isRecordingActionInProgress = false;
        if (isNeedToShowError) {
          sendMessageToUI(message);
        }
      },
    );
  }

  void stopRecording({bool isNeedToShowError = true}) {
    if (dispatchId == null) {
      // No dispatchId available, fetch it first
      getRecordingDispatchedId(
        isNeedToShowError: isNeedToShowError,
        onComplete: () {
          if (dispatchId != null) {
            _attemptStopRecording(isNeedToShowError: isNeedToShowError);
          } else {
            isRecordingActionInProgress = false;
            if (isNeedToShowError) {
              sendMessageToUI(
                  "Unable to stop recording: dispatch ID not found.");
            }
          }
        },
      );
    } else {
      _attemptStopRecording(isNeedToShowError: isNeedToShowError);
    }
  }

  void _attemptStopRecording({bool isNeedToShowError = true}) {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "dispatch_id": dispatchId,
    };

    networkRequestHandler(
      apiCall: () =>
          apiClient.stopRecording(meetingDetails.authorizationToken, selfIdentity, body),
      onSuccess: (_) {
        _stopRecordingRetried = false;
        isRecordingStartByMe = false;
        dispatchId = null;
        resetRecordingActionInProgressAfterDelay();
        sendMessageToUI("Recording is stopping...");
        sendAction(ActionModel(action: MeetingActions.stopRecording));

        try {
          meetingDetails
              .meetingBasicDetails?.meetingConfig?.recordingForceStopped = 1;
        } catch (_) {}
      },
      onError: (message) {
        // Fail-safe retry logic (only once)
        if (!_stopRecordingRetried) {
          _stopRecordingRetried = true;
          if (isNeedToShowError) {
            sendMessageToUI("Retrying to stop recording...");
          }
          getRecordingDispatchedId(
            isNeedToShowError: false,
            onComplete: () {
              if (dispatchId != null) {
                _attemptStopRecording(isNeedToShowError: isNeedToShowError);
              } else {
                isRecordingActionInProgress = false;
                sendMessageToUI(
                    "Unable to stop recording: dispatch ID not found.");
              }
            },
          );
        } else {
          isRecordingActionInProgress = false;
          _stopRecordingRetried = false;
          if (isNeedToShowError) {
            sendMessageToUI(message);
          }
        }
      },
    );
  }

  void getRecordingDispatchedId({
    bool isNeedToShowError = true,
    VoidCallback? onComplete,
  }) {
    networkRequestHandler(
      apiCall: () => apiClient.getRecordingDispatchedId(
        meetingDetails.authorizationToken,
        selfIdentity,
        meetingDetails.meetingUid,
      ),
      onSuccess: (data) {
        dispatchId = data?.dispatchId;
        onComplete?.call();
      },
      onError: (message) {
        if (isNeedToShowError) {
          sendMessageToUI(message);
        }
        onComplete?.call();
      },
    );
  }

  Timer? _resetTimer;

  void resetRecordingActionInProgressAfterDelay([int seconds = 30]) {
    // Cancel any existing timer if one is active
    _resetTimer?.cancel();

    isRecordingActionInProgress = true;

    _resetTimer = Timer(Duration(seconds: seconds), () {
      isRecordingActionInProgress = false;
      _resetTimer = null; // optional: clean up
    });
  }

  void cancelResetRecordingAction() {
    _resetTimer?.cancel();
    _resetTimer = null;
  }

  bool isHost() {
    return Utils.isHost(room.localParticipant?.metadata);
  }

  bool isCoHost() {
    return Utils.isCoHost(room.localParticipant?.metadata);
  }

  bool isHandRaised(String identity) {
    var isHandRaised = _raisedHandMap[identity] ?? false;
    return isHandRaised;
  }

  int? getRaisePosition(String identity) {
    final index = _raisedHandQueue.indexWhere((e) => e.identity == identity);

    if (index == -1) return null;

    return index + 1; // 1-based index like Teams
  }

  void setHandRaised(RemoteActivityData remoteData) {
    final id = remoteData.identity?.identity ?? "";

    if (remoteData.action == "raise_hand") {
      // prevent duplicate
      if (!_raisedHandMap.containsKey(id) || _raisedHandMap[id] == false) {
        _raisedHandMap[id] = true;

        _raisedHandQueue.add(
          RaisedHand(
            identity: id,
            timeStamp: remoteData.timeStamp ?? DateTime.now().millisecondsSinceEpoch,
          ),
        );
      }
    } else {
      _raisedHandMap[id] = false;
      _raisedHandQueue.removeWhere((e) => e.identity == id);
    }

    notifyListeners();
  }

  void clearRaiseHandMemory(String? identity) {
    if (identity == null) return;
    _raisedHandMap[identity] = false;
    _raisedHandQueue.removeWhere((e) => e.identity == identity);
  }


  void stopHandRaisedForAll() {
    _raisedHandMap.clear();
    _raisedHandQueue.clear();
    _isMyHandRaised = false;
    notifyListeners();
  }

  void setMyHandRaised(bool isHandRaised) {
    _isMyHandRaised = isHandRaised;
    notifyListeners();
  }

  bool get isMyHandRaised => _isMyHandRaised;

  List<RaisedHand> get raisedHandQueue => List.unmodifiable(_raisedHandQueue);

  void syncRaiseHand(List<RaisedHand>? serverList) {
    if (serverList == null) return;
    // clear existing state
    _raisedHandMap.clear();
    _raisedHandQueue.clear();

    // sort to ensure correct order (safety)
    serverList.sort((a, b) => a.timeStamp.compareTo(b.timeStamp));

    for (final item in serverList) {
      _raisedHandMap[item.identity] = true;
      _raisedHandQueue.add(item);
    }

    // update my hand state
    final localId = room.localParticipant?.identity ?? "";
    _isMyHandRaised = _raisedHandMap[localId] ?? false;

    notifyListeners();
  }

  void requestRaiseHand() {
    if (room.remoteParticipants.values.isEmpty) return;
    final participant = room.remoteParticipants.values.first;
    sendPrivateAction(
      ActionModel(action: MeetingActions.requestRaisedHands, userIdentity: room.localParticipant?.identity),
      participant.identity,
    );
  }

  void responseRaiseHand(RemoteActivityData action) {
    final identity = action.userIdentity;
    if(identity == null) return;
    if (_raisedHandQueue.isEmpty) return;
    sendPrivateAction(ActionModel(
      action: MeetingActions.responseRaisedHands,
      raisedHands: _raisedHandQueue,
    ), identity);
  }


  void setHandRaisedForLocal(ActionModel action) {
    final id = room.localParticipant?.identity ?? "";

    if (action.action == MeetingActions.raiseHand) {
      if (!(_raisedHandMap[id] ?? false)) {
        _raisedHandMap[id] = true;

        _raisedHandQueue.add(
          RaisedHand(
            identity: id,
            timeStamp: DateTime.now().millisecondsSinceEpoch,
          ),
        );
      }

      _isMyHandRaised = true;
    } else {
      _raisedHandMap[id] = false;
      _raisedHandQueue.removeWhere((e) => e.identity == id);
      _isMyHandRaised = false;
    }

    notifyListeners();
  }

  set isAudioPermissionEnable(bool isAudioPermissionEnable) {
    _isAudioPermissionEnable = isAudioPermissionEnable;
    notifyListeners();
  }

  set isVideoPermissionEnable(bool isVideoPermissionEnable) {
    _isVideoPermissionEnable = isVideoPermissionEnable;
    notifyListeners();
  }

  bool get isAudioPermissionEnable => _isAudioPermissionEnable;

  bool get isVideoPermissionEnable => _isVideoPermissionEnable;

  bool _isWebinarModeEnable = false;
  bool _isAudioModeEnable = false;
  bool _isVideoModeEnable = false;

// Getter and Setter for _isWebinarModeEnable
  bool get isWebinarModeEnable => _isWebinarModeEnable;

  set isWebinarModeEnable(bool value) {
    _isWebinarModeEnable = value;
    _isAudioModeEnable = value;
    _isVideoModeEnable = value;
    notifyListeners();
  }

// Getter and Setter for _isAudioModeEnable
  bool get isAudioModeEnable => _isAudioModeEnable;

  set isAudioModeEnable(bool value) {
    _isAudioModeEnable = value;
    _isWebinarModeEnable = (_isAudioModeEnable || _isVideoModeEnable);
    notifyListeners();
  }

// Getter and Setter for _isVideoModeEnable
  bool get isVideoModeEnable => _isVideoModeEnable;

  set isVideoModeEnable(bool value) {
    _isVideoModeEnable = value;
    _isWebinarModeEnable = (_isAudioModeEnable || _isVideoModeEnable);
    notifyListeners();
  }

  void acceptParticipant(
      {required RemoteActivityData? request,
      required bool accept,
      bool acceptAll = false}) {
    if (request == null) return;
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
    };
    if (!acceptAll) {
      body["request_id"] = request.requestId;
      body["is_admit"] = accept;
    } else {
      body["is_admit_all"] = acceptAll;
    }
    networkRequestHandler(
        apiCall: () => apiClient.acceptParticipantInLobby(selfIdentity, body),
        // Gone from the list and the banner now, not when its heartbeat
        // goes stale.
        onSuccess: (_) => acceptAll
            ? _clearLobbyRequests()
            : removeLobbyRequest(request.requestId),
        onError: (message) => sendMessageToUI(message));
  }

  final Map<String, int> requestTimestamps = {};
  final Set<String> _previousLobbyRequestList = {};
  Timer? _timer;

  List<RemoteActivityData> get lobbyRequestList =>
      List.unmodifiable(_lobbyRequestList);

  /// Adds a request from a `lobby` message, or refreshes its heartbeat: the
  /// server repeats it on every 5 s poll of a pending request. Returns whether
  /// the request is new.
  bool checkAndAddUserToLobbyList(RemoteActivityData remoteData) {
    final requestId = remoteData.requestId ?? "";

    if (!_previousLobbyRequestList.contains(requestId)) {
      _lobbyRequestList.add(remoteData);
      _previousLobbyRequestList.add(requestId);
      requestTimestamps[requestId] = DateTime.now().millisecondsSinceEpoch;
      notifyListeners();
      return true;
    } else {
      // Update the timestamp for the existing request
      requestTimestamps[requestId] = DateTime.now().millisecondsSinceEpoch;
      return false;
    }
  }

  /// Requests that were waiting when the host closed the lobby banner. Only
  /// someone new brings it back.
  final Set<String> _dismissedLobbyRequests = {};

  /// Whether someone arrived since the host last closed the lobby banner. The
  /// banner then lists everyone waiting, not just the newcomer, so it always
  /// agrees with the lobby count.
  bool get hasNewLobbyRequest => _lobbyRequestList
      .any((r) => !_dismissedLobbyRequests.contains(r.requestId));

  void dismissLobbyBanner() {
    _dismissedLobbyRequests
        .addAll(_lobbyRequestList.map((r) => r.requestId ?? ""));
    notifyListeners();
  }

  /// Drops a request that was admitted or denied, here or by another host
  /// (`lobby_leave`).
  void removeLobbyRequest(String? requestId) {
    if (requestId == null) return;
    requestTimestamps.remove(requestId);
    _previousLobbyRequestList.remove(requestId);
    _dismissedLobbyRequests.remove(requestId);
    final before = _lobbyRequestList.length;
    _lobbyRequestList.removeWhere((data) => data.requestId == requestId);
    if (_lobbyRequestList.length != before) notifyListeners();
  }

  void _clearLobbyRequests() {
    requestTimestamps.clear();
    _previousLobbyRequestList.clear();
    _dismissedLobbyRequests.clear();
    _lobbyRequestList.clear();
    notifyListeners();
  }

  void startLobbyCheck() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 2), (timer) {
      final currentTime = DateTime.now().millisecondsSinceEpoch;

      // Drop requests with no heartbeat for 15 s, the same cut-off as web.
      // Pending requests repeat their `lobby` message on every 5 s poll.
      List<String> toRemove = [];
      requestTimestamps.forEach((requestId, timestamp) {
        if (currentTime - timestamp > 15000) {
          toRemove.add(requestId);
        }
      });

      for (final requestId in toRemove) {
        requestTimestamps.remove(requestId);
        _previousLobbyRequestList.remove(requestId);
        _dismissedLobbyRequests.remove(requestId);
        _lobbyRequestList.removeWhere((data) => data.requestId == requestId);
      }

      startReactionCheck();

      if (toRemove.isNotEmpty) {
        notifyListeners();
      }
    });
  }

  void stopLobbyCheck() {
    _timer?.cancel();
  }

  final _roomEventController = StreamController<RTCEvents>();

  // Stream to expose the events
  Stream<RTCEvents> get roomEvents => _roomEventController.stream;

  final _publicChatEventController = StreamController<RTCEvents>.broadcast();
  final _privateChatEventController = StreamController<RTCEvents>.broadcast();

  final _uploadAttachmentController = StreamController<RTCEvents>.broadcast();

  final _mainChatController = StreamController<RTCEvents>.broadcast();

  // Expose streams
  Stream<RTCEvents> get publicChatEvents => _publicChatEventController.stream;

  Stream<RTCEvents> get privateChatEvents => _privateChatEventController.stream;

  Stream<RTCEvents> get uploadAttachmentController =>
      _uploadAttachmentController.stream;

  Stream<RTCEvents> get mainChatController => _mainChatController.stream;

  // Send events
  void sendPublicChatEvent(RTCEvents event) {
    if (_publicChatEventController.isClosed) return;
    _publicChatEventController.sink.add(event);
  }

  void sendPrivateChatEvent(RTCEvents event) {
    if (_privateChatEventController.isClosed) return;
    _privateChatEventController.sink.add(event);
  }

  void sendUploadAttachmentEvent(RTCEvents event) {
    if (_uploadAttachmentController.isClosed) return;
    _uploadAttachmentController.sink.add(event);
  }

  void sendMainChatControllerEvent(RTCEvents event) {
    if (_mainChatController.isClosed) return;
    _mainChatController.sink.add(event);
  }

  // Cancel chat event streams
  void cancelPublicChatEvents() {
    _publicChatEventController.close();
  }

  void cancelPrivateChatEvents() {
    _privateChatEventController.close();
  }

  void cancelUploadAttachmentEvent() {
    _uploadAttachmentController.close();
  }

  void cancelMainChatControllerEvent() {
    _mainChatController.close();
  }

  void cancelRoomEvents() {
    _roomEventController.close();
  }

  // Function to emit events
  void sendEvent(RTCEvents event) {
    _roomEventController.sink.add(event);
  }

  // Function to show a snackbar message
  void sendMessageToUI(String? message) {
    sendEvent(ShowSnackBar(message ?? ""));
  }

  final List<EmojiMessage> _emojiQueue = [];

  void addEmoji(EmojiMessage emoji) {
    _emojiQueue.add(emoji);
    if (emojiQueue.length > 6) {
      emojiQueue.removeAt(0);
    }
    notifyListeners(); // Notify listeners to update the UI
  }

  void removeEmojiAt(int position) {
    _emojiQueue.removeAt(position);
    notifyListeners();
  }

  List<EmojiMessage> get emojiQueue => _emojiQueue;

  void startReactionCheck() {
    final currentTime = DateTime.now().millisecondsSinceEpoch;
    // Remove emojis older than 3 seconds
    _emojiQueue.removeWhere(
      (emoji) => currentTime - int.parse(emoji.timestamp) > 3000,
    );
    notifyListeners();
    sendEvent(UpdateView());
  }

  var _privateChatIdentity = "";

  void setPrivateChatIdentity(String identity) {
    _privateChatIdentity = identity;
    notifyListeners();
    sendPrivateChatEvent(UpdateView());
  }

  String getPrivateChatIdentity() {
    return _privateChatIdentity;
  }

  var _privateChatUserName = "";

  void setPrivateChatUserName(String name) {
    _privateChatUserName = name;
    notifyListeners();
    sendPrivateChatEvent(UpdateView());
  }

  String getPrivateChatUserName() {
    return _privateChatUserName;
  }

  BuildContext? context;

  void uploadAttachment(File file, Function? onUploadSuccess) {
    networkRequestHandler(
        apiCall: () =>
            apiClient.uploadFile(file, onSendProgress: (sent, total) {
              publicMessageProgress = sent / total;
              sendUploadAttachmentEvent(ShowProgress(publicMessageProgress));
            }),
        onSuccess: (data) {
          if (onUploadSuccess != null) {
            onUploadSuccess();
          }
          resetProgress();
          sendPublicMessage(data?.url ?? "");
        });
  }

  void uploadPrivateAttachment(
      String identity, String name, File file, Function? onUploadSuccess) {
    networkRequestHandler(
        apiCall: () =>
            apiClient.uploadFile(file, onSendProgress: (sent, total) {
              privateMessageProgress = sent / total;
              sendUploadAttachmentEvent(ShowProgress(privateMessageProgress));
            }),
        onSuccess: (data) {
          if (onUploadSuccess != null) {
            onUploadSuccess();
          }
          resetProgress();
          sendPrivateMessage(identity, name, data?.url ?? "");
        });
  }

  double _publicMessageProgress = -1;
  double _privateMessageProgress = -1;

  // Getter for public message upload progress
  double get publicMessageProgress => _publicMessageProgress;

  // Setter for public message upload progress
  set publicMessageProgress(double progress) {
    _publicMessageProgress = progress;
    notifyListeners(); // Notify UI updates
  }

  // Getter for private message upload progress
  double get privateMessageProgress => _privateMessageProgress;

  // Setter for private message upload progress
  set privateMessageProgress(double progress) {
    _privateMessageProgress = progress;
    notifyListeners(); // Notify UI updates
  }

  // Reset progress for both messages
  void resetProgress() {
    _publicMessageProgress = -1;
    _privateMessageProgress = -1;
    notifyListeners();
  }

  //================Transcription=============

  TranscriptionModel? particalTranscription;
  List<TranscriptionModel> _transcriptionList = [];

  // Getter
  List<TranscriptionModel> get transcriptionList => _transcriptionList;

  // Setter
  set transcriptionList(List<TranscriptionModel> value) {
    _transcriptionList = value;
    notifyListeners();
  }

  void addTranscription(TranscriptionModel value) {
    _transcriptionList.add(value);
    notifyListeners();
  }

  bool _isTranscriptionLanguageSelected = false;

  set isTranscriptionLanguageSelected(bool isSelected) {
    _isTranscriptionLanguageSelected = isSelected;
    notifyListeners();
  }

  bool get isTranscriptionLanguageSelected => _isTranscriptionLanguageSelected;

  List<LanguageModel> _languages = [];

  // Getter
  List<LanguageModel> get languages => _languages;

  // Setter
  set languages(List<LanguageModel> value) {
    _languages = value;
    notifyListeners();
  }

  Future<List<LanguageModel>> fetchLanguages() async {
    // 1. Load the JSON string from the assets folder
    const String response = languageJsonString;

    // 2. Check for loading errors (optional, but good practice)
    if (response.isEmpty) {
      throw Exception('Error loading JSON file');
    }

    // 3. Decode the JSON string into a Dart object
    final data = await json.decode(response) as List<
        dynamic>; // Cast to List<dynamic> to avoid potential type errors

    // 4. Convert each JSON object to a LanguageModel instance
    return data.map((item) => LanguageModel.fromJson(item)).toList();
  }

  void startTranscriptionAgent(LanguageModel selectedLanguage) {
    var body = {
      "meeting_uid": meetingDetails.meetingUid,
      "agent_id": Constant.liveCaptionAgentId,
      "agent_name": Constant.liveCaptionAgentName,
      "metadata": {
        "language": selectedLanguage.code,
      }
    };
    networkRequestHandler(
        apiCall: () => apiClient.dispatchAgent(meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {},
        onError: (message) => sendMessageToUI(message));
  }

  void stopTranscription() {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
    };
    networkRequestHandler(
        apiCall: () => apiClient.stopTranscription(meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {
          resetTranscriptionLanguage();
          sendAction(ActionModel(action: MeetingActions.stopLiveCaption));
        },
        onError: (message) => sendMessageToUI(message));
  }

  // True for the participant who called setTranscriptionLanguage (the session
  // starter). Their source language is permanently locked this session.
  bool _isTranscriptionStarter = false;
  bool get isTranscriptionStarter => _isTranscriptionStarter;

  // True once a non-starter has consumed their one-time source-language change
  // via updateParticipantLanguage. Locked after that until transcription resets.
  bool _hasUsedParticipantLanguage = false;
  bool get hasUsedParticipantLanguage => _hasUsedParticipantLanguage;

  bool _isTranslationActive = false;
  bool get isTranslationActive => _isTranslationActive;
  set isTranslationActive(bool value) {
    _isTranslationActive = value;
    notifyListeners();
  }

  void setTranscriptionLanguage(
      LanguageModel selectedLanguage, Function transcriptionEnabled) {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "transcription_enable": true,
      "transcription_lang_iso": selectedLanguage.code,
      "transcription_lang_title": selectedLanguage.code
    };
    networkRequestHandler(
        apiCall: () => apiClient.setTranscriptionLanguage(
            meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {
          _isTranscriptionStarter = true;
          isTranscriptionLanguageSelected = true;
          var transcriptionData = TranscriptionActionModel(
              showIcon: true,
              isLanguageSelected: true,
              langCode: selectedLanguage.code,
              sourceLang: selectedLanguage.code);
          saveTranscriptionLanguage(transcriptionData);
          sendAction(ActionModel(
              action: MeetingActions.showLiveCaption,
              liveCaptionsData: transcriptionData));
          transcriptionEnabled.call();
        },
        onError: (message) => sendMessageToUI(message));
  }

  void updateParticipantLanguage(LanguageModel transcriptionLanguage) {
    // Lock immediately (optimistic) so the UI reflects the one-time limit
    // regardless of whether the API succeeds or fails.
    _hasUsedParticipantLanguage = true;
    notifyListeners();

    final body = {
      "meeting_uid": meetingDetails.meetingUid,
      "language_code": transcriptionLanguage.code,
    };
    networkRequestHandler(
        apiCall: () => apiClient.updateTranscriptionLanguage(meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {
          transcriptionLanguageData = TranscriptionActionModel(
            showIcon: _transcriptionLanguageData?.showIcon ?? true,
            isLanguageSelected: true,
            langCode: transcriptionLanguage.code,
            sourceLang: transcriptionLanguage.code,
          );
        }
    );
  }

  void startTranscription() {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
    };
    networkRequestHandler(apiCall: () => apiClient.startTranscription(selfIdentity, body));
  }

  TranscriptionActionModel? _transcriptionLanguageData;

  TranscriptionActionModel? get transcriptionLanguageData =>
      _transcriptionLanguageData;

  // Setter method to set the value of _transcriptionLanguageData
  set transcriptionLanguageData(TranscriptionActionModel? value) {
    if (value != null) {
      value.sourceLang ??= value.langCode;
    }
    _transcriptionLanguageData = value;
    notifyListeners();
  }

  void saveTranscriptionLanguage(TranscriptionActionModel? liveCaptionsData) {
    if (liveCaptionsData == null) return;
    isTranscriptionLanguageSelected =
        liveCaptionsData.isLanguageSelected ?? false;
    transcriptionLanguageData = liveCaptionsData;
  }

  void resetTranscriptionLanguage() {
    isTranscriptionLanguageSelected = false;
    transcriptionLanguageData = null;
    translationLanguage = null;
    _isTranscriptionStarter = false;
    _hasUsedParticipantLanguage = false;
    _isTranslationActive = false;
  }

  @Deprecated(
    'Use handleCaptionTranscription instead. '
        'This method is scheduled for removal and should not be used.',
  )
  void collectTranscriptionData(RemoteActivityData remoteData) {
    // Check if the incoming data is a final transcription
    if (remoteData.finalTranscription?.isNotEmpty == true) {
      // If there's an existing partial transcription, finalize it
      if (particalTranscription != null) {
        particalTranscription = particalTranscription!.copyWith(
            name: getParticipantNameByIdentity(remoteData.participantIdentity),
            transcription: Utils.decodeUnicode(remoteData.finalTranscription),
            isFinal: true,
            sourceLang: transcriptionLanguageData?.sourceLang,
            targetLang: translationLanguage?.code ??
                transcriptionLanguageData?.sourceLang);

        // Replace the existing transcription in the list with the finalized one
        _updateTranscriptionInList(particalTranscription!);

        // Trigger translation if enabled and source/target languages differ
        if (_isTranslationActive &&
            particalTranscription?.sourceLang !=
                particalTranscription?.targetLang) {
          translateText(particalTranscription!);
        }
      } else {
        // Create and add a new finalized transcription
        final newTranscription = TranscriptionModel(
          id: const Uuid().v4(),
          name: getParticipantNameByIdentity(remoteData.participantIdentity),
          transcription: Utils.decodeUnicode(remoteData.finalTranscription),
          timestamp: Utils.formatTimestampToTime(
              DateTime.now().millisecondsSinceEpoch),
          isFinal: true,
          sourceLang: transcriptionLanguageData?.sourceLang ?? "",
          targetLang: translationLanguage?.code ??
              (transcriptionLanguageData?.sourceLang ?? ""),
        );
        addTranscription(newTranscription);

        // Trigger translation if enabled and source/target languages differ
        if (_isTranslationActive &&
            newTranscription.sourceLang != newTranscription.targetLang) {
          translateText(newTranscription);
        }
      }

      // Reset the partial transcription
      particalTranscription = null;
    } else if (remoteData.partialTranscription?.isNotEmpty == true) {
      // Handle partial transcription updates
      if (particalTranscription != null) {
        // Update the existing partial transcription
        particalTranscription = particalTranscription!.copyWith(
            name: getParticipantNameByIdentity(remoteData.participantIdentity),
            transcription: remoteData.partialTranscription ?? "",
            isFinal: false,
            sourceLang: transcriptionLanguageData?.sourceLang,
            targetLang: translationLanguage?.code ??
                transcriptionLanguageData?.sourceLang);

        // Update the transcription in the list
        _updateTranscriptionInList(particalTranscription!);
      } else {
        // Create and add a new partial transcription
        particalTranscription = TranscriptionModel(
          id: const Uuid().v4(),
          name: getParticipantNameByIdentity(remoteData.participantIdentity),
          transcription: remoteData.partialTranscription ?? "",
          timestamp: Utils.formatTimestampToTime(
              DateTime.now().millisecondsSinceEpoch),
          isFinal: false,
          sourceLang: transcriptionLanguageData?.sourceLang ?? "",
          targetLang: translationLanguage?.code ??
              (transcriptionLanguageData?.sourceLang ?? ""),
        );
        addTranscription(particalTranscription!);
      }
    }
  }

  void _updateTranscriptionInList(TranscriptionModel updatedModel) {
    final index = _transcriptionList.indexWhere((t) => t.id == updatedModel.id);
    if (index != -1) {
      _transcriptionList[index] = updatedModel;
    } else {
      _transcriptionList
          .add(updatedModel); // Add if it doesn't exist (fallback)
    }
    notifyListeners();
  }

  final Map<String, String> _identityToNameMap = {};

  void updateIdentityToNameMap() {
    _identityToNameMap.clear();
    for (final track in _participantTracks) {
      final identity = track.participant.identity;
      final name = track.participant.name;
      _identityToNameMap[identity] = name;
    }
  }

  String getParticipantNameByIdentity(String? identity) {
    if (identity == null) return "Unknown";
    return _identityToNameMap[identity] ?? "Unknown";
  }

  String? getParticipantNameOrNull(String? identity) {
    if (identity == null) return null;
    return _identityToNameMap[identity];
  }

  var _isRequestedForTranscription = false;

  void requestForTranscriptionState() {
    if (_isRequestedForTranscription) return;
    _isRequestedForTranscription = true;
    if (meetingDetails.meetingBasicDetails?.transcriptionDetail != null) {
      if (meetingDetails
              .meetingBasicDetails?.transcriptionDetail?.transcriptionEnable ==
          true) {
        var data = meetingDetails.meetingBasicDetails?.transcriptionDetail;
        isTranscriptionLanguageSelected = true;
        transcriptionLanguageData = TranscriptionActionModel(
            showIcon: data?.transcriptionEnable,
            isLanguageSelected: data?.transcriptionEnable,
            langCode: data?.transcriptionLangIso,
            sourceLang: data?.transcriptionLangIso);
        return;
      }
    }
    // Skip the first participant (alias "you") and check the others
    for (int i = 1; i < _participantTracks.length; i++) {
      var participantTrack = _participantTracks[i];
      var participant = participantTrack.participant;
      if (!Utils.isHost(participant.metadata) &&
          !Utils.isCoHost(participant.metadata)) {
        // Send the action with the participant's ID (assuming `identity` is the ID)
        sendPrivateAction(
          ActionModel(action: MeetingActions.requestLiveCaptionDrawerState),
          participant.identity, // Using participant's identity (ID)
        );
        break; // Exit after sending the action to the first valid participant
      }
    }
  }

  void checkTranscriptionStateAndReturn(RemoteActivityData remoteData) {
    if (_transcriptionLanguageData != null) {
      if (_transcriptionLanguageData?.isLanguageSelected == true) {
        sendPrivateAction(
            ActionModel(
                action: MeetingActions.showLiveCaption,
                liveCaptionsData: TranscriptionActionModel(
                    showIcon: true,
                    isLanguageSelected: true,
                    langCode: _transcriptionLanguageData?.langCode,
                    sourceLang: _transcriptionLanguageData?.sourceLang)),
            remoteData.participantIdentity);
      }
    }
  }

  LanguageModel? _translationLanguage;

  LanguageModel? get translationLanguage => _translationLanguage;

  set translationLanguage(LanguageModel? language) {
    _translationLanguage = language;
    notifyListeners();
  }

  void translateText(TranscriptionModel transcriptionData,
      {Function? callBack}) {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "source_language": transcriptionData.sourceLang,
      "target_language": translationLanguage?.code,
      "text": transcriptionData.transcription,
    };
    networkRequestHandler(
        apiCall: () => apiClient.translateText(selfIdentity, body),
        onSuccess: (data) {
          _updateTranscriptionInList(transcriptionData.copyWith(
            translatedTranscription: data?.translatedText,
            targetLang: translationLanguage?.code,
          ));
          callBack?.call();
        },
        onError: (message) {
          callBack?.call();
          sendMessageToUI(message);
        });
  }

  /// Whether this device asked the backend to end the meeting, so the
  /// ROOM_DELETED that follows isn't announced as somebody else's doing.
  bool endedMeetingForAll = false;

  /// Ends the meeting for everyone.
  ///
  /// [onFailed], when given, receives the backend's message instead of it
  /// being shown as a room notice, for callers with somewhere of their own to
  /// show it.
  void endMeetingForAll({ValueChanged<String>? onFailed}) {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
    };
    // Set before the call: the room can close under us before it returns.
    endedMeetingForAll = true;
    networkRequestHandler(
      apiCall: () => apiClient.endMeeting(selfIdentity, body),
      onSuccess: (_) => sendEvent(EndMeeting(reason: "roomDeleted")),
      onError: (message) {
        endedMeetingForAll = false;
        if (onFailed != null) {
          onFailed(message);
        } else {
          sendMessageToUI(message);
        }
      },
    );
  }

  //===============================[Inactive meeting prompt]===============================

  /// Leave empty calls, set by the meeting screen once it is up. Null until
  /// then; see [AutoLeaveController.isRegistered] for whether the server runs
  /// it here.
  AutoLeaveController? autoLeave;

  /// Whether the meeting's settings show the "Leave empty calls" switch.
  bool get showsAutoLeaveSetting => autoLeave?.isRegistered == true;

  /// Whether the "Still there?" prompt is on for this meeting
  /// (`meeting_config.inactive_prompt_enabled`, decided by the backend).
  bool isInactivePromptEnabled() =>
      meetingDetails.meetingBasicDetails?.meetingConfig?.inactivePromptEnabled ==
      1;

  /// Idle time before the prompt: `meeting_config.inactive_timeout_minutes`,
  /// [Constant.inactiveTimeoutDefaultMinutes] when missing or not positive, and
  /// never under a minute. Fractions are kept, matching web (`0.5` -> 1 min).
  Duration inactiveTimeout() {
    final minutes =
        meetingDetails.meetingBasicDetails?.meetingConfig?.inactiveTimeoutMinutes;
    final effective = minutes == null || minutes <= 0
        ? Constant.inactiveTimeoutDefaultMinutes
        : math.max(1, minutes);
    return Duration(milliseconds: (effective * 60000).round());
  }

  void updateParticipantName({String? participant, required String newName}) {
    if (participant == null) return;
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "participant_identity": participant,
      "new_name": newName,
    };
    networkRequestHandler(
        apiCall: () => apiClient.updateParticipantName(selfIdentity, body),
        onError: (message) => sendMessageToUI(message));
  }

  void configAutoRecording() {
    if (isHost() || isCoHost()) {
      if (meetingDetails.features?.isRecordingAllowed() != true) return;
      if (meetingDetails.meetingBasicDetails?.meetingConfig != null) {
        var meetingConfig = meetingDetails.meetingBasicDetails?.meetingConfig!;
        if (meetingConfig?.recordingForceStopped != 1 &&
            meetingConfig?.autoStartRecording == 1) {
          if (!isRecording) {
            startRecording(isNeedToShowError: false);
          }
        }
      }
    }
  }

  /// Adds [Constant.meetingExtendTime] minutes to the meeting, once.
  ///
  /// [onExtended] runs only after the backend accepts, so a rejected extend
  /// (already used, expired token) leaves this client on the same clock as
  /// everyone else instead of quietly running long. The backend owns the
  /// "can only be extended once" rule; its message is surfaced as-is — handed
  /// to [onFailed] when the caller has somewhere of its own to show it, or as a
  /// room notice otherwise.
  void meetingTimeExtend({
    VoidCallback? onExtended,
    ValueChanged<String>? onFailed,
  }) {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "is_extend_time": true,
    };
    networkRequestHandler(
        apiCall: () => apiClient.meetingTimeExtend(
            meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (_) {
          sendAction(ActionModel(action: MeetingActions.extendMeetingEndTime));
          onExtended?.call();
        },
        onError: (message) {
          if (onFailed != null) {
            onFailed(message);
          } else {
            sendMessageToUI(message);
          }
        });
  }

  /// Whether this meeting can be extended past its scheduled end (a "SaaS"
  /// meeting, in web's terms).
  ///
  /// A property of the meeting, not of the local user: every client needs the
  /// same answer so they all run the same warning schedule. Which single
  /// participant is offered the extend prompt is decided separately, by
  /// [isMeetingExtendLeader].
  bool isAutoMeetingEndEnable() {
    return meetingDetails.meetingBasicDetails?.meetingConfig?.autoMeetingEnd ==
        1;
  }

  /// Whether the meeting is actually closed when its scheduled time runs out:
  /// extendable (SaaS) meetings and basic-plan meetings. Every other meeting
  /// stays open past its end, so it must not be shown a countdown to zero.
  bool meetingClosesAtScheduledEnd() {
    return isAutoMeetingEndEnable() ||
        meetingDetails.features?.isBasicPlan() == true;
  }

  /// Picks the one participant who gets the "extend meeting" prompt.
  ///
  /// Every client runs this against the same roster and reaches the same
  /// answer, so no signalling is needed to agree — and only one person can
  /// press Extend, so nobody double-extends or assumes someone else did it.
  ///
  ///   host present  -> the host
  ///   no host       -> the earliest-joined co-host
  ///
  /// If that co-host leaves, the next tick elects the next earliest one.
  ///
  /// Caveat, same as web: there is no backend record of *when* someone became
  /// a co-host, only their current role. A co-host who reconnects gets a fresh
  /// join time and can hand the prompt to someone else mid-meeting.
  bool isMeetingExtendLeader() {
    final local = room.localParticipant;
    if (local == null) return false;
    if (!isHost() && !isCoHost()) return false;

    final roster = <Participant>[local, ...room.remoteParticipants.values];
    // A host anywhere in the room outranks every co-host.
    final hosts = roster.where((p) => Utils.isHost(p.metadata)).toList();
    final candidates = hosts.isNotEmpty
        ? hosts
        : roster.where((p) => Utils.isCoHost(p.metadata)).toList();
    if (candidates.isEmpty) return false;

    candidates.sort((a, b) {
      final byJoin = a.joinedAt.compareTo(b.joinedAt);
      // joinedAt has second granularity, so two moderators admitted together
      // can tie; identity breaks it the same way on every client.
      return byJoin != 0 ? byJoin : a.identity.compareTo(b.identity);
    });
    return candidates.first.identity == local.identity;
  }

  //===============================[End Meeting Warning Sound]===============================

  // Defaults on so the warning is audible if the host-control fetch fails.
  bool _isNotificationSoundEnabled = true;

  /// Whether the end-of-meeting warning chime is switched on for this meeting.
  /// Read from `getHostControls()` on join, then kept live by
  /// [MeetingActions.notificationSoundSetting] broadcasts.
  bool get isNotificationSoundEnabled => _isNotificationSoundEnabled;

  set isNotificationSoundEnabled(bool value) {
    if (_isNotificationSoundEnabled == value) return;
    _isNotificationSoundEnabled = value;
    notifyListeners();
  }

  /// Only moderators hear the warning chime — participants get the on-screen
  /// message but no sound.
  bool shouldPlayMeetingEndSound() =>
      _isNotificationSoundEnabled && (isHost() || isCoHost());

  /// Persists the toggle, then tells the room so nobody is left acting on a
  /// value they read at join time.
  void updateNotificationSoundConsent(bool value) {
    final previous = _isNotificationSoundEnabled;
    isNotificationSoundEnabled = value;

    Map<String, dynamic> body = {
      "meeting_id": meetingDetails.meetingUid,
      "permission_granted": value,
    };

    networkRequestHandler(
      apiCall: () => apiClient.updateNotificationSoundConsent(
          meetingDetails.authorizationToken, selfIdentity, body),
      onSuccess: (_) {
        // The accepted value is the one we sent; the response body carries no
        // echo of it, so don't try to read one back.
        sendAction(ActionModel(
          action: MeetingActions.notificationSoundSetting,
          value: value,
        ));
      },
      onError: (message) {
        sendMessageToUI(message);
        isNotificationSoundEnabled = previous;
      },
    );
  }

  /// When the meeting really ends, extension included, as a UTC ISO string.
  ///
  /// Neither backend field works alone: `end_date` is honest UTC but ignores
  /// extensions, while `auto_meeting_end_schedule` includes them but is local
  /// wall-clock time mislabelled with a `Z`. [MeetingEndTime] reconciles the
  /// two.
  String? getMeetingEndDate() {
    return MeetingEndTime.from(meetingDetails.meetingBasicDetails)
        .end
        ?.toIso8601String();
  }

  /// Whether the meeting was extended before this client joined, so a rejoin
  /// doesn't offer an extension the backend has already used up.
  bool isMeetingAlreadyExtended() {
    return MeetingEndTime.from(meetingDetails.meetingBasicDetails).isExtended;
  }

  /// Re-reads the end time once the room is up, as web does.
  ///
  /// The details in hand were fetched before pre-join, so an extension made
  /// while this client sat there would otherwise be missed: it would count down
  /// to the old end and offer an extension that is already used up. Only ever
  /// moves the end out. [onDone] runs whether or not the fetch succeeds.
  void syncMeetingEndTime({required VoidCallback onDone}) {
    final secret = meetingDetails.secretKey;
    final config = meetingDetails.meetingBasicDetails?.meetingConfig;
    if (!isAutoMeetingEndEnable() || secret == null || config == null) {
      onDone();
      return;
    }
    final current = MeetingEndTime.from(meetingDetails.meetingBasicDetails).end;
    networkRequestHandler(
      apiCall: () =>
          apiClient.getMeetingDetails(meetingDetails.meetingUid, secret),
      onSuccess: (fresh) {
        final freshConfig = fresh?.meetingConfig;
        final freshEnd = MeetingEndTime.from(fresh).end;
        if (freshConfig != null &&
            freshEnd != null &&
            (current == null || freshEnd.isAfter(current))) {
          config.autoMeetingEndSchedule = freshConfig.autoMeetingEndSchedule;
          config.autoMeetingEndScheduleTimezoneFormated =
              freshConfig.autoMeetingEndScheduleTimezoneFormated;
        }
        onDone();
      },
      onError: (_) => onDone(),
    );
  }

  //===============================[Whiteboard]===============================

  /// The meeting's whiteboard, once one exists. It is created on first open
  /// and reused for every later open/close, same as web.
  int? _whiteboardId;

  bool _isWhiteboardOpen = false;

  bool get isWhiteboardOpen => _isWhiteboardOpen;

  bool _isWhiteboardActionInProgress = false;

  bool get isWhiteboardActionInProgress => _isWhiteboardActionInProgress;

  set isWhiteboardActionInProgress(bool value) {
    _isWhiteboardActionInProgress = value;
    notifyListeners();
  }

  bool _isWhiteboardCollabEnabled = false;

  bool get isWhiteboardCollabEnabled => _isWhiteboardCollabEnabled;

  set isWhiteboardCollabEnabled(bool value) {
    _isWhiteboardCollabEnabled = value;
    notifyListeners();
  }

  bool canManageWhiteboard() =>
      (isHost() || isCoHost()) &&
      meetingDetails.features?.isWhiteboardAllowed() == true;

  Future<void> getWhiteboardData() async {
    final whiteboard = await _fetchWhiteboard();
    if (whiteboard == null) return;
    setWhiteboardState(whiteboard.status == 'open', whiteboardId: whiteboard.id);
  }

  /// The meeting's whiteboard, or null when nobody has opened one yet.
  Future<WhiteboardData?> _fetchWhiteboard() {
    final completer = Completer<WhiteboardData?>();
    networkListRequestHandler(
      apiCall: () => apiClient.getWhiteBoardData(
          selfIdentity,
          meetingDetails.meetingBasicDetails?.meetingId.toString() ?? ""),
      onSuccess: (data) => completer.complete(data?.firstOrNull),
      onError: (_) => completer.complete(null),
    );
    return completer.future;
  }

  /// Applies an open/close, whoever made it (join-time fetch, a remote
  /// moderator, or us), and lets the room show or hide the board.
  void setWhiteboardState(bool open, {int? whiteboardId}) {
    if (whiteboardId != null) _whiteboardId = whiteboardId;
    _isWhiteboardOpen = open;
    notifyListeners();
    sendEvent(WhiteboardStatus(status: open));
  }

  /// Opens or closes the whiteboard for everyone, following web: create the
  /// board on first use, persist the new status, then broadcast it. Stops at
  /// the first failure so the room never disagrees with the backend, which
  /// late joiners read from.
  Future<void> toggleWhiteboard() async {
    if (_isWhiteboardActionInProgress) return;
    isWhiteboardActionInProgress = true;
    final open = !_isWhiteboardOpen;
    try {
      // Reuse the meeting's board if one exists (another moderator may have
      // created it since we joined); only create one for the first open.
      final id = _whiteboardId ??
          (await _fetchWhiteboard())?.id ??
          await _createWhiteboard();
      if (id == null) return;
      if (!await _updateWhiteboardStatus(id, open)) return;
      await sendAction(ActionModel(
        action: MeetingActions.whiteboardState,
        value: open,
        whiteboardId: id,
      ));
      setWhiteboardState(open, whiteboardId: id);
      sendMessageToUI(open ? "Whiteboard opened" : "Whiteboard closed");
    } finally {
      isWhiteboardActionInProgress = false;
    }
  }

  Future<int?> _createWhiteboard() {
    final completer = Completer<int?>();
    networkRequestHandler(
      apiCall: () => apiClient.saveWhiteboard(
          meetingDetails.authorizationToken, selfIdentity, {
        "meeting_uid": meetingDetails.meetingUid,
        "whiteboard_json": [],
      }),
      onSuccess: (data) {
        final id = data is Map ? int.tryParse('${data['whiteboardId']}') : null;
        if (id == null) sendMessageToUI("Could not open the whiteboard.");
        completer.complete(id);
      },
      onError: (message) {
        sendMessageToUI(message);
        completer.complete(null);
      },
    );
    return completer.future;
  }

  Future<bool> _updateWhiteboardStatus(int whiteboardId, bool open) {
    final completer = Completer<bool>();
    networkRequestHandler(
      apiCall: () => apiClient.updateWhiteboardStatus(
          meetingDetails.authorizationToken, selfIdentity, {
        "whiteboard_id": whiteboardId,
        "status": open,
      }),
      onSuccess: (_) => completer.complete(true),
      onError: (message) {
        sendMessageToUI(message);
        completer.complete(false);
      },
    );
    return completer.future;
  }

  /// Lets every participant draw (on) or only moderators (off). Each
  /// whiteboard page re-checks its own permission when it hears the action.
  void updateWhiteboardCollabConsent(bool value) {
    final previous = _isWhiteboardCollabEnabled;
    isWhiteboardCollabEnabled = value;

    networkRequestHandler(
      apiCall: () => apiClient.updateWhiteboardCollaborationConsent(
          meetingDetails.authorizationToken, selfIdentity, {
        "meeting_id": meetingDetails.meetingUid,
        "permission_granted": value,
      }),
      onSuccess: (_) {
        sendAction(ActionModel(
          action: MeetingActions.allowLiveCollabWhiteboard,
          value: value,
        ));
      },
      onError: (message) {
        sendMessageToUI(message);
        isWhiteboardCollabEnabled = previous;
      },
    );
  }

  List<ParticipantAttendanceData> _pendingParticipantList = [];

  // Getter
  List<ParticipantAttendanceData> get pendingParticipantList =>
      _pendingParticipantList;

  // Setter
  set pendingParticipantList(List<ParticipantAttendanceData> newList) {
    _pendingParticipantList = newList;
    notifyListeners();
  }

  Timer? _attendanceDebounceTimer;

  void getAttendanceListForParticipant() {
    if (!isHost() && !isCoHost()) {
      return;
    }
    // Cancel any existing timer
    _attendanceDebounceTimer?.cancel();

    // Start a new debounce timer
    _attendanceDebounceTimer = Timer(const Duration(seconds: 1), () {
      networkListRequestHandler(
          apiCall: () => apiClient
              .getAttendanceListForParticipant(selfIdentity, meetingDetails.meetingUid),
          onSuccess: (data) {
            collectInactiveParticipant(data);
          });
    });
  }

  void collectInactiveParticipant(List<ParticipantAttendanceData>? data) {
    List<ParticipantAttendanceData> tempList = [];
    if (data != null) {
      for (var participant in data) {
        if (participant.participantStatus?.toLowerCase() != 'joined') {
          tempList.add(participant);
        }
      }
    }
    pendingParticipantList = tempList;
  }

  //Invited Participants (email invite / reminder flow for standard-password meetings)

  bool get isInviteParticipantEnabled =>
      meetingDetails.meetingBasicDetails?.isStandardPassword == true;

  List<InvitedParticipant> _invitedParticipantList = [];

  /// Last list from the backend, kept so [refreshInvitedParticipantFilter]
  /// can re-filter it as people come and go without another request.
  List<InvitedParticipant> _rawInvitedParticipants = [];

  List<InvitedParticipant> get invitedParticipantList =>
      _invitedParticipantList;

  /// Emails of everyone in the room, us included, lower-cased.
  ///
  /// The backend's "joined" flag lags (or never flips when a moderator
  /// rejoins without the password step), so anyone present is left out of
  /// Participants Not Joined regardless of what the backend says.
  Set<String> _presentEmails() {
    final emails = <String>{};
    void add(String? email) {
      final normalized = email?.trim().toLowerCase() ?? '';
      if (normalized.isNotEmpty) emails.add(normalized);
    }

    final local = room.localParticipant;
    if (local != null) add(Utils.extractParticipantEmail(local.metadata));
    add(sdkConfiguration?.userEmail);
    for (final participant in room.remoteParticipants.values) {
      add(Utils.extractParticipantEmail(participant.metadata));
    }
    return emails;
  }

  void _applyInvitedParticipants(List<InvitedParticipant> rawList) {
    _rawInvitedParticipants = rawList;
    final presentEmails = _presentEmails();
    final seenAttendees = <String>{};
    final tempList = <InvitedParticipant>[];
    for (var invitee in rawList) {
      final attendee = invitee.attendee;
      if (attendee == null || attendee.isEmpty) continue;
      if (invitee.participantStatus?.toLowerCase() == 'joined') continue;
      if (presentEmails.contains(attendee.trim().toLowerCase())) continue;
      if (!seenAttendees.add(attendee)) continue;
      tempList.add(invitee);
    }
    _invitedParticipantList = tempList;
    notifyListeners();
  }

  /// Re-filters the last fetched list against who is in the room now.
  void refreshInvitedParticipantFilter() =>
      _applyInvitedParticipants(_rawInvitedParticipants);

  String? _lastLocalRole;

  /// Called when our metadata changes. If our role changed (made or removed
  /// as co-host, or the role landed after we connected), moderators fetch the
  /// list and anyone else drops it.
  ///
  /// The first fetch runs as soon as the room opens, which can be before the
  /// role reaches our metadata, so a co-host saw no list until they rejoined.
  void onLocalMetadataChanged() {
    final role = Utils.getMetadataRole(room.localParticipant?.metadata);
    if (role == _lastLocalRole) return;
    _lastLocalRole = role;
    if (isHost() || isCoHost()) {
      fetchInvitedParticipants(silent: true);
    } else if (_rawInvitedParticipants.isNotEmpty ||
        _invitedParticipantList.isNotEmpty) {
      _rawInvitedParticipants = [];
      _invitedParticipantList = [];
      notifyListeners();
    }
  }

  void fetchInvitedParticipants({bool silent = false}) {
    if (!isHost() && !isCoHost()) return;
    if (!isInviteParticipantEnabled) return;
    networkRequestHandler(
      apiCall: () => apiClient.getInvitedParticipants(
          selfIdentity, meetingDetails.meetingUid),
      onSuccess: (data) =>
          _applyInvitedParticipants(data?.invitedParticipants ?? []),
      onError: silent ? null : (message) => sendMessageToUI(message),
    );
  }

  /// Whether this device reports invitees joining and leaving.
  ///
  /// The backend keeps an invitee "joined" until a client says otherwise, so
  /// one moderator reports for everyone: the host, or, with no host in the
  /// room, the co-host who joined first. Same rule as the web client, so the
  /// two don't race. [excludingIdentity] leaves out the participant whose
  /// change is being reported.
  bool _reportsInviteeStatus({String? excludingIdentity}) {
    final local = room.localParticipant;
    if (local == null) return false;
    if (isHost()) return true;
    if (!isCoHost()) return false;
    final present = <Participant>[local, ...room.remoteParticipants.values]
        .where((p) => p.identity != excludingIdentity)
        .toList();
    if (present.any((p) => Utils.isHost(p.metadata))) return false;
    final moderators = present
        .where((p) => p == local || Utils.isCoHost(p.metadata))
        .toList()
      ..sort((a, b) {
        final byJoin = a.joinedAt.compareTo(b.joinedAt);
        return byJoin != 0 ? byJoin : a.identity.compareTo(b.identity);
      });
    return moderators.first.identity == local.identity;
  }

  /// Tells the backend an invitee joined or left, then refreshes the
  /// Participants Not Joined list here and for the other moderators.
  ///
  /// Without the "left" report the backend kept a departed invitee as joined,
  /// so they never came back to the list; without the "joined" report a
  /// rejoin that skips password entry (e.g. as co-host) stayed "not joined".
  void reportInviteeJoinedStatus(Participant participant,
      {required bool joined}) {
    if (!isInviteParticipantEnabled) return;
    if (participant is LocalParticipant) return;
    if (!_reportsInviteeStatus(
        excludingIdentity: joined ? null : participant.identity)) {
      return;
    }
    final email = Utils.extractParticipantEmail(participant.metadata);
    if (email == null) return;
    networkRequestHandler(
      apiCall: () => apiClient.updateParticipantJoinedStatus({
        "meeting_uid": meetingDetails.meetingUid,
        "participant_email": email,
        "is_joined": joined,
      }),
      onSuccess: (_) {
        sendAction(
            ActionModel(action: MeetingActions.refreshInvitedParticipants));
        fetchInvitedParticipants(silent: true);
      },
    );
  }

  Future<bool> sendInviteEmails(List<String> emails) async {
    if (emails.isEmpty) return false;
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "participantsEmail": emails,
    };
    bool isSuccess = false;
    await networkRequestHandler(
      apiCall: () => apiClient.inviteParticipants(selfIdentity, body),
      onSuccess: (_) {
        isSuccess = true;
        sendMessageToUI("Invite sent");
        sendAction(ActionModel(action: MeetingActions.refreshInvitedParticipants));
        for (final delayMs in [500, 1500, 3000]) {
          Timer(Duration(milliseconds: delayMs),
              () => fetchInvitedParticipants(silent: true));
        }
      },
      onError: (message) => sendMessageToUI(message),
    );
    return isSuccess;
  }

  Future<bool> remindParticipant(String email) => sendInviteEmails([email]);

  Future<bool> remindAllParticipants({List<String>? emails}) {
    final targets = emails ??
        invitedParticipantList
            .map((invitee) => invitee.attendee)
            .whereType<String>()
            .toList();
    return sendInviteEmails(targets);
  }

  //Recording Consent Flow

  List<ConsentParticipant> _participantListForConsent = [];

  List<ConsentParticipant> get participantListForConsent =>
      _participantListForConsent;

  set participantListForConsent(List<ConsentParticipant> list) {
    _participantListForConsent = list;
    notifyListeners();
  }

  void updateRecordingConsentStatus(bool status,
      {bool needToUpdateLocally = false}) {
    var metadata = room.localParticipant?.metadata;
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "session_id": getSessionId(),
      "is_accepted": status,
      "attendance_id": Utils.getMetadataAttendanceId(metadata),
    };

    networkRequestHandler(
        apiCall: () => apiClient.updateRecordingConsent(selfIdentity, body),
        onSuccess: (data) {
          if (data?.canStartRecording == true) {
            startRecordingAfterConsent();
          }
          if (needToUpdateLocally) {
            locallyUpdateRecordingConsentStatus(status);
          }
          sendAction(ActionModel(
              action: MeetingActions.recordingConsentStatus,
              consent: status ? "accept" : "reject"));
        },
        onError: (message) {
          sendMessageToUI(message);
        });
  }

  /// Only a host or co-host may start a recording, so a participant whose
  /// consent completed the list asks the hosts and co-hosts to start it.
  void startRecordingAfterConsent() {
    if (isHost() || isCoHost()) {
      startRecording();
      return;
    }
    for (final participant in room.remoteParticipants.values) {
      if (Utils.isHost(participant.metadata) ||
          Utils.isCoHost(participant.metadata)) {
        sendPrivateAction(
            ActionModel(action: MeetingActions.requestStartRecording),
            participant.identity);
      }
    }
  }

  void handleStartRecordingRequest() {
    if (!isHost() && !isCoHost()) return;
    if (isRecording) return;
    startRecording();
  }

  void startRecordingConsentFlow() {
    if (isRecording) {
      stopRecording();
    } else {
      checkSessionStatus();
    }
  }

  var sessionId = "";

  String? getSessionId() {
    if (sessionId.isNotEmpty) {
      return sessionId;
    }

    final metadataSessionId =
        Utils.getMetadataSessionUid(room.localParticipant?.metadata);
    if (metadataSessionId != null && metadataSessionId != "null" && metadataSessionId.isNotEmpty) {
      return metadataSessionId;
    }

    return meetingDetails.meetingBasicDetails?.currentSessionUid;
  }

  Future<void> fetchAndStoreSessionUid() async {
    networkRequestHandler(
      apiCall: () => apiClient.getSessionDetails(selfIdentity, meetingDetails.meetingUid),
      onSuccess: (data) async {
        if (data?.id != null) {
          final sessionUid = data!.id.toString();
          StorageHelper().setSessionUid(sessionUid);
        }
      },
    );
  }

  void checkSessionStatus({bool asUser = false, Function? callBack}) {
    networkRequestHandler(
        apiCall: () => apiClient.getSessionDetails(selfIdentity, meetingDetails.meetingUid),
        onSuccess: (data) {
          if (data != null) {
            sessionId = data.id.toString();
            StorageHelper().setSessionUid(sessionId);
          }

          if (data?.recordingConsentActive == 1) {
            if (asUser) {
              // Fetch consent list before checking consent
              getParticipantConsentList(onLoaded: () {
                if (!hasAlreadyAcceptedConsent()) {
                  callBack?.call(); // Show dialog if not yet accepted
                }
              });
            } else {
              getParticipantConsentList();
            }
          } else {
            if (!asUser) {
              startRecordingConsent();
            }
          }
        },
        onError: (message) {
          sendMessageToUI(message);
        });
  }

  void startRecordingConsent() {
    var metadata = room.localParticipant?.metadata;
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "session_id": getSessionId(),
      "meeting_consent_start": true,
      "attendance_id": Utils.getMetadataAttendanceId(metadata),
    };
    networkRequestHandler(
        apiCall: () => apiClient.startRecordingConsent(selfIdentity, body),
        onSuccess: (_) {
          sendAction(ActionModel(
              action: MeetingActions.recordingConsentModal, value: true));
          getParticipantConsentList();
        },
        onError: (message) {
          sendMessageToUI(message);
        });
  }

  void getParticipantConsentList({VoidCallback? onLoaded}) {
    networkListRequestHandler(
        apiCall: () => apiClient.getParticipantConsentList(
            selfIdentity,
            meetingDetails.meetingUid, getSessionId() ?? ""),
        onSuccess: (data) {
          if (data != null) {
            // The server lists everyone who was in the session, including
            // people who have since left; only show who is here now.
            final present = {
              room.localParticipant?.identity,
              ...room.remoteParticipants.keys,
            };
            final localList = ConsentParticipant.fromRemoteList(data)
                .where((p) => present.contains(p.participantId))
                .toList();
            participantListForConsent = localList;

            if (onLoaded != null) {
              onLoaded.call(); // <-- Trigger callback after loading list
              return;
            }
            sendAction(ActionModel(
              action: MeetingActions.startedRecordingConsent,
              participants: localList,
            ));
          }
        });
  }

  void verifyRecordingConsent(RemoteActivityData remoteData) {
    if (!isHost() && !isCoHost()) return;

    if (participantListForConsent.isEmpty) {
      getParticipantConsentList();
      return;
    }

    int index = participantListForConsent.indexWhere(
      (participant) =>
          participant.participantId == remoteData.identity?.identity,
    );

    if (index != -1) {
      final existing = participantListForConsent[index];
      participantListForConsent[index] = ConsentParticipant(
        participantId: existing.participantId,
        participantName: existing.participantName,
        participantAvatar: existing.participantAvatar,
        consent: remoteData.consent,
      );
    }
    notifyListeners();
  }

  bool hasAlreadyAcceptedConsent() {
    final participant = room.localParticipant;
    final localId = participant?.identity;
    final existing = participantListForConsent.firstWhere(
      (p) => p.participantId == localId,
      orElse: () => ConsentParticipant(
        participantId: localId ?? '',
        participantName: participant?.name,
        participantAvatar: Utils.getInitials(participant?.name),
        consent: null,
      ),
    );

    return parseConsentStatus(existing.consent) == ConsentStatus.accept;
  }

  void resendRecordingConsent(String? identity) {
    sendPrivateAction(
        ActionModel(action: MeetingActions.recordingConsentModal, value: true),
        identity);
  }

  void addParticipantToConsentList(RemoteParticipant participant) {
    if ((!isHost() && !isCoHost()) &&
        !meetingDetails.features!.isRecordingConsentAllowed()) {
      return;
    }

    final participantId = participant.identity;

    // Check for duplicates
    final alreadyExists = participantListForConsent.any(
      (p) => p.participantId == participantId,
    );

    if (alreadyExists) return;

    // Add new participant to the list
    final newConsentParticipant =
        ConsentParticipant.fromRemoteParticipant(participant);

    participantListForConsent.add(newConsentParticipant);
    notifyListeners();
  }

  void removeParticipantFromConsentList(String participantId) {
    participantListForConsent.removeWhere(
      (participant) => participant.participantId == participantId,
    );
    notifyListeners();
  }

  void locallyUpdateRecordingConsentStatus(bool status) {
    final localId = room.localParticipant?.identity;

    final index = participantListForConsent.indexWhere(
      (p) => p.participantId == localId,
    );
    if (index != -1) {
      participantListForConsent[index] =
          participantListForConsent[index].copyWith(
        consent: status ? "accept" : "reject",
      );
      notifyListeners();
    }
  }

  Future<void> disposeScreenShare() async {
    if (room.localParticipant?.isScreenShareEnabled() == true) {
      final participant = room.localParticipant;
      await participant?.setScreenShareEnabled(false);
      if (lkPlatformIs(PlatformType.android)) {
        // Android specific
        try {
          await FlutterBackground.disableBackgroundExecution();
        } catch (error) {
          if (kDebugMode) {
            print('error disabling screen share: $error');
          }
        }
      }
    }
  }

  String? _pinnedParticipantId;

  String? get pinnedParticipantId => _pinnedParticipantId;

  set pinnedParticipantId(String? value) {
    _pinnedParticipantId = value;
    notifyListeners();
  }

  //===============================[Layout]===============================
  // Spotlight: while watching someone else's screen share, the share stays
  // full size with one floating card that follows whoever is talking. The
  // choice only changes this device and lasts for the rest of the meeting,
  // so it comes back by itself when the next share starts.

  bool _spotlightSelected = false;

  bool get spotlightSelected => _spotlightSelected;

  set spotlightSelected(bool value) {
    if (value == _spotlightSelected) return;
    _spotlightSelected = value;
    notifyListeners();
  }

  /// Someone other than us is sharing. Only one share runs at a time.
  bool get isWatchingRemoteShare => _participantTracks.any((t) =>
      t.type == ParticipantTrackType.kScreenShare &&
      t.participant is RemoteParticipant);

  /// Spotlight is offered while watching someone else's share, but not while
  /// the whiteboard is open, because the whiteboard then holds the stage.
  bool get canChooseSpotlight => isWatchingRemoteShare && !_isWhiteboardOpen;

  /// Spotlight is what the screen shows right now.
  bool get isSpotlightActive => _spotlightSelected && canChooseSpotlight;

  /// Corner the Spotlight card was last dragged to (0 top-left, 1 top-right,
  /// 2 bottom-left, 3 bottom-right), or null before the first drag. Kept for
  /// the meeting so the next share puts the card where the user left it.
  int? spotlightCorner;

  /// The Spotlight card is folded away to a small tab.
  bool spotlightCollapsed = false;

  // Grid: when nobody is sharing, everyone in equal tiles, a page at a time,
  // instead of one big speaker with a strip. Same lifetime as Spotlight:
  // this device only, for the rest of the meeting, and it comes back by
  // itself when a share or the whiteboard ends.

  bool _gridSelected = false;

  bool get gridSelected => _gridSelected;

  set gridSelected(bool value) {
    if (value == _gridSelected) return;
    _gridSelected = value;
    notifyListeners();
  }

  /// Anyone, us included, is sharing.
  bool get isAnyoneSharing => _participantTracks
      .any((t) => t.type == ParticipantTrackType.kScreenShare);

  /// Grid is offered when nothing else holds the stage: no share (same as
  /// web's phone layout, which greys out Standard during one) and no
  /// whiteboard.
  bool get canChooseGrid => !isAnyoneSharing && !_isWhiteboardOpen;

  /// Grid is what the screen shows right now.
  bool get isGridActive => _gridSelected && canChooseGrid;

  /// There is a layout choice to make right now.
  bool get canChooseLayout => canChooseSpotlight || canChooseGrid;

  //===============================[Pin Chat]===============================
  RemoteActivityData? _pinnedPublicChat;

  set pinnedPublicChat(RemoteActivityData? chat) {
    _pinnedPublicChat = chat;
    notifyListeners();
  }

  RemoteActivityData? get pinnedPublicChat => _pinnedPublicChat;

  set pinnedPrivateChat(RemoteActivityData? chat) {
    getPrivateMessage()[getPrivateChatIdentity()]?.pinnedChat = chat;
    notifyListeners();
  }

  RemoteActivityData? get pinnedPrivateChat =>
      getPrivateMessage()[getPrivateChatIdentity()]?.pinnedChat;

  void deleteMessage(String mode, String? id, String? identity) {
    final chatType = ChatTypeExtension.fromString(mode);
    switch (chatType) {
      case ChatType.public:
        _deletePublicMessage(id);
        break;

      case ChatType.private:
        _deletePrivateMessage(id, identity);
        break;
    }
  }

  void _deletePublicMessage(String? id) {
    if (id == null) return;

    final index = _messageList.indexWhere((message) => message.id == id);
    if (index != -1) {
      _messageList[index] = _messageList[index].copyWith(
        message: "[Message deleted]",
        isDeleted: true,
      );
      notifyListeners();
    }
  }

  void _deletePrivateMessage(String? id, String? identity) {
    if (id == null || identity == null) return;
    final privateChats = _privateChat[identity]?.chats;
    if (privateChats == null) return;
    final index = privateChats.indexWhere((message) => message.id == id);
    if (index != -1) {
      privateChats[index] = privateChats[index].copyWith(
        message: "[Message deleted]",
        isDeleted: true,
      );
      notifyListeners();
    }
  }

  void sendDeleteMessageAction(String mode, RemoteActivityData chat) {
    final chatType = ChatTypeExtension.fromString(mode);
    switch (chatType) {
      case ChatType.public:
        sendAction(ActionModel(
            action: MeetingActions.deleteMessage, id: chat.id, mode: mode));
        break;

      case ChatType.private:
        sendPrivateAction(
            ActionModel(
                action: MeetingActions.deleteMessage, id: chat.id, mode: mode),
            chat.userIdentity);
        break;
    }
  }

  //===============================[Reply Chat]===============================
  ReplyMessage? _publicReplyDraft;

  ReplyMessage? get publicReplyDraft => _publicReplyDraft;

  set publicReplyDraft(ReplyMessage? value) {
    _publicReplyDraft = value;
    notifyListeners();
  }

  set privateReplyDraft(ReplyMessage? replyChat) {
    getPrivateMessage()[getPrivateChatIdentity()]?.replyMessage = replyChat;
    notifyListeners();
  }

  ReplyMessage? get privateReplyDraft =>
      getPrivateMessage()[getPrivateChatIdentity()]?.replyMessage;

  //===============================[Reply Chat]===============================
  void editMessage(String mode, String? id, String? identity, String? message) {
    final chatType = ChatTypeExtension.fromString(mode);
    switch (chatType) {
      case ChatType.public:
        _editPublicMessage(id, message);
        break;

      case ChatType.private:
        _editPrivateMessage(id, identity, message);
        break;
    }
  }

  void _editPublicMessage(String? id, String? message) {
    if (id == null) return;

    final index = _messageList.indexWhere((message) => message.id == id);
    if (index != -1) {
      _messageList[index] = _messageList[index].copyWith(
        message: message,
        isEdited: true,
      );
      notifyListeners();
    }
  }

  void _editPrivateMessage(String? id, String? identity, String? message) {
    if (id == null || identity == null) return;
    final privateChats = _privateChat[identity]?.chats;
    if (privateChats == null) return;
    final index = privateChats.indexWhere((message) => message.id == id);
    if (index != -1) {
      privateChats[index] = privateChats[index].copyWith(
        message: message,
        isEdited: true,
      );
      notifyListeners();
    }
  }

  EditMessage? _publicEditDraft;

  EditMessage? get publicEditDraft => _publicEditDraft;

  set publicEditDraft(EditMessage? value) {
    _publicEditDraft = value;
    notifyListeners();
  }

  set privateEditDraft(EditMessage? editMessage) {
    getPrivateMessage()[getPrivateChatIdentity()]?.editMessage = editMessage;
    notifyListeners();
  }

  EditMessage? get privateEditDraft =>
      getPrivateMessage()[getPrivateChatIdentity()]?.editMessage;

  void editPublicMessage(String updatedMessage) {
    sendAction(ActionModel(
        action: MeetingActions.editMessage,
        id: _publicEditDraft?.id,
        message: updatedMessage,
        timestamp: DateTime.now().millisecondsSinceEpoch,
        mode: ChatType.public.name));

    editMessage(ChatType.public.name, _publicEditDraft?.id,
        room.localParticipant?.identity, updatedMessage);
  }

  void editPrivateMessage(String updatedMessage, String identity) {
    final draft = privateEditDraft;
    if (draft == null) return;

    sendPrivateAction(
      ActionModel(
        action: MeetingActions.editMessage,
        id: draft.id,
        message: updatedMessage,
        timestamp: DateTime.now().millisecondsSinceEpoch,
        mode: ChatType.private.name,
      ),
      identity,
    );

    editMessage(ChatType.private.name, draft.id, identity, updatedMessage);
  }

  //===============================[Chat Reaction]===============================
  void handleReaction(RemoteActivityData remoteData) {
    final chatType = ChatTypeExtension.fromString(remoteData.mode ?? "");
    final id = remoteData.messageId;
    final reaction = remoteData.reaction;
    final isRemoveReaction = remoteData.removeReaction;
    final senderIdentity = remoteData.identity?.identity; // who sent event

    switch (chatType) {
      case ChatType.public:
        _publicReaction(id, reaction, isRemoveReaction);
        break;

      case ChatType.private:
        _privateReaction(id, senderIdentity, reaction, isRemoveReaction);
        break;
    }
  }

  void _publicReaction(
    String? id,
    Reaction? reaction,
    bool isRemoveReaction,
  ) {
    if (id == null || reaction == null) return;

    final index = _messageList.indexWhere((message) => message.id == id);
    if (index == -1) return;

    final message = _messageList[index];

    // Copy existing reactions or use empty list if null
    final reactions = List<Reaction>.from(message.reactions ?? []);

    // Reactor = user who actually reacted (from reaction model)
    final reactorId = reaction.reactor;
    if (reactorId == null) return;

    // Check if this user already reacted
    final existingIndex = reactions.indexWhere((r) => r.reactor == reactorId);

    if (isRemoveReaction) {
      // 🔹 Remove reaction if user already reacted
      if (existingIndex != -1) {
        reactions.removeAt(existingIndex);
      }
    } else {
      if (existingIndex != -1) {
        // 🔹 Replace old reaction (update emoji)
        reactions[existingIndex] = reaction;
      } else {
        // 🔹 Add new reaction
        reactions.add(reaction);
      }
    }

    // Update message in list
    _messageList[index] = message.copyWith(reactions: reactions);

    notifyListeners();
  }

  void _privateReaction(
    String? id,
    String? identity,
    Reaction? reaction,
    bool isRemoveReaction,
  ) {
    if (id == null || identity == null || reaction == null) return;
    final privateChats = _privateChat[identity]?.chats;
    if (privateChats == null) return;

    final index = privateChats.indexWhere((message) => message.id == id);
    if (index == -1) return;

    final message = privateChats[index];

    // Copy existing reactions or use empty list if null
    final reactions = List<Reaction>.from(message.reactions ?? []);

    // Reactor = user who actually reacted (from reaction model)
    final reactorId = reaction.reactor;
    if (reactorId == null) return;

    // Check if this user already reacted
    final existingIndex = reactions.indexWhere((r) => r.reactor == reactorId);

    if (isRemoveReaction) {
      // 🔹 Remove reaction if user already reacted
      if (existingIndex != -1) {
        reactions.removeAt(existingIndex);
      }
    } else {
      if (existingIndex != -1) {
        // 🔹 Replace old reaction (update emoji)
        reactions[existingIndex] = reaction;
      } else {
        // 🔹 Add new reaction
        reactions.add(reaction);
      }
    }

    if (index != -1) {
      privateChats[index] = privateChats[index].copyWith(
        reactions: reactions
      );
      notifyListeners();
    }
  }

  bool shouldUpdateReaction(
      List<Reaction> reactions,
      String identity,
      String newEmoji,
      ) {
    if (identity == "" || newEmoji == "") return true;
    final existing = reactions.firstWhere(
          (r) => r.reactor == identity,
      orElse: () => Reaction(),
    );

    if (existing.reactor == null) {
      // User hasn't reacted yet → adding
      return true;
    }

    if (existing.emoji == newEmoji) {
      // Same emoji → removing
      return false;
    }

    // Different emoji → updating
    return true;
  }

  void addReaction(String chatType, String emoji, RemoteActivityData chat) {
    final mode = ChatTypeExtension.fromString(chatType);
    final localIdentity = room.localParticipant?.identity;
    final id = chat.id;
    final reaction = Reaction(
      emoji: emoji,
      reactor: localIdentity,
      name: room.localParticipant?.name,
    );

    final reactions = chat.reactions ?? [];
    final isRemoveReaction =
    !shouldUpdateReaction(reactions, localIdentity ?? "", emoji);

    // 🧠 Determine correct chat identity
    String? targetIdentity = chat.identity?.identity ?? _privateChatIdentity;

    final action = ActionModel(
      action: MeetingActions.addReaction,
      mode: chatType,
      messageId: id,
      reaction: reaction,
      removeReaction: isRemoveReaction,
    );

    switch (mode) {
      case ChatType.public:
        sendAction(action);
        _publicReaction(id, reaction, isRemoveReaction);
        break;

      case ChatType.private:
        sendPrivateAction(action, targetIdentity);
        _privateReaction(id, targetIdentity, reaction, isRemoveReaction);
        break;
    }
  }


  //===============================[ScreenShare Permission]===============================
  bool _isScreenShareEnable = true;

  bool get isScreenShareEnable => _isScreenShareEnable;

  set isScreenShareEnable(bool value) {
    _isScreenShareEnable = value;
    notifyListeners();
  }

  // Fetches all host control states in a single request.
  // Falls back to the individual deprecated methods if the unified endpoint is unavailable (pre-prod).
  void getHostControls() {
    networkRequestHandler(
      apiCall: () => apiClient.getHostControls(selfIdentity, meetingDetails.meetingUid),
      onSuccess: (data) {
        if (data == null) {
          _fallbackToIndividualHostControlAPIs();
          return;
        }
        isAnnotationEnabled = data.annotationAllowed;
        isAudioModeEnable = data.audioPermission;
        isAudioPermissionEnable = !data.audioPermission;
        isChatAttachmentDownloadEnable = data.chatAttachmentDownloadEnabled;
        isWhiteboardCollabEnabled = data.whiteboardCollaborationEnabled;
        isNotificationSoundEnabled = data.notificationSoundEnabled;
        isParticipantDrawerHidden = !data.participantDrawer;
        isScreenShareEnable = data.screenSharePermissionGranted;
        isVideoModeEnable = data.videoPermission;
        isVideoPermissionEnable = !data.videoPermission;
        isMicPermissionGranted =
            Utils.isMicEnabled(room.localParticipant?.attributes);
        isVideoPermissionGranted =
            Utils.isVideoEnabled(room.localParticipant?.attributes);
        _enforceHostMediaRestrictions();
        sendEvent(ShowWorkshopModeNotice());
        //if (data.isRecordingActive) setRecording(true); NOTE: Not Needed
      },
      onError: (_) => _fallbackToIndividualHostControlAPIs(),
    );
  }

  /// Mutes media the host has switched off for participants.
  ///
  /// The prejoin page publishes mic/camera as part of the connect, and a lobby
  /// participant can be admitted long after the host flipped webinar/workshop
  /// mode on, so the join-time host-control fetch has to *apply* the state and
  /// not merely render it — otherwise the participant keeps streaming media the
  /// meeting has disabled. Individual workshop-mode grants (participant
  /// attributes) and host/co-host still win.
  void _enforceHostMediaRestrictions() {
    if (isHost() || isCoHost()) return;
    final localParticipant = room.localParticipant;
    if (localParticipant == null) return;

    if (!isAudioPermissionEnable &&
        !isMicPermissionGranted &&
        localParticipant.isMicrophoneEnabled()) {
      disableAudio();
    }
    if (!isVideoPermissionEnable &&
        !isVideoPermissionGranted &&
        localParticipant.isCameraEnabled()) {
      disableVideo();
    }
  }

  // ignore: deprecated_member_use_from_same_package
  void _fallbackToIndividualHostControlAPIs() {
    // ignore: deprecated_member_use_from_same_package
    getAudioPermission();
    // ignore: deprecated_member_use_from_same_package
    getVideoPermission();
    // ignore: deprecated_member_use_from_same_package
    getParticipantDrawerConsent();
    // ignore: deprecated_member_use_from_same_package
    getScreenShareConsent();
    // ignore: deprecated_member_use_from_same_package
    getChatAttachmentConsent();
  }

  @Deprecated('Use getHostControls() instead.')
  void getScreenShareConsent() {
    networkRequestHandler(
        apiCall: ()=> apiClient.getScreenShareConsent(selfIdentity, meetingDetails.meetingUid),
        onSuccess: (data) {
          isScreenShareEnable = data?.screenShareConsent == true;
        },
        onError: (message) {
          sendMessageToUI(message);
          isScreenShareEnable = false;
        }
    );
  }

  void updateScreenShareConsent(bool value) {
    Map<String, dynamic> body = {
      "meeting_id": meetingDetails.meetingUid,
      "permission_granted": value,
    };

    networkRequestHandler(
      apiCall: ()=> apiClient.updateScreenShareConsent(meetingDetails.authorizationToken, selfIdentity, body),
      onSuccess: (data) {
        isScreenShareEnable = data?.screenShareConsent == true;
        sendAction(ActionModel(action: MeetingActions.allowScreenShareForAll, value: _isScreenShareEnable));
      },
      onError: (message) {
        sendMessageToUI(message);
        isScreenShareEnable = !isScreenShareEnable;
      }
    );
  }

  bool isScreenShareRequestAccepted = false;

  bool isScreenSharePermissionNeeded() {
    var localParticipant = room.localParticipant;
    if (Utils.isHost(localParticipant?.metadata) || Utils.isCoHost(localParticipant?.metadata)) return false;
    if (!_isScreenShareEnable) {
      if (isScreenShareRequestAccepted) return false;
      if(adminList.isEmpty) return true;
      sendPrivateAction(ActionModel(action: MeetingActions.requestScreenSharePermission, requestBy: localParticipant?.identity, requestByName: localParticipant?.name), adminList[0]?.identity);
      return true;
    }
    return false;
  }

  List<RemoteParticipant?> adminList = [];

  void updateAdminList(RemoteParticipant participant) {
    if (Utils.isHost(participant.metadata)) {
      // Always keep host at 0 index
      adminList.insert(0, participant);
    } else if (Utils.isCoHost(participant.metadata)) {
      // Add co-host normally
      adminList.add(participant);
    }
  }

  String? getAdminType() {
    if(adminList.isEmpty) return null;
    final metadata = adminList[0]?.metadata;
    if (Utils.isHost(metadata)) return "Host";
    if (Utils.isCoHost(metadata)) return "Co-Host";
    return null;
  }

  List<RemoteActivityData> _screenShareRequestList = [];

  List<RemoteActivityData> get screenShareRequestList =>
      _screenShareRequestList;

  set screenShareRequestList(List<RemoteActivityData> value) {
    _screenShareRequestList = value;
    notifyListeners();
  }


  void addScreenShareRequest(RemoteActivityData data) {
    // Check if the participant is already in the list
    final exists = _screenShareRequestList.any(
          (item) => item.identity == data.identity,
    );

    if (!exists) {
      _screenShareRequestList.add(data);
      notifyListeners();
    }
  }

  void removeScreenShareRequest(RemoteActivityData data) {
    _screenShareRequestList.removeWhere(
          (item) => item.identity == data.identity,
    );
    notifyListeners();
  }

  void clearScreenShareRequest(String identity) {
    _screenShareRequestList.removeWhere(
          (item) => item.identity?.identity == identity,
    );
    notifyListeners();
  }

  bool _isScreenShareDialogOpen = false;

  bool get isScreenShareDialogOpen => _isScreenShareDialogOpen;
  set isScreenShareDialogOpen(bool value) {
    _isScreenShareDialogOpen = value;
    notifyListeners();
  }

  int get screenShareRequestCount {
    final metadata = room.localParticipant?.metadata;
    if (!Utils.isHost(metadata) && !Utils.isCoHost(metadata)) return 0;
    if (_isScreenShareEnable) return 0;
    return screenShareRequestList.length;
  }

  void handleScreenShareRequest(bool allow, RemoteActivityData request) {
    sendPrivateAction(ActionModel(action: MeetingActions.requestScreenSharePermissionResponse, isScreenShareAllowed: allow), request.identity?.identity ?? "");
  }

  //===============================[Chat Attachment Permission]===============================
  bool _isChatAttachmentDownloadEnable = true;

  bool get isChatAttachmentDownloadEnable => _isChatAttachmentDownloadEnable;

  set isChatAttachmentDownloadEnable(bool value) {
    _isChatAttachmentDownloadEnable = value;
    notifyListeners();
  }

  @Deprecated('Use getHostControls() instead.')
  void getChatAttachmentConsent() {
    networkRequestHandler(
        apiCall: ()=> apiClient.getChatAttachmentConsent(selfIdentity, meetingDetails.meetingUid),
        onSuccess: (data) {
          isChatAttachmentDownloadEnable = data?.chatAttachmentDownloadConsent == true;
        },
        onError: (message) {
          sendMessageToUI(message);
          isChatAttachmentDownloadEnable = false;
        }
    );
  }

  void updateChatAttachmentConsent(bool value) {
    Map<String, dynamic> body = {
      "meeting_id": meetingDetails.meetingUid,
      "permission_granted": value,
    };

    networkRequestHandler(
        apiCall: ()=> apiClient.updateChatAttachmentConsent(meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {
          isChatAttachmentDownloadEnable = data?.chatAttachmentDownloadConsent == true;
          sendAction(ActionModel(action: MeetingActions.canDownloadChatAttachment, value: _isChatAttachmentDownloadEnable));
        },
        onError: (message) {
          sendMessageToUI(message);
          isChatAttachmentDownloadEnable = !isChatAttachmentDownloadEnable;
        }
    );
  }

  //===============================[Webinar Control]===============================

  /// Controls microphone permission state for the **local participant**.
  ///
  /// This is specifically used in **Workshop Mode**, where each participant's
  /// media permissions (mic/video) are managed independently rather than globally.
  ///
  /// Even if system-level permission is granted, this flag can be used to
  /// logically enable/disable mic access within the app UI or business logic.
  bool _isMicPermissionGranted = false;

  /// Returns whether the microphone is allowed for the **local participant**
  /// in Workshop Mode.
  bool get isMicPermissionGranted => _isMicPermissionGranted;

  /// Updates microphone permission state for the local participant
  /// and notifies listeners to refresh the UI accordingly.
  ///
  /// Note: This does not request OS-level permission. It only controls
  /// app-level behavior.
  set isMicPermissionGranted(bool value) {
    _isMicPermissionGranted = value;
    notifyListeners();
  }

  /// Controls camera permission state for the **local participant**.
  ///
  /// Used in **Workshop Mode** to handle participant-level video control.
  /// This allows enabling/disabling video independent of system permissions.
  bool _isVideoPermissionGranted = false;

  /// Returns whether the camera is allowed for the **local participant**
  /// in Workshop Mode.
  bool get isVideoPermissionGranted => _isVideoPermissionGranted;

  /// Updates camera permission state for the local participant
  /// and notifies listeners to update UI.
  ///
  /// Note: This is an app-level control, not a system permission request.
  set isVideoPermissionGranted(bool value) {
    _isVideoPermissionGranted = value;
    notifyListeners();
  }

  @Deprecated('Use getHostControls() instead.')
  void getAudioPermission() {
    networkRequestHandler(
        apiCall: ()=> apiClient.getAudioPermission(selfIdentity, meetingDetails.meetingUid),
        onSuccess: (data) {
          isAudioModeEnable = (data?.audioPermission == true);
          isAudioPermissionEnable = !(data?.audioPermission == true);
          isMicPermissionGranted = Utils.isMicEnabled(room.localParticipant?.attributes);
          _enforceHostMediaRestrictions();
          sendEvent(ShowWorkshopModeNotice());
        },
        onError: (message) {
          sendMessageToUI(message);
          isAudioModeEnable = false;
          isAudioPermissionEnable = false;
        }
    );
  }

  void updateAudioPermission(bool value) {
    Map<String, dynamic> body = {
      "meeting_id": meetingDetails.meetingUid,
      "permission_granted": value,
    };
    networkRequestHandler(
        apiCall: ()=> apiClient.updateAudioPermission(meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {
          isAudioModeEnable = (data?.audioPermission == true);
          isAudioPermissionEnable = !(data?.audioPermission == true);
          sendAction(ActionModel(action: MeetingActions.forceMuteAll, value: _isAudioModeEnable));
        },
        onError: (message) {
          sendMessageToUI(message);
          isAudioModeEnable = !isAudioModeEnable;
          isAudioPermissionEnable = !isAudioPermissionEnable;
        }
    );
  }

  @Deprecated('Use getHostControls() instead.')
  void getVideoPermission() {
    networkRequestHandler(
        apiCall: ()=> apiClient.getVideoPermission(selfIdentity, meetingDetails.meetingUid),
        onSuccess: (data) {
          isVideoModeEnable = (data?.videoPermission == true);
          isVideoPermissionEnable = !(data?.videoPermission == true);
          isVideoPermissionGranted = Utils.isVideoEnabled(room.localParticipant?.attributes);
          _enforceHostMediaRestrictions();
          sendEvent(ShowWorkshopModeNotice());
        },
        onError: (message) {
          sendMessageToUI(message);
          isVideoModeEnable = false;
          isVideoPermissionEnable = false;
        }
    );
  }

  void updateVideoPermission(bool value) {
    Map<String, dynamic> body = {
      "meeting_id": meetingDetails.meetingUid,
      "permission_granted": value,
    };
    networkRequestHandler(
        apiCall: ()=> apiClient.updateVideoPermission(meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {
          isVideoModeEnable = (data?.videoPermission == true);
          isVideoPermissionEnable = !(data?.videoPermission == true);
          sendAction(ActionModel(action: MeetingActions.forceVideoOffAll, value: _isVideoModeEnable));
        },
        onError: (message) {
          sendMessageToUI(message);
          isVideoModeEnable = !isVideoModeEnable;
          isVideoPermissionEnable = !isVideoPermissionEnable;
        }
    );
  }

  void updateAudioPermissionForParticipant(String participantIdentity, bool value) {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "participant_identity": participantIdentity,
      "is_mic_enabled": value,
    };

    networkRequestHandler(
        apiCall: ()=> apiClient.updateWorkshopMicPermission(meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {
          if (data == null) return;
          if (data.isUpdated == true) {
            final isAllow = data.audioPermission == true;
            sendPrivateAction(ActionModel(action: isAllow ? MeetingActions.allowMicPermission : MeetingActions.revokeMicPermission), participantIdentity);
          }
        },
        onError: (message) {
          sendMessageToUI(message);
        }
    );
  }

  void updateVideoPermissionForParticipant(String participantIdentity, bool value) {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "participant_identity": participantIdentity,
      "is_video_enabled": value,
    };

    networkRequestHandler(
        apiCall: ()=> apiClient.updateWorkshopVideoPermission(meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {
          if (data == null) return;
          if (data.isUpdated == true) {
            final isAllow = data.videoPermission == true;
            sendPrivateAction(ActionModel(action: isAllow ? MeetingActions.allowVideoPermission : MeetingActions.revokeVideoPermission), participantIdentity);
          }
        },
        onError: (message) {
          sendMessageToUI(message);
        }
    );
  }

  /// Participants currently in the raised-hand queue, resolved to live
  /// [Participant] objects. Stale queue entries (participant already gone)
  /// are dropped.
  List<Participant> get _raisedHandParticipants {
    final byIdentity = {
      for (final track in _participantTracks)
        track.participant.identity: track.participant
    };
    return _raisedHandQueue
        .map((raisedHand) => byIdentity[raisedHand.identity])
        .whereType<Participant>()
        .toList();
  }

  /// Raised hands whose workshop-mode media permission a moderator can
  /// change: hosts and co-hosts always have it, so they are left out.
  List<Participant> get _raisedHandPermissionTargets => _raisedHandParticipants
      .where((participant) =>
          !Utils.isHost(participant.metadata) &&
          !Utils.isCoHost(participant.metadata))
      .toList();

  /// Whether everyone with a raised hand already has mic permission, so the
  /// bulk action should offer to revoke it instead, like web.
  bool get allRaisedHandsHaveMic {
    final targets = _raisedHandPermissionTargets;
    return targets.isNotEmpty &&
        targets.every((p) => Utils.isMicEnabled(p.attributes));
  }

  /// Video counterpart of [allRaisedHandsHaveMic].
  bool get allRaisedHandsHaveVideo {
    final targets = _raisedHandPermissionTargets;
    return targets.isNotEmpty &&
        targets.every((p) => Utils.isVideoEnabled(p.attributes));
  }

  /// Grants or revokes workshop-mode mic permission for everyone who currently
  /// has their hand raised. Anyone already in the requested state is skipped,
  /// so this only fires the calls that actually change something.
  void setMicForRaisedHands(bool allow) {
    final targets = _raisedHandPermissionTargets
        .where((p) => Utils.isMicEnabled(p.attributes) != allow)
        .toList();

    if (targets.isEmpty) {
      sendMessageToUI(allow
          ? "All raised hands already have mic permission"
          : "No raised hand has mic permission");
      return;
    }

    for (final participant in targets) {
      updateAudioPermissionForParticipant(participant.identity, allow);
    }
  }

  /// Video counterpart of [setMicForRaisedHands].
  void setVideoForRaisedHands(bool allow) {
    final targets = _raisedHandPermissionTargets
        .where((p) => Utils.isVideoEnabled(p.attributes) != allow)
        .toList();

    if (targets.isEmpty) {
      sendMessageToUI(allow
          ? "All raised hands already have video permission"
          : "No raised hand has video permission");
      return;
    }

    for (final participant in targets) {
      updateVideoPermissionForParticipant(participant.identity, allow);
    }
  }

  //===============================[Participant Drawer]===============================

  bool _isParticipantDrawerHidden = false;

  bool get isParticipantDrawerHidden => _isParticipantDrawerHidden;

  set isParticipantDrawerHidden(bool value) {
    _isParticipantDrawerHidden = value;
    notifyListeners();
  }

  bool _isParticipantPageOpen = false;

  bool get isParticipantPageOpen => _isParticipantPageOpen;

  // The lobby banner hides while the page, with its own lobby list, is open.
  set isParticipantPageOpen(bool value) {
    if (_isParticipantPageOpen == value) return;
    _isParticipantPageOpen = value;
    notifyListeners();
  }

  @Deprecated('Use getHostControls() instead.')
  void getParticipantDrawerConsent() {
    networkRequestHandler(
        apiCall: () => apiClient.getParticipantDrawerConsent(selfIdentity, meetingDetails.meetingUid),
        onSuccess: (data) {
          isParticipantDrawerHidden = !(data?.isAllowed ?? true);
        },
        onError: (message) {
          sendMessageToUI(message);
          isParticipantDrawerHidden = false;
        }
    );
  }

  void updateParticipantDrawerConsent(bool isHidden) {
    Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "is_allowed": !isHidden,
    };

    networkRequestHandler(
        apiCall: () => apiClient.updateParticipantDrawerConsent(meetingDetails.authorizationToken, selfIdentity, body),
        onSuccess: (data) {
          isParticipantDrawerHidden = !(data?.isAllowed ?? true);
          sendAction(ActionModel(action: MeetingActions.hideParticipantDrawer, value: _isParticipantDrawerHidden));
        },
        onError: (message) {
          sendMessageToUI(message);
          isParticipantDrawerHidden = !isParticipantDrawerHidden;
        }
    );
  }

  //===============================[Annotation Permission]===============================

  bool _isAnnotationEnabled = false;

  bool get isAnnotationEnabled => _isAnnotationEnabled;

  set isAnnotationEnabled(bool value) {
    _isAnnotationEnabled = value;
    notifyListeners();
  }

  bool _isAnnotationPermissionGranted = false;

  bool get isAnnotationPermissionGranted => _isAnnotationPermissionGranted;

  set isAnnotationPermissionGranted(bool value) {
    _isAnnotationPermissionGranted = value;
    notifyListeners();
  }

  void updateAnnotationConsent(bool value) {
    final Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "annotation_allowed": value,
    };

    networkRequestHandler(
      apiCall: () => apiClient.allowAnnotation(meetingDetails.authorizationToken, selfIdentity, body),
      onSuccess: (_) {
        isAnnotationEnabled = value;
        sendAction(ActionModel(action: MeetingActions.allowScreenShareAnnotation, value: value));
      },
      onError: (message) {
        sendMessageToUI(message);
        isAnnotationEnabled = !value;
      },
    );
  }

  void updateAnnotationPermissionForParticipant(String participantIdentity, bool value) {
    final Map<String, dynamic> body = {
      "meeting_uid": meetingDetails.meetingUid,
      "participant_identity": participantIdentity,
      "annotation_allowed": value,
    };

    networkRequestHandler(
      apiCall: () => apiClient.allowParticipantAnnotation(meetingDetails.authorizationToken, selfIdentity, body),
      onSuccess: (data) {
        sendPrivateAction(
          ActionModel(action: value ? MeetingActions.allowAnnotationPermission : MeetingActions.revokeAnnotationPermission),
          participantIdentity,
        );
      },
      onError: (message) {
        sendMessageToUI(message);
      },
    );
  }

  //===============================[Live Caption]===============================

  @Deprecated("Use handleCaptionTranscription() instead")
  void handleCaptionTranscriptionOld(CaptionData data) {
    final name = getParticipantNameByIdentity(data.participantIdentity);

    final isFinal = data.speechEventType == Constant.captionAgentFinalTranscript;
    final isPartial = data.speechEventType == Constant.captionAgentInterimTranscript;

    if (isFinal) {
      if (particalTranscription != null) {
        // Finalize previous partial
        particalTranscription = particalTranscription!.copyWith(
          name: name,
          transcription: data.text,
          isFinal: true,
          sourceLang: transcriptionLanguageData?.sourceLang ?? data.language,
          targetLang: translationLanguage?.code ??
              transcriptionLanguageData?.sourceLang ??
              data.language,
        );

        _updateTranscriptionInList(particalTranscription!);

        if (_isTranslationActive &&
            particalTranscription!.sourceLang !=
                particalTranscription!.targetLang) {
          translateText(particalTranscription!);
        }
      } else {
        final newTranscription = TranscriptionModel(
          id: const Uuid().v4(),
          name: name,
          transcription: data.text,
          timestamp: Utils.formatTimestampToTime(
              DateTime.now().millisecondsSinceEpoch),
          isFinal: true,
          sourceLang: transcriptionLanguageData?.sourceLang ?? data.language,
          targetLang: translationLanguage?.code ??
              transcriptionLanguageData?.sourceLang ??
              data.language,
        );

        addTranscription(newTranscription);

        if (_isTranslationActive &&
            newTranscription.sourceLang != newTranscription.targetLang) {
          translateText(newTranscription);
        }
      }

      particalTranscription = null;
    }

    // -------------------- PARTIAL ---------------------
    else if (isPartial) {
      if (particalTranscription != null) {
        // Update existing partial
        particalTranscription = particalTranscription!.copyWith(
          name: name,
          transcription: data.text,
          isFinal: false,
          sourceLang: transcriptionLanguageData?.sourceLang ?? data.language,
          targetLang: translationLanguage?.code ??
              transcriptionLanguageData?.sourceLang ??
              data.language,
        );

        _updateTranscriptionInList(particalTranscription!);
      } else {
        // Create new partial
        particalTranscription = TranscriptionModel(
          id: const Uuid().v4(),
          name: name,
          transcription: data.text,
          timestamp: Utils.formatTimestampToTime(
              DateTime.now().millisecondsSinceEpoch),
          isFinal: false,
          sourceLang: transcriptionLanguageData?.sourceLang ?? data.language,
          targetLang: translationLanguage?.code ??
              transcriptionLanguageData?.sourceLang ??
              data.language,
        );

        addTranscription(particalTranscription!);
      }
    }
  }
  @Deprecated("Use registerCaption() instead")
  void registerCaptionOld() {
    room.registerTextStreamHandler(Constant.liveCaptionAgent, (TextStreamReader reader, String participantIdentity) async {
        final raw = await reader.readAll();
        try {
          final jsonData = jsonDecode(raw);
          final caption = CaptionData.fromJson(jsonData);

          handleCaptionTranscriptionOld(caption);
        } catch (e) {
          debugPrint("[ERROR] Failed to parse caption: $e");
        }
      },
    );
  }

  void handleCaptionFromRaw(
      String text,
      bool isFinal,
      String participantIdentity,
      ) {
    final name = getParticipantNameByIdentity(participantIdentity);

    final sourceLang =
        transcriptionLanguageData?.sourceLang ?? ""; // fallback if needed

    final targetLang = translationLanguage?.code ??
        transcriptionLanguageData?.sourceLang ??
        sourceLang;

    // -------------------- FINAL ---------------------
    if (isFinal) {
      if (particalTranscription != null) {
        // Finalize existing partial
        particalTranscription = particalTranscription!.copyWith(
          name: name,
          transcription: text,
          isFinal: true,
          sourceLang: sourceLang,
          targetLang: targetLang,
        );

        _updateTranscriptionInList(particalTranscription!);

        if (_isTranslationActive && sourceLang != targetLang) {
          translateText(particalTranscription!);
        }
      } else {
        // No partial → create fresh final
        final newTranscription = TranscriptionModel(
          id: const Uuid().v4(),
          name: name,
          transcription: text,
          timestamp: Utils.formatTimestampToTime(
            DateTime.now().millisecondsSinceEpoch,
          ),
          isFinal: true,
          sourceLang: sourceLang,
          targetLang: targetLang,
        );

        addTranscription(newTranscription);

        if (_isTranslationActive && sourceLang != targetLang) {
          translateText(newTranscription);
        }
      }

      // Clear partial after final
      particalTranscription = null;
    }

    // -------------------- PARTIAL ---------------------
    else {
      if (particalTranscription != null) {
        // Update existing partial (live typing effect)
        particalTranscription = particalTranscription!.copyWith(
          name: name,
          transcription: text,
          isFinal: false,
          sourceLang: sourceLang,
          targetLang: targetLang,
        );

        _updateTranscriptionInList(particalTranscription!);
      } else {
        // Create new partial
        particalTranscription = TranscriptionModel(
          id: const Uuid().v4(),
          name: name,
          transcription: text,
          timestamp: Utils.formatTimestampToTime(
            DateTime.now().millisecondsSinceEpoch,
          ),
          isFinal: false,
          sourceLang: sourceLang,
          targetLang: targetLang,
        );

        addTranscription(particalTranscription!);
      }
    }
  }

  void registerCaption() {
    room.registerTextStreamHandler(
      Constant.liveCaptionAgent,
          (TextStreamReader reader, String participantIdentity) async {
        final message = await reader.readAll();

        final attributes = reader.info?.attributes;

        if (attributes == null) return;

        final isFinal = attributes["lk.transcription_final"] == "true";

        handleCaptionFromRaw(message, isFinal, participantIdentity);
      },
    );
  }


  void unregisterCaption() {
    room.unregisterTextStreamHandler(Constant.liveCaptionAgent);
  }

  void storeMeetingDetails() {
    final storageHelper = StorageHelper();
    final metadata = room.localParticipant?.metadata;
    final sessionUid = Utils.getMetadataSessionUid(metadata);
    storageHelper
        .setMeetingUid(meetingDetails.meetingUid);
    if (sessionUid != null) {
      storageHelper.setSessionUid(sessionUid);
    }
    storageHelper.setAttendanceId(Utils.getMetadataAttendanceId(room.localParticipant?.metadata));
    storageHelper.setAttendanceOwner(sdkConfiguration?.userEmail);
    // The host is stored as its own role so pre-join never hands a host's
    // attendance to a participant join (see _cachedAttendanceMatchesJoin).
    storageHelper.setAttendanceRole(Utils.isHost(metadata)
        ? AttendanceRole.host
        : Utils.isCoHost(metadata)
            ? AttendanceRole.cohost
            : AttendanceRole.participant);
  }

  // Only fires for the advance-password flow, where verify/password returns
  // the participant's email; other join flows have no email to report.
  void notifyParticipantJoinedStatus() {
    final participantEmail = meetingDetails.participantEmail;
    if (participantEmail == null || participantEmail.isEmpty) return;
    Map<String, dynamic> emailBody = {
      "meeting_uid": meetingDetails.meetingUid,
      "participant_identity": selfIdentity,
      "participant_email": participantEmail,
    };
    networkRequestHandler(
        apiCall: () => apiClient.updateParticipantEmail(selfIdentity, emailBody),
        onSuccess: (_) {
          Map<String, dynamic> body = {
            "meeting_uid": meetingDetails.meetingUid,
            "participant_email": participantEmail,
            "is_joined": true,
          };
          networkRequestHandler(
              apiCall: () => apiClient.updateParticipantJoinedStatus(body));
        });
  }

  void requestChatHistory() {
    if (room.remoteParticipants.values.isEmpty) return;
    final participant = room.remoteParticipants.values.first;
    sendPrivateAction(
      ActionModel(action: MeetingActions.requestPublicChat, userIdentity: room.localParticipant?.identity),
      participant.identity,
    );
  }

  void sendPublicChatHistory(String? identity) {
    if (identity == null || identity.isEmpty) return;
    final payload = ChatMessageMapper.toApiList(getMessageList());
    sendPrivateAction(
      ActionModel(action: MeetingActions.responsePublicChat, messages: payload, userIdentity: room.localParticipant?.identity),
      identity,
    );
  }

  void restorePublicChat(RemoteActivityData remoteData) {
    final messages = ChatMessageMapper.fromApiList(remoteData.messages ?? []);
    addAllMessage(messages);
  }


  void sendPrivateChatHistory(String? identity) {
    if (identity == null) return;
    if (!hasPrivateChat(identity)) return;
    final payload = ChatMessageMapper.toApiList(getPrivateMessage()[identity]?.chats ?? []);
    sendPrivateAction(
      ActionModel(action: MeetingActions.sendPrivateChat, userIdentity: room.localParticipant?.identity, messages: payload),
      identity,
    );
  }

  void restorePrivateChat(RemoteActivityData remoteData) {
    final messages = ChatMessageMapper.fromApiList(remoteData.messages ?? []);
    final identity = remoteData.userIdentity;
    final name = getParticipantNameByIdentity(identity);
    _privateChat.putIfAbsent(
        identity ?? "Unknown",
            () => PrivateChatModel(
            identity: identity ?? "Unknown",
            name: name,
            chats: messages));
    notifyListeners();
    sendPrivateChatEvent(UpdateView());
  }

  void lowerHand(String? identity) {
    if (identity == null) return;
    if (room.localParticipant?.identity == identity) {
      setMyHandRaised(false);
      sendAction(ActionModel(action: MeetingActions.stopRaiseHand));
    } else {
      sendPrivateAction(ActionModel(action: MeetingActions.lowerHand), identity);
    }
  }

  // ─── Annotation state ────────────────────────────────────────────────────

  final Map<String, List<AnnotationStroke>> _strokesBySharer = {};
  String? _activeAnnotationSharerIdentity;
  bool _isAnnotationActive = false;
  String _annotationTool = 'pen';
  String _annotationColor = '#FF0000';
  double _annotationWidth = 4.0;
  final Set<String> _requestedAnnotationSnapshotKeys = {};

  bool get isAnnotationActive => _isAnnotationActive;
  String? get activeAnnotationSharerIdentity => _activeAnnotationSharerIdentity;
  String get annotationTool => _annotationTool;
  String get annotationColor => _annotationColor;
  double get annotationWidth => _annotationWidth;

  List<AnnotationStroke> getAnnotationStrokes(String sharerIdentity) =>
      List.unmodifiable(_strokesBySharer[sharerIdentity] ?? const []);

  bool hasRequestedAnnotationSnapshot(String key) =>
      _requestedAnnotationSnapshotKeys.contains(key);

  void markAnnotationSnapshotRequested(String key) =>
      _requestedAnnotationSnapshotKeys.add(key);

  void setAnnotationActive(bool active, {String? sharerIdentity}) {
    _isAnnotationActive = active;
    if (active && sharerIdentity != null) {
      _activeAnnotationSharerIdentity = sharerIdentity;
    } else if (!active) {
      _activeAnnotationSharerIdentity = null;
    }
    notifyListeners();
  }

  void setAnnotationTool(String tool) {
    _annotationTool = tool;
    notifyListeners();
  }

  void setAnnotationColor(String color) {
    _annotationColor = color;
    notifyListeners();
  }

  void setAnnotationWidth(double width) {
    _annotationWidth = width;
    notifyListeners();
  }

  void addAnnotationStroke(String sharerIdentity, AnnotationStroke stroke) {
    final list = _strokesBySharer.putIfAbsent(sharerIdentity, () => []);
    if (list.any((s) => s.id == stroke.id)) return; // deduplicate
    list.add(stroke);
    notifyListeners();
  }

  void removeAnnotationStrokes(String sharerIdentity, List<String> ids) {
    _strokesBySharer[sharerIdentity]?.removeWhere((s) => ids.contains(s.id));
    notifyListeners();
  }

  void clearAnnotationStrokes(String sharerIdentity) {
    _strokesBySharer[sharerIdentity]?.clear();
    notifyListeners();
  }

  void replaceAnnotationStrokes(
      String sharerIdentity, List<AnnotationStroke> strokes) {
    _strokesBySharer[sharerIdentity] = List.from(strokes);
    notifyListeners();
  }

  void resetAnnotationSharer(String sharerIdentity) {
    _strokesBySharer.remove(sharerIdentity);
    _requestedAnnotationSnapshotKeys
        .removeWhere((k) => k.startsWith('$sharerIdentity:'));
    if (_activeAnnotationSharerIdentity == sharerIdentity) {
      _activeAnnotationSharerIdentity = null;
      _isAnnotationActive = false;
    }
    notifyListeners();
  }

  /// Removes and returns the last stroke drawn by [localIdentity] for undo.
  AnnotationStroke? undoLastAnnotationStroke(
      String sharerIdentity, String localIdentity) {
    final list = _strokesBySharer[sharerIdentity];
    if (list == null) return null;
    final idx = list.lastIndexWhere((s) => s.fromIdentity == localIdentity);
    if (idx == -1) return null;
    final stroke = list[idx];
    list.removeAt(idx);
    notifyListeners();
    return stroke;
  }

  Future<void> publishAnnotationData(
    Room room,
    Map<String, dynamic> payload, {
    List<String>? destinationIdentities,
  }) async {
    final encoded = utf8.encode(jsonEncode(payload));
    await room.localParticipant?.publishData(
      Uint8List.fromList(encoded),
      reliable: true,
      destinationIdentities: destinationIdentities,
    );
  }

  Future<void> publishAnnotationSnapshot(
    Room room,
    String sharerIdentity,
    List<String> destinationIdentities,
  ) async {
    final strokes = _strokesBySharer[sharerIdentity] ?? [];
    await publishAnnotationData(
      room,
      {
        'action': AnnotationActions.snapshot,
        'sharerIdentity': sharerIdentity,
        'strokes': strokes.map((s) => s.toJson()).toList(),
      },
      destinationIdentities: destinationIdentities,
    );
  }

}
