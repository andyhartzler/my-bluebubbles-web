import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../utils/legislator_links.dart';

/// Helper to safely coerce values to bool (handles Supabase returning int for bool)
bool _coerceBool(dynamic value, {bool defaultValue = false}) {
  if (value == null) return defaultValue;
  if (value is bool) return value;
  if (value is num) return value != 0;
  if (value is String) {
    final lower = value.toLowerCase();
    if (lower == 'true' || lower == '1') return true;
    if (lower == 'false' || lower == '0') return false;
  }
  return defaultValue;
}

/// Model representing a Missouri state legislator
class Legislator {
  final String id;
  final DateTime createdAt;
  final DateTime updatedAt;

  // Identifiers
  final String? openstatesPersonId;

  // Name fields
  final String name;
  final String? firstName;
  final String? lastName;
  final String? suffix;
  final String? nickname;

  // Position
  final String chamber; // 'upper' (Senate) or 'lower' (House)
  final String district;
  final String? party;
  final String? title;
  final String? divisionId;
  final String? leadershipRole;

  // Photos
  final String? photoUrl;
  final String? photoStoragePath;

  // Contact - Capitol
  final String? capitolAddress;
  final String? capitolPhone;
  final String? capitolEmail;
  final String? officeHours;

  // Contact - District
  final String? districtAddress;
  final String? districtPhone;

  // Web & Social
  final String? websiteUrl;
  final String? legislatureUrl;
  final String? ballotpediaUrl;
  final String? twitter;
  final String? facebook;
  final String? instagram;
  final String? linkedin;
  final String? bluesky;
  final String? tiktok;
  final String? youtube;

  // Committee assignments
  final List<LegislatorCommittee> committees;

  // Biography
  final String? biography;

  // Term Info
  final int? firstElectedYear;
  final DateTime? termStartDate;
  final DateTime? termEndDate;
  final String? sessionTerm; // '104th', '103rd'
  final bool isCurrent;

  // Bill Counts
  final int billsSponsoredCount;
  final int billsCosponsoredCount;

  // Metadata
  final DateTime? lastScrapedAt;
  final String? scrapeError;
  final Map<String, dynamic>? extras;

  // Member linkage - if set, this legislator is also a member of the organization
  final String? linkedMemberId;

  Legislator({
    required this.id,
    required this.createdAt,
    required this.updatedAt,
    this.openstatesPersonId,
    required this.name,
    this.firstName,
    this.lastName,
    this.suffix,
    this.nickname,
    required this.chamber,
    required this.district,
    this.party,
    this.title,
    this.divisionId,
    this.leadershipRole,
    this.photoUrl,
    this.photoStoragePath,
    this.capitolAddress,
    this.capitolPhone,
    this.capitolEmail,
    this.officeHours,
    this.districtAddress,
    this.districtPhone,
    this.websiteUrl,
    this.legislatureUrl,
    this.ballotpediaUrl,
    this.twitter,
    this.facebook,
    this.instagram,
    this.linkedin,
    this.bluesky,
    this.tiktok,
    this.youtube,
    this.committees = const [],
    this.biography,
    this.firstElectedYear,
    this.termStartDate,
    this.termEndDate,
    this.sessionTerm,
    this.isCurrent = true,
    this.billsSponsoredCount = 0,
    this.billsCosponsoredCount = 0,
    this.lastScrapedAt,
    this.scrapeError,
    this.extras,
    this.linkedMemberId,
  });

