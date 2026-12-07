/// Normalization for legislator profile values that arrive in several shapes:
/// party labels ('Democrat' from the House XML vs canonical 'Democratic') and
/// social/web values stored as bare handles, '@handles', scheme-less URLs or
/// full https URLs.
library;

/// Canonical party label: 'Democratic', 'Republican', 'Independent', or the
/// trimmed input for anything else. Empty or null input returns null.
String? normalizeParty(String? party) {
  final value = party?.trim();
  if (value == null || value.isEmpty) return null;
  switch (value.toLowerCase()) {
    case 'd':
    case 'dem':
    case 'democrat':
    case 'democratic':
      return 'Democratic';
    case 'r':
    case 'rep':
    case 'gop':
    case 'republican':
      return 'Republican';
    case 'i':
    case 'ind':
    case 'independent':
      return 'Independent';
    default:
      return value;
  }
}

/// Every profile link a legislator can have, with how to turn a bare handle
/// into a URL.
enum ProfileLink {
  website('Website'),
  ballotpedia('Ballotpedia'),
  twitter('X / Twitter'),
  facebook('Facebook'),
  instagram('Instagram'),
  linkedin('LinkedIn'),
  bluesky('Bluesky'),
  tiktok('TikTok'),
  youtube('YouTube');

  const ProfileLink(this.label);

  final String label;

  /// Domains that identify a scheme-less URL for this platform.
  List<String> get _domains {
    switch (this) {
      case ProfileLink.website:
        return const [];
      case ProfileLink.ballotpedia:
        return const ['ballotpedia.org'];
      case ProfileLink.twitter:
        return const ['twitter.com', 'x.com'];
      case ProfileLink.facebook:
        return const ['facebook.com', 'fb.com'];
      case ProfileLink.instagram:
        return const ['instagram.com'];
      case ProfileLink.linkedin:
        return const ['linkedin.com'];
      case ProfileLink.bluesky:
        return const ['bsky.app'];
      case ProfileLink.tiktok:
        return const ['tiktok.com'];
      case ProfileLink.youtube:
        return const ['youtube.com', 'youtu.be'];
    }
  }

  String _fromHandle(String handle) {
    switch (this) {
      case ProfileLink.website:
        return 'https://$handle';
      case ProfileLink.ballotpedia:
        return 'https://ballotpedia.org/${handle.replaceAll(' ', '_')}';
      case ProfileLink.twitter:
        return 'https://x.com/$handle';
      case ProfileLink.facebook:
        return 'https://www.facebook.com/$handle';
      case ProfileLink.instagram:
        return 'https://www.instagram.com/$handle';
      case ProfileLink.linkedin:
        return 'https://www.linkedin.com/in/$handle';
      case ProfileLink.bluesky:
        final full = handle.contains('.') ? handle : '$handle.bsky.social';
        return 'https://bsky.app/profile/$full';
      case ProfileLink.tiktok:
        return 'https://www.tiktok.com/@$handle';
      case ProfileLink.youtube:
        return 'https://www.youtube.com/@$handle';
    }
  }

  /// Launchable https URL for a stored value, or null when there is none.
  ///
  /// Accepts full URLs (returned unchanged, http upgraded to https),
  /// scheme-less URLs on the platform's domain ('twitter.com/x'), and bare
  /// handles with or without a leading '@'.
  String? url(String? raw) {
    final value = raw?.trim();
    if (value == null || value.isEmpty) return null;

    final lower = value.toLowerCase();
    if (lower.startsWith('https://')) return value;
    if (lower.startsWith('http://')) return 'https://${value.substring(7)}';

    final host = lower.startsWith('www.') ? lower.substring(4) : lower;
    if (_domains.any((d) => host.startsWith('$d/') || host == d)) {
      return 'https://$value';
    }

    final handle = value.startsWith('@') ? value.substring(1) : value;
    if (handle.isEmpty) return null;
    return _fromHandle(handle);
  }
}
