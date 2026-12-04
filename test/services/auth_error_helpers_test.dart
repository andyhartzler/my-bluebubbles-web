import 'package:bluebubbles/services/auth_error_helpers.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

void main() {
  group('isOtpRateLimit', () {
    test('detects HTTP 429 statusCode', () {
      final error = AuthApiException(
        'For security purposes, you can only request this after 51 seconds.',
        statusCode: '429',
        code: 'over_email_send_rate_limit',
      );
      expect(isOtpRateLimit(error), isTrue);
    });

    test('detects HTTP 429 even when error_code is absent', () {
      const error = AuthException(
        'Email rate limit exceeded',
        statusCode: '429',
      );
      expect(isOtpRateLimit(error), isTrue);
    });

    test('detects over_email_send_rate_limit when statusCode is null', () {
      const error = AuthException(
        'Email rate limit exceeded',
        code: 'over_email_send_rate_limit',
      );
      expect(isOtpRateLimit(error), isTrue);
    });

    test('detects over_request_rate_limit when statusCode is null', () {
      const error = AuthException(
        'Request rate limit reached',
        code: 'over_request_rate_limit',
      );
      expect(isOtpRateLimit(error), isTrue);
    });

    test('does not match 403 invalid code errors', () {
      final error = AuthApiException(
        'Token has expired or is invalid',
        statusCode: '403',
        code: 'otp_expired',
      );
      expect(isOtpRateLimit(error), isFalse);
    });

    test('does not match 422 signups not allowed errors', () {
      final error = AuthApiException(
        'Signups not allowed for otp',
        statusCode: '422',
        code: 'otp_disabled',
      );
      expect(isOtpRateLimit(error), isFalse);
    });

    test('does not match network-level AuthRetryableFetchException', () {
      final error = AuthRetryableFetchException(message: 'Failed to fetch');
      expect(isOtpRateLimit(error), isFalse);
    });
  });

  group('parseOtpRateLimitSeconds', () {
    test('parses GoTrue per-address interval message', () {
      expect(
        parseOtpRateLimitSeconds(
          'For security purposes, you can only request this after 51 seconds.',
        ),
        51,
      );
    });

    test('parses singular 1 second message', () {
      expect(
        parseOtpRateLimitSeconds(
          'For security purposes, you can only request this after 1 second.',
        ),
        1,
      );
    });

    test('falls back to 60s when message has no number', () {
      expect(
        parseOtpRateLimitSeconds('Email rate limit exceeded'),
        60,
      );
    });

    test('clamps below 1s up to 1s', () {
      expect(
        parseOtpRateLimitSeconds('try after 0 seconds'),
        1,
      );
    });

    test('clamps extreme durations down to 300s', () {
      expect(
        parseOtpRateLimitSeconds('try after 9999 seconds'),
        300,
      );
    });
  });

  group('mapAuthErrorMessage', () {
    test('maps PKCE code verifier error with both causes and 6-digit code guidance', () {
      final mapped = mapAuthErrorMessage(
        'Code verifier could not be found in local storage.',
      );
      expect(mapped, contains('already been used'));
      expect(mapped, contains('different browser'));
      expect(mapped, contains('6-digit code'));
    });

    test('handles percent-encoded PKCE verifier query parameter', () {
      final mapped = mapAuthErrorMessage(
        'Code%20verifier%20could%20not%20be%20found',
      );
      expect(mapped, contains('already been used'));
    });

    test('does not throw on stray percent signs', () {
      expect(
        mapAuthErrorMessage('100% network failure'),
        '100% network failure',
      );
    });

    test('maps expired link error', () {
      expect(
        mapAuthErrorMessage('auth_failed'),
        contains('invalid or expired'),
      );
    });

    test('maps signups not allowed to member contact message', () {
      expect(
        mapAuthErrorMessage('Signups not allowed for otp'),
        contains('info@moyoungdemocrats.org'),
      );
    });

    test('returns fallback copy for empty string', () {
      expect(
        mapAuthErrorMessage('   '),
        'Unable to send the sign-in link. Please try again.',
      );
    });
  });
}