  factory Legislator.fromJson(Map<String, dynamic> json) {
    return Legislator(
      id: json['id'] as String,
      createdAt: DateTime.parse(json['created_at'] as String),
      updatedAt: DateTime.parse(json['updated_at'] as String),
      openstatesPersonId: json['openstates_person_id'] as String?,
      name: json['name'] as String,
      firstName: json['first_name'] as String?,
      lastName: json['last_name'] as String?,
      suffix: json['suffix'] as String?,
      nickname: json['nickname'] as String?,
      chamber: json['chamber'] as String,
      district: json['district'] as String,
      party: normalizeParty(json['party'] as String?),
      title: json['title'] as String?,
      divisionId: json['division_id'] as String?,
      leadershipRole: json['leadership_role'] as String?,
      photoUrl: json['photo_url'] as String?,
      photoStoragePath: json['photo_storage_path'] as String?,
      capitolAddress: json['capitol_address'] as String?,
      capitolPhone: json['capitol_phone'] as String?,
      capitolEmail: json['capitol_email'] as String?,
      officeHours: json['office_hours'] as String?,
      districtAddress: json['district_address'] as String?,
      districtPhone: json['district_phone'] as String?,
      websiteUrl: json['website_url'] as String?,
      legislatureUrl: json['legislature_url'] as String?,
      ballotpediaUrl: json['ballotpedia_url'] as String?,
      twitter: json['twitter'] as String?,
      facebook: json['facebook'] as String?,
      instagram: json['instagram'] as String?,
      linkedin: json['linkedin'] as String?,
      bluesky: json['bluesky'] as String?,
      tiktok: json['tiktok'] as String?,
      youtube: json['youtube'] as String?,
      committees: LegislatorCommittee.listFromJson(json['committees']),
      biography: json['biography'] as String?,
      firstElectedYear: json['first_elected_year'] as int?,
      termStartDate: json['term_start_date'] != null
          ? DateTime.parse(json['term_start_date'] as String)
          : null,
      termEndDate: json['term_end_date'] != null
          ? DateTime.parse(json['term_end_date'] as String)
          : null,
      sessionTerm: json['session_term'] as String?,
      isCurrent: _coerceBool(json['is_current'], defaultValue: true),
      billsSponsoredCount: json['bills_sponsored_count'] as int? ?? 0,
      billsCosponsoredCount: json['bills_cosponsored_count'] as int? ?? 0,
      lastScrapedAt: json['last_scraped_at'] != null
          ? DateTime.parse(json['last_scraped_at'] as String)
          : null,
      scrapeError: json['scrape_error'] as String?,
      extras: json['extras'] as Map<String, dynamic>?,
      linkedMemberId: json['linked_member_id'] as String?,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'created_at': createdAt.toIso8601String(),
      'updated_at': updatedAt.toIso8601String(),
      'openstates_person_id': openstatesPersonId,
      'name': name,
      'first_name': firstName,
      'last_name': lastName,
      'suffix': suffix,
      'nickname': nickname,
      'chamber': chamber,
      'district': district,
      'party': party,
      'title': title,
      'division_id': divisionId,
      'leadership_role': leadershipRole,
      'photo_url': photoUrl,
      'photo_storage_path': photoStoragePath,
      'capitol_address': capitolAddress,
      'capitol_phone': capitolPhone,
      'capitol_email': capitolEmail,
      'office_hours': officeHours,
      'district_address': districtAddress,
      'district_phone': districtPhone,
      'website_url': websiteUrl,
      'legislature_url': legislatureUrl,
      'ballotpedia_url': ballotpediaUrl,
      'twitter': twitter,
      'facebook': facebook,
      'instagram': instagram,
      'linkedin': linkedin,
      'bluesky': bluesky,
      'tiktok': tiktok,
      'youtube': youtube,
      'committees': committees.map((c) => c.toJson()).toList(),
      'biography': biography,
      'first_elected_year': firstElectedYear,
      'term_start_date': termStartDate?.toIso8601String(),
      'term_end_date': termEndDate?.toIso8601String(),
      'session_term': sessionTerm,
      'is_current': isCurrent,
      'bills_sponsored_count': billsSponsoredCount,
      'bills_cosponsored_count': billsCosponsoredCount,
      'last_scraped_at': lastScrapedAt?.toIso8601String(),
      'scrape_error': scrapeError,
      'extras': extras,
      'linked_member_id': linkedMemberId,
    };
  }

  // Helper getters
  /// Returns true if this legislator is linked to a member of the organization
  bool get isMember => linkedMemberId != null;
  String get displayTitle => chamber == 'upper' ? 'Senator' : 'Representative';
  String get chamberName => chamber == 'upper' ? 'Senate' : 'House';
  String get fullTitle => '$displayTitle $name';

  String get partyAbbr {
    switch (party) {
      case 'Republican':
        return 'R';
      case 'Democratic':
        return 'D';
      case 'Independent':
        return 'I';
      default:
        return '?';
    }
  }

  Color get partyColor {
    switch (party) {
      case 'Republican':
        return const Color(0xFFEF4444);
      case 'Democratic':
        return const Color(0xFF3B82F6);
      case 'Independent':
        return const Color(0xFF8B5CF6);
      default:
        return const Color(0xFF6B7280);
    }
  }

