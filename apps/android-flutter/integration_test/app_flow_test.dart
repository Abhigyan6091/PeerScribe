// On-device end-to-end flow. Requires an Android device or emulator:
//   flutter test integration_test/app_flow_test.dart -d <device-id>
// Uses the real app bootstrap (secure storage identity, SQLite, platform channels).
// Run on a test device only: it creates casualty records in the app's database.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:peerscribe_mobile/core/identity/node_identity.dart';
import 'package:peerscribe_mobile/core/storage/database_helper.dart';
import 'package:peerscribe_mobile/main.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('launch -> new casualty -> START triage -> vitals -> persisted and signed', (tester) async {
    await tester.pumpWidget(const PeerScribeApp());
    await tester.pumpAndSettle(const Duration(seconds: 3));

    expect(NodeIdentity().isInitialized, isTrue);
    expect(NodeIdentity().nodeId, startsWith('node_'));
    expect(NodeIdentity().nodeId, isNot('node_mobile_flutter'));

    final before = await DatabaseHelper().getEventCount();
    await tester.tap(find.byKey(const Key('new_casualty')));
    await tester.pumpAndSettle(const Duration(seconds: 2));
    expect(find.byKey(const Key('triage_label')), findsOneWidget);

    await tester.tap(find.byKey(const Key('act_triage')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('triage_rr')), '36');
    await tester.ensureVisible(find.byKey(const Key('triage_submit')));
    await tester.tap(find.byKey(const Key('triage_submit')));
    await tester.pumpAndSettle(const Duration(seconds: 2));
    expect(find.text('RED'), findsWidgets);

    await tester.tap(find.byKey(const Key('act_vitals')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('vital_heart_rate')), '118');
    await tester.ensureVisible(find.byKey(const Key('vitals_submit')));
    await tester.tap(find.byKey(const Key('vitals_submit')));
    await tester.pumpAndSettle(const Duration(seconds: 2));

    final events = await DatabaseHelper().getAllEvents();
    expect(events.length, before + 3);
    final mine = events.skip(before);
    expect(mine.every((e) => e.actorId == NodeIdentity().nodeId), isTrue);
    expect(mine.every((e) => e.signature != null), isTrue);
    expect(await DatabaseHelper().getJournalMode(), 'wal');
  });
}
