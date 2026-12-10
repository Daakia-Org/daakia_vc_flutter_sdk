import 'dart:io';

import 'package:daakia_vc_flutter_sdk/utils/constants.dart';
import 'package:dio/dio.dart';

import '../model/base_list_response.dart';
import '../model/base_response.dart';
import '../service/api_parse_error_reporter.dart';
import '../service/daakia_vc_logger.dart';
import '../utils/utils.dart';
import 'api_client.dart';
import 'meeting_pass.dart';

RestClient? _apiClientInstance;

/// `errorLogger` fires only when a response body fails to deserialize — that is
/// the backend silently changing a field's type on us. See
/// [ApiParseErrorLogger]; successful calls never reach it.
RestClient get apiClient => _apiClientInstance ??=
    RestClient(apiDio, errorLogger: const ApiParseErrorLogger());

Dio? _dioInstance;

/// The [Dio] behind [apiClient], with the same meeting pass, login refresh and
/// logging, for the few calls that need the raw answer (status code, timing).
Dio get apiDio => _dioInstance ??= setDio();

/// Binds requests to [meetingUid]: from now on they carry its meeting pass,
/// once a join has returned one. Another meeting's pass is never sent.
void bindMeeting(String meetingUid) => MeetingPass.bind(meetingUid);

/// Only our own API gets the meeting pass: it is this device's credential in
/// the meeting.
bool _isOwnApi(Uri uri) => uri.host == Uri.tryParse(Constant.baseUrl)?.host;

const _retriedKey = 'daakia.authRetried';

Dio setDio() {
  final dio = Dio();
  dio.options.baseUrl = Constant.baseUrl;

  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (options, handler) {
        if (_isOwnApi(options.uri)) {
          final pass = MeetingPass.current;
          if (pass != null) options.headers[MeetingPass.header] = pass;
          // Screens keep the login token they were handed at join; send the
          // one that replaced it after a refresh.
          final auth = options.headers['Authorization'];
          if (auth is String && auth.isNotEmpty) {
            options.headers['Authorization'] = MeetingAuth.resolve(auth);
          }
        }
        handler.next(options);
      },
      onResponse: (response, handler) {
        DaakiaVcLogger.logInfo(
          Utils.extractMessage("Success", response.data, response.requestOptions.path),
          attributes: {
            'endpoint': response.requestOptions.path,
            'method': response.requestOptions.method,
            'payload': _loggablePayload(response.requestOptions.data),
          },
        );
        handler.next(response);
      },
      onError: (DioException e, handler) async {
        if (_isRecoverable(e)) {
          // The retry runs through these interceptors itself, so its own
          // failure is already logged.
          try {
            return handler.resolve(await _retry(dio, e));
          } on DioException catch (retryError) {
            return handler.next(retryError);
          }
        }
        // Every failure is logged to Datadog. Only `badResponse` — the backend
        // actually answered with a non-2xx — reaches Sentry; timeouts, cancels
        // and connection drops are the user's network, not a defect, and would
        // bury real issues.
        final isServerFault = e.type == DioExceptionType.badResponse;
        DaakiaVcLogger.logError(
          Utils.extractMessage("Error", e.requestOptions.data, e.requestOptions.path),
          error: e,
          stackTrace: e.stackTrace,
          attributes: {
            'endpoint': e.requestOptions.path,
            'method': e.requestOptions.method,
            'payload': _loggablePayload(e.requestOptions.data),
            'response': e.response?.data,
            'statusCode': e.response?.statusCode,
            'dioErrorType': e.type.name,
          },
          reportToSentry: isServerFault,
        );
        handler.next(e);
      },
    ),
  );

  return dio;
}

/// The backend's error code of a refused request: `data.code`.
String? errorCode(DioException e) {
  final body = e.response?.data;
  if (body is! Map) return null;
  final data = body['data'];
  if (data is Map && data['code'] is String) return data['code'] as String;
  return null;
}

/// Whether [e] is a refusal a single retry can fix:
///
/// - `AUTH_TOKEN_EXPIRED`: the login token expired. Retried with a refreshed
///   token, or without a login when it can't be refreshed; the meeting pass
///   keeps this device's role either way.
/// - `MEETING_PASS_INVALID` / `REVOKED` / `EXPIRED` on a join: the stored pass
///   is no good, so the join is retried without it and the backend decides the
///   role afresh. On other calls the pass is forgotten and the error stands.
bool _isRecoverable(DioException e) {
  final request = e.requestOptions;
  if (e.response?.statusCode != 401 ||
      !_isOwnApi(request.uri) ||
      request.extra[_retriedKey] == true) {
    return false;
  }
  final code = errorCode(e);
  if (_isPassRefusal(code)) {
    final uid = MeetingPass.meetingUid;
    if (uid != null) MeetingPass.clear(uid);
    return request.path.endsWith('rtc/meeting/join');
  }
  return code == MeetingPass.authTokenExpiredCode;
}

bool _isPassRefusal(String? code) =>
    code == MeetingPass.invalidCode ||
    code == MeetingPass.revokedCode ||
    code == MeetingPass.expiredCode;

Future<Response<dynamic>> _retry(Dio dio, DioException e) async {
  final request = e.requestOptions;
  if (_isPassRefusal(errorCode(e))) {
    request.headers.remove(MeetingPass.header);
  } else {
    final sent = request.headers['Authorization'];
    final fresh = sent is String && sent.isNotEmpty
        ? await MeetingAuth.refresh(sent)
        : null;
    if (fresh != null) {
      request.headers['Authorization'] = fresh;
    } else {
      request.headers.remove('Authorization');
    }
  }
  request.extra[_retriedKey] = true;
  // A FormData body is consumed by the first send.
  if (request.data is FormData) {
    request.data = (request.data as FormData).clone();
  }
  return dio.fetch<dynamic>(request);
}