  String get districtLabel => '$chamberName District $district';

  // Extras getters (scrapers have written both 'hometown' and 'homeTown')
  String? get room => _extraText('room');
  String? get gender => _extraText('gender');
  String? get hometown => _extraText('hometown') ?? _extraText('homeTown');
  String? get legislativeAssistant => _extraText('legislative_assistant');

  List<String> get counties {
    final value = extras?['counties'];
    if (value is List) {
      return value.map((c) => c.toString()).where((c) => c.isNotEmpty).toList();
    }
    final text = _extraText('counties_text') ?? (value is String ? value : null);
    if (text == null) return const [];
    return text.split(',').map((c) => c.trim()).where((c) => c.isNotEmpty).toList();
  }

  String? _extraText(String key) {
    final value = extras?[key];
    if (value == null) return null;
    final text = value.toString().trim();
    return text.isEmpty ? null : text;
  }

  /// Launchable URL for each profile link this legislator has, in display
  /// order. Handles and URLs are both accepted (see [ProfileLink.url]).
  Map<ProfileLink, String> get profileLinks {
    final raw = <ProfileLink, String?>{
      ProfileLink.website: websiteUrl,
      ProfileLink.ballotpedia: ballotpediaUrl,
      ProfileLink.twitter: twitter,
      ProfileLink.facebook: facebook,
      ProfileLink.instagram: instagram,
      ProfileLink.linkedin: linkedin,
      ProfileLink.bluesky: bluesky,
      ProfileLink.tiktok: tiktok,
      ProfileLink.youtube: youtube,
    };
    return {
      for (final entry in raw.entries)
        if (entry.key.url(entry.value) case final url?) entry.key: url,
    };
  }

  /// Public URL for the legislator's photo: the `legislator-photos` storage
  /// object when [photoStoragePath] is set, otherwise [photoUrl].
  String? getPhotoPublicUrl() {
    final path = photoStoragePath?.trim();
    if (path != null && path.isNotEmpty) {
      try {
        return Supabase.instance.client.storage
            .from('legislator-photos')
            .getPublicUrl(path);
      } catch (_) {
        // Supabase not initialized; photo_url carries the same public URL.
      }
    }
    final url = photoUrl?.trim();
    return url == null || url.isEmpty ? null : url;
  }

  /// Get initials for avatar fallback
  String get initials {
    if (firstName != null && lastName != null) {
      return '${firstName![0]}${lastName![0]}'.toUpperCase();
    }
    if (name.contains(' ')) {
      final parts = name.split(' ');
      return '${parts.first[0]}${parts.last[0]}'.toUpperCase();
    }
    return name.isNotEmpty ? name[0].toUpperCase() : '?';
  }
}

/// One committee assignment from the `committees` jsonb array.
class LegislatorCommittee {
  final String name;
  final String? role;
  final String? chamber;
  final String? url;
  final String? session;

  const LegislatorCommittee({
    required this.name,
    this.role,
    this.chamber,
    this.url,
    this.session,
  });

  /// Parses the jsonb array, skipping entries without a name. Plain strings
  /// are accepted as name-only entries.
  static List<LegislatorCommittee> listFromJson(dynamic value) {
    if (value is! List) return const [];
    final result = <LegislatorCommittee>[];
    for (final item in value) {
      if (item is String && item.trim().isNotEmpty) {
        result.add(LegislatorCommittee(name: item.trim()));
      } else if (item is Map) {
        final name = item['name']?.toString().trim();
        if (name == null || name.isEmpty) continue;
        String? text(String key) {
          final v = item[key]?.toString().trim();
          return v == null || v.isEmpty ? null : v;
        }

        result.add(LegislatorCommittee(
          name: name,
          role: text('role'),
          chamber: text('chamber'),
          url: text('url'),
          session: text('session'),
        ));
      }
    }
    return result;
  }

  /// Leadership roles ('Chair', 'Vice-Chair', 'Ranking Minority Member')
  /// rather than plain membership.
  bool get isLeadership {
    final r = role?.toLowerCase();
    return r != null && r != 'member';
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        if (role != null) 'role': role,
        if (chamber != null) 'chamber': chamber,
        if (url != null) 'url': url,
        if (session != null) 'session': session,
      };
}
