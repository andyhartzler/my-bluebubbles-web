import 'package:supabase_flutter/supabase_flutter.dart';

/// Pure helpers for classifying GoTrue OTP rate limits and mapping raw auth
/// errors to actionable user-facing copy.
///
/// Kept in a dependency-free module (importing only `supabase_flutter`) so the
/// exact production functions can be unit-tested cleanly without pulling in
/// Flutter platform plugins.

/// True when GoTrue refused an OTP send because of a rate limit.
///
/// Both signals are checked because they fail independently: `statusCode` is
/// absent on `AuthRetryableFetchException` raised before a response arrives,
/// and `code` is null on older API responses that omit `error_code`.
bool isOtpRateLimit(AuthException error) {
  return error.statusCode == '429' ||
      error.code == 'over_email_send_rate_limit' ||
      error.code == 'over_request_rate_limit';
}

/// How long GoTrue says to wait, read out of its own message.
///
/// The per-address interval reads "For security purposes, you can only
/// request this after 51 seconds." The hourly cap reads "email rate limit
/// exceeded" with no number, hence the 60s fallback. Clamped to [1, 300] so
/// an unexpected message can never lock the send button out for long.
int parseOtpRateLimitSeconds(String message) {
  final match = RegExp(r'after (\d+) second').firstMatch(message.toLowerCase());
  final parsed = match == null ? null : int.tryParse(match.group(1)!);
  final seconds = parsed ?? 60;
  if (seconds < 1) return 1;
  if (seconds > 300) return 300;
  return seconds;
}

/// Maps raw GoTrue/edge-function/query-parameter auth errors to actionable copy.
String mapAuthErrorMessage(String raw) {
  // Callers pass both URL-encoded query parameters and raw server/SDK
  // messages. Percent-decoding raw prose throws ArgumentError (or
  // FormatException) on a stray '%', and from the auth-stream handler that
  // throw would land right back in the zone as the unhandled error this
  // mapping exists to prevent.
  String decoded;
  try {
    decoded = Uri.decodeComponent(raw).trim();
  } catch (_) {
    decoded = raw.trim();
  }
  final normalized = decoded.toLowerCase();

  // Pass through specific messages from our edge function
  if (normalized.contains('not currently a member of any committees') ||
      normalized.contains('not currently a member of any active committees') ||
      normalized.contains('does not have workspace access enabled') ||
      normalized.contains('do not have workspace access enabled') ||
      normalized.contains('not associated with a missouri young democrats member')) {
    return decoded;
  }

  if (normalized.contains('unexpected_failure') || normalized.contains('403')) {
    return 'Unable to verify access for this email. If you believe this is an error, please contact info@moyoungdemocrats.org';
  }

  if (normalized.contains('signups not allowed') ||
      (normalized.contains('signup') && normalized.contains('not allowed'))) {
    return 'This email is not associated with a Missouri Young Democrats member. If you believe this is an error, please contact info@moyoungdemocrats.org';
  }

  if (normalized.contains('not found in our system') || normalized.contains('email not found')) {
    return 'This email is not associated with a Missouri Young Democrats member. If you believe this is an error, please contact info@moyoungdemocrats.org';
  }

  if (normalized.contains('unknown_member') || normalized.contains('member_not_found')) {
    return 'This email is not associated with a Missouri Young Democrats member. If you believe this is an error, please contact info@moyoungdemocrats.org';
  }

  // The PKCE code verifier is written to the requesting browser's
  // localStorage, read back when the link is opened, and deleted once the
  // exchange succeeds. So there is nothing to read back either when the link
  // was already used OR when it is opened in a different browser, a different
  // device, or a private window. Name both causes and offer the 6-digit code
  // from a fresh email so the member is not misled or stuck.
  if (normalized.contains('code verifier')) {
    return 'That sign-in link has already been used, or it was opened in a '
        'different browser or on a different device. Request a new link here '
        'and open it in this browser, or enter the 6-digit code from that '
        'new email instead.';
  }

  if (normalized.contains('auth_failed') || normalized.contains('expired')) {
    return 'That sign-in link was invalid or expired. Request a new link to continue.';
  }

  if (decoded.isEmpty) {
    return 'Unable to send the sign-in link. Please try again.';
  }

  return decoded;
}