/// Datadog can't serialize a [FormData] (attachment uploads) and drops the
/// whole log's attributes, so log its field names and file names instead.
Object? _loggablePayload(Object? data) {
  if (data is! FormData) return data;
  return {
    'fields': {for (final f in data.fields) f.key: f.value},
    'files': [for (final f in data.files) '${f.key}: ${f.value.filename}'],
  };
}

/// Generic API request handler
Future<void> networkRequestHandler<T>({
  required Future<BaseResponse<T>> Function() apiCall,
  Function(T?)? onSuccess,
  Function(String)? onError,
}) async {
  try {
    final response = await apiCall();
    if (response.success == Constant.successResCheckValue) {
      onSuccess?.call(response.data);
    } else {
      onError?.call(response.message ?? "Unknown error occurred.");
    }
  } on DioException catch (dioError) {
    onError?.call(_getDioErrorMessage(dioError));
  } catch (e, st) {
    DaakiaVcLogger.captureException(e, stackTrace: st);
    onError?.call("Unexpected error: ${e.toString()}");
  }
}

/// Generic API request handler with message
///
/// [onFailureResponse] sees the full response of a refused call (`success`
/// not 1) before [onError] gets its message, for callers that need the
/// refusal's `data` flags.
Future<void> networkRequestHandlerWithMessage<T>({
  required Future<BaseResponse<T>> Function() apiCall,
  Function(BaseResponse<T>?)? onSuccess,
  Function(String)? onError,
  void Function(BaseResponse<T>)? onFailureResponse,
}) async {
  try {
    final response = await apiCall();
    if (response.success == Constant.successResCheckValue) {
      onSuccess?.call(response);
    } else {
      onFailureResponse?.call(response);
      onError?.call(response.message ?? "Unknown error occurred.");
    }
  } on DioException catch (dioError) {
    onError?.call(_getDioErrorMessage(dioError));
  } catch (e) {
    onError?.call("Unexpected error: ${e.toString()}");
  }
}

Future<void> networkListRequestHandler<T>({
  required Future<BaseListResponse<T>> Function() apiCall,
  Function(List<T>? data)? onSuccess,
  Function(String)? onError,
}) async {
  try {
    final response = await apiCall();
    if (response.success == Constant.successResCheckValue) {
      onSuccess?.call(response.data);
    } else {
      onError?.call(response.message ?? "Unknown error occurred.");
    }
  } on DioException catch (dioError) {
    onError?.call(_getDioErrorMessage(dioError));
  } catch (e) {
    onError?.call("Unexpected error: ${e.toString()}");
  }
}

/// What to tell the user when the backend refused the request, from its error
/// code or else its own message; null if the body says nothing usable.
String? _refusalMessage(DioException e) {
  switch (errorCode(e)) {
    case 'NOT_HOST':
      return "Only the host can do this.";
    case 'NOT_HOST_OR_COHOST':
      return "Only the host or a co-host can do this.";
    case 'CANNOT_TARGET_HOST':
      return "This can't be done to the host.";
    case MeetingPass.expiredCode:
      return "This meeting is over.";
    case MeetingPass.revokedCode:
      return "Your invite to this meeting was withdrawn.";
    case MeetingPass.requiredCode:
    case MeetingPass.invalidCode:
      return "Your meeting session is no longer valid. Please rejoin the meeting.";
  }
  final body = e.response?.data;
  if (body is Map && body['message'] is String) {
    final message = (body['message'] as String).trim();
    if (message.isNotEmpty) return message;
  }
  return null;
}

/// Parses Dio errors into readable messages.
///
/// These are shown to participants verbatim, so they name the likely cause
/// rather than the exception. "An unexpected error occurred" for what is really
/// a phone that walked out of Wi-Fi range reads as an app fault, and gets
/// reported to us as one.
String _getDioErrorMessage(DioException dioError) {
  switch (dioError.type) {
    case DioExceptionType.connectionError:
      return "Can't reach the server. Please check your internet connection and try again.";
    case DioExceptionType.connectionTimeout:
      return "The connection timed out. Your network looks slow — please check it and try again.";
    case DioExceptionType.sendTimeout:
      return "The request timed out. Please check your connection and try again.";
    case DioExceptionType.receiveTimeout:
      return "The server took too long to respond. Please try again.";
    case DioExceptionType.transformTimeout:
      return "The response took too long to process. Please try again.";
    case DioExceptionType.badCertificate:
      return "Secure connection failed. If you're on a public or office network, it may be blocking the connection.";
    case DioExceptionType.badResponse:
      return _refusalMessage(dioError) ??
          "Server error: ${dioError.response?.statusCode} - ${dioError.response?.statusMessage}";
    case DioExceptionType.cancel:
      return "Request was cancelled.";
    case DioExceptionType.unknown:
      // Dio reports a dead socket as `unknown` on some platforms, so read the
      // wrapped error rather than defaulting to the useless generic message.
      final wrapped = dioError.error;
      if (wrapped is SocketException || wrapped is HttpException) {
        return "Can't reach the server. Please check your internet connection and try again.";
      }
      return "Something went wrong. Please check your connection and try again.";
  }
}
