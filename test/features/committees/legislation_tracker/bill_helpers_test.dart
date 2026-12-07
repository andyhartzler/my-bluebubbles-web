import 'package:bluebubbles/features/committees/legislation_tracker/utils/bill_helpers.dart';
import 'package:bluebubbles/features/committees/legislation_tracker/utils/legislation_constants.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('session constants', () {
    test('2027 is current and 2026 is still selectable', () {
      expect(LegislationConstants.currentSession, '2027');
      expect(LegislationConstants.availableSessions.first, '2027');
      expect(LegislationConstants.availableSessions, contains('2026'));
    });
  });

  group('BillHelpers.legislatureUrl', () {
    test('prefers an official source URL', () {
      const senate =
          'https://www.senate.mo.gov/BillTracking/Bills/BillInformation?year=2027&billid=367';
      expect(
        BillHelpers.legislatureUrl(
          billIdentifier: 'SB 12',
          session: '2027',
          chamber: 'upper',
          sources: const [
            {'url': 'https://openstates.org/mo/bills/2027/SB12/'},
            {'url': senate},
          ],
        ),
        senate,
      );
    });

    test('builds House URLs for the bill session', () {
      expect(
        BillHelpers.legislatureUrl(billIdentifier: 'HB 31', session: '2027', chamber: 'lower'),
        'https://www.house.mo.gov/BillContent.aspx?bill=HB31&year=2027&code=R&style=new',
      );
      expect(
        BillHelpers.legislatureUrl(billIdentifier: 'hb 5', session: '2026'),
        'https://www.house.mo.gov/BillContent.aspx?bill=HB5&year=2026&code=R&style=new',
      );
    });

    test('special sessions carry their suffix', () {
      expect(
        BillHelpers.legislatureUrl(billIdentifier: 'HB 1', session: '2026S1'),
        'https://www.house.mo.gov/BillContent.aspx?bill=HB1&year=2026&code=S1&style=new',
      );
    });

    test('Senate bills fall back to the session bill list', () {
      expect(
        BillHelpers.legislatureUrl(billIdentifier: 'SB 12', session: '2027'),
        'https://www.senate.mo.gov/BillTracking/Bills/BillList?year=2027&session=R',
      );
      expect(
        BillHelpers.legislatureUrl(billIdentifier: 'HB 12', session: '2026', chamber: 'upper'),
        'https://www.senate.mo.gov/BillTracking/Bills/BillList?year=2026&session=R',
      );
    });
  });

  group('party helpers', () {
    test('normalize party spellings', () {
      expect(BillHelpers.getPartyAbbreviation('Democrat'), 'D');
      expect(BillHelpers.getPartyAbbreviation('Republican'), 'R');
      expect(BillHelpers.getPartyAbbreviation(null), '?');
      expect(BillHelpers.getPartyColor('Democrat'),
          LegislationConstants.partyColors['Democratic']);
      expect(BillHelpers.getPartyColor('Green'), LegislationConstants.partyColors['Other']);
    });
  });
}
