import 'package:daakia_vc_flutter_sdk/api/meeting_pass.dart';
import 'package:daakia_vc_flutter_sdk/model/subscription_feature.dart';

/// @nodoc
class VCConfig {
  final String? hostToken;
  final bool? isCoHost;
  final SubscriptionFeature? subscriptionFeature;

  /// Renews [hostToken] when the backend reports it expired mid-meeting; see
  /// [AuthTokenRefresher]. Without it, such a request is retried without a
  /// login and relies on the meeting pass alone.
  final AuthTokenRefresher? refreshHostToken;

  const VCConfig({
    this.hostToken,
    this.isCoHost,
    this.subscriptionFeature,
    this.refreshHostToken,
  });
}
