import 'package:bluebubbles/features/committees/legislation_tracker/models/legislator.dart';
import 'package:bluebubbles/features/committees/legislation_tracker/utils/legislator_links.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _row([Map<String, dynamic> overrides = const {}]) => {
      'id': 'leg-1',
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-12-01T00:00:00Z',
      'name': 'Jane Smith',
      'first_name': 'Jane',
      'last_name': 'Smith',
      'chamber': 'lower',
      'district': '42',
      ...overrides,
    };

void main() {
  group('Legislator.fromJson', () {
    test('parses every profile column', () {
      final l = Legislator.fromJson(_row({
        'party': 'Democrat',
        'leadership_role': 'Minority Floor Leader',
        'photo_url': 'https://house.mo.gov/photo.jpg',
        'capitol_email': 'jane@house.mo.gov',
        'capitol_phone': '573-751-0000',
        'office_hours': 'M-F 8-5',
        'district_address': '1 Main St',
        'district_phone': '816-555-0100',
        'website_url': 'janesmith.com',
        'ballotpedia_url': 'https://ballotpedia.org/Jane_Smith',
        'twitter': '@janesmith',
        'facebook': 'janesmithmo',
        'instagram': 'janesmith',
        'linkedin': 'janesmith',
        'bluesky': 'janesmith.bsky.social',
        'tiktok': 'janesmith',
        'youtube': 'janesmith',
        'term_start_date': '2027-01-06',
        'term_end_date': '2029-01-03',
        'session_term': '104th',
        'first_elected_year': 2022,
        'is_current': false,
        'committees': [
          {'name': 'Budget', 'role': 'Ranking Member', 'session': '2027'},
        ],
        'extras': {'room': '101B'},
      }));

      expect(l.party, 'Democratic');
      expect(l.partyAbbr, 'D');
      expect(l.leadershipRole, 'Minority Floor Leader');
      expect(l.officeHours, 'M-F 8-5');
      expect(l.districtAddress, '1 Main St');
      expect(l.districtPhone, '816-555-0100');
      expect(l.termStartDate, DateTime(2027, 1, 6));
      expect(l.termEndDate, DateTime(2029, 1, 3));
      expect(l.sessionTerm, '104th');
      expect(l.firstElectedYear, 2022);
      expect(l.isCurrent, isFalse);
      expect(l.room, '101B');
      expect(l.committees.single.name, 'Budget');
      expect(l.committees.single.role, 'Ranking Member');
      expect(l.committees.single.isLeadership, isTrue);
    });

    test('defaults: current, no committees, null party', () {
      final l = Legislator.fromJson(_row());
      expect(l.isCurrent, isTrue);
      expect(l.committees, isEmpty);
      expect(l.party, isNull);
      expect(l.partyAbbr, '?');
      expect(l.profileLinks, isEmpty);
    });

    test('toJson round-trips and has no legislature_member_id', () {
      final l = Legislator.fromJson(_row({
        'party': 'R',
        'bluesky': 'x',
        'committees': ['Rules'],
      }));
      final json = l.toJson();
      expect(json.containsKey('legislature_member_id'), isFalse);
      expect(json['party'], 'Republican');
      expect(json['bluesky'], 'x');
      expect(json['committees'], [
        {'name': 'Rules'},
      ]);
      final again = Legislator.fromJson(json);
      expect(again.committees.single.name, 'Rules');
      expect(again.party, 'Republican');
    });
  });

  group('LegislatorCommittee.listFromJson', () {
    test('accepts maps and strings, skips nameless entries', () {
      final list = LegislatorCommittee.listFromJson([
        {'name': ' Judiciary ', 'role': 'Member', 'url': 'https://house.mo.gov/c'},
        'Rules',
        {'role': 'Chair'},
        {'name': ''},
        '  ',
        42,
      ]);
      expect(list.map((c) => c.name), ['Judiciary', 'Rules']);
      expect(list.first.url, 'https://house.mo.gov/c');
      expect(list.first.isLeadership, isFalse);
      expect(list.last.isLeadership, isFalse);
    });

    test('non-list input gives an empty list', () {
      expect(LegislatorCommittee.listFromJson(null), isEmpty);
      expect(LegislatorCommittee.listFromJson({'name': 'x'}), isEmpty);
    });
  });

  group('extras', () {
    test('hometown reads either spelling', () {
      expect(Legislator.fromJson(_row({'extras': {'hometown': 'Columbia'}})).hometown,
          'Columbia');
      expect(Legislator.fromJson(_row({'extras': {'homeTown': 'Joplin'}})).hometown,
          'Joplin');
      expect(Legislator.fromJson(_row()).hometown, isNull);
    });

    test('counties from list or counties_text', () {
      expect(
          Legislator.fromJson(_row({
            'extras': {'counties': ['Boone', 'Howard']}
          })).counties,
          ['Boone', 'Howard']);
      expect(
          Legislator.fromJson(_row({
            'extras': {'counties_text': 'Boone, Howard ,'}
          })).counties,
          ['Boone', 'Howard']);
      expect(Legislator.fromJson(_row()).counties, isEmpty);
    });

    test('legislative assistant', () {
      expect(
          Legislator.fromJson(_row({
            'extras': {'legislative_assistant': 'Pat Doe'}
          })).legislativeAssistant,
          'Pat Doe');
    });
  });

  group('profileLinks', () {
    test('normalizes handles, in display order, independent of capitol contact', () {
      final l = Legislator.fromJson(_row({
        'youtube': '@janesmith',
        'twitter': 'janesmith',
        'website_url': 'janesmith.com',
        'linkedin': '',
      }));
      expect(l.capitolEmail, isNull);
      expect(l.capitolPhone, isNull);
      expect(l.profileLinks.keys,
          [ProfileLink.website, ProfileLink.twitter, ProfileLink.youtube]);
      expect(l.profileLinks[ProfileLink.website], 'https://janesmith.com');
      expect(l.profileLinks[ProfileLink.twitter], 'https://x.com/janesmith');
      expect(l.profileLinks[ProfileLink.youtube], 'https://www.youtube.com/@janesmith');
    });
  });

  group('getPhotoPublicUrl', () {
    test('falls back to photo_url without a storage path', () {
      final l = Legislator.fromJson(_row({'photo_url': ' https://x/p.jpg '}));
      expect(l.getPhotoPublicUrl(), 'https://x/p.jpg');
    });

    test('falls back to photo_url when storage is unavailable', () {
      final l = Legislator.fromJson(_row({
        'photo_storage_path': 'house/42.jpg',
        'photo_url': 'https://x/p.jpg',
      }));
      expect(l.getPhotoPublicUrl(), 'https://x/p.jpg');
    });

    test('null when neither is set', () {
      expect(Legislator.fromJson(_row()).getPhotoPublicUrl(), isNull);
      expect(
          Legislator.fromJson(_row({'photo_url': '', 'photo_storage_path': ''}))
              .getPhotoPublicUrl(),
          isNull);
    });
  });
}
