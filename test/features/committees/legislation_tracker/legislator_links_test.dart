import 'package:bluebubbles/features/committees/legislation_tracker/utils/legislator_links.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('normalizeParty', () {
    test('maps Democratic variants', () {
      for (final v in ['D', 'dem', 'Democrat', 'Democratic', ' democratic ']) {
        expect(normalizeParty(v), 'Democratic', reason: v);
      }
    });

    test('maps Republican variants', () {
      for (final v in ['R', 'Rep', 'GOP', 'republican']) {
        expect(normalizeParty(v), 'Republican', reason: v);
      }
    });

    test('maps Independent variants', () {
      for (final v in ['I', 'ind', 'Independent']) {
        expect(normalizeParty(v), 'Independent', reason: v);
      }
    });

    test('passes other parties through trimmed, empty to null', () {
      expect(normalizeParty(' Libertarian '), 'Libertarian');
      expect(normalizeParty(''), isNull);
      expect(normalizeParty('   '), isNull);
      expect(normalizeParty(null), isNull);
    });
  });

  group('ProfileLink.url', () {
    test('empty values give null', () {
      for (final link in ProfileLink.values) {
        expect(link.url(null), isNull);
        expect(link.url(''), isNull);
        expect(link.url('  '), isNull);
        expect(link.url('@'), isNull);
      }
    });

    test('https URLs pass through unchanged, http is upgraded', () {
      for (final link in ProfileLink.values) {
        expect(link.url('https://example.com/a'), 'https://example.com/a');
        expect(link.url('http://example.com/a'), 'https://example.com/a');
      }
    });

    test('bare handles and @handles map to platform URLs', () {
      const expected = {
        ProfileLink.twitter: 'https://x.com/repsmith',
        ProfileLink.facebook: 'https://www.facebook.com/repsmith',
        ProfileLink.instagram: 'https://www.instagram.com/repsmith',
        ProfileLink.linkedin: 'https://www.linkedin.com/in/repsmith',
        ProfileLink.bluesky: 'https://bsky.app/profile/repsmith.bsky.social',
        ProfileLink.tiktok: 'https://www.tiktok.com/@repsmith',
        ProfileLink.youtube: 'https://www.youtube.com/@repsmith',
      };
      expected.forEach((link, url) {
        expect(link.url('repsmith'), url, reason: link.name);
        expect(link.url('@repsmith'), url, reason: '${link.name} @');
      });
    });

    test('bluesky keeps custom-domain handles', () {
      expect(ProfileLink.bluesky.url('@jane.example.org'),
          'https://bsky.app/profile/jane.example.org');
    });

    test('ballotpedia page names become underscored URLs', () {
      expect(ProfileLink.ballotpedia.url('Jane Smith (Missouri)'),
          'https://ballotpedia.org/Jane_Smith_(Missouri)');
    });

    test('scheme-less platform URLs get https', () {
      expect(ProfileLink.twitter.url('twitter.com/repsmith'),
          'https://twitter.com/repsmith');
      expect(ProfileLink.twitter.url('x.com/repsmith'), 'https://x.com/repsmith');
      expect(ProfileLink.facebook.url('www.facebook.com/repsmith'),
          'https://www.facebook.com/repsmith');
      expect(ProfileLink.ballotpedia.url('ballotpedia.org/Jane_Smith'),
          'https://ballotpedia.org/Jane_Smith');
      expect(ProfileLink.youtube.url('youtube.com/@repsmith'),
          'https://youtube.com/@repsmith');
    });

    test('scheme-less websites get https', () {
      expect(ProfileLink.website.url('janesmith.com'), 'https://janesmith.com');
      expect(ProfileLink.website.url('www.janesmith.com/about'),
          'https://www.janesmith.com/about');
    });
  });
}
