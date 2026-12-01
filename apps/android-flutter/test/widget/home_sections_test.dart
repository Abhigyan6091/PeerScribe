// Home sections (created / received / passed on), triage labels, casualty header and the
// Database Sync screen, at phone width.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/clinical/patient_repository.dart';
import 'package:peerscribe_mobile/core/identity/node_identity.dart';
import 'package:peerscribe_mobile/core/protocol/event_factory.dart';
import 'package:peerscribe_mobile/core/protocol/event_model.dart';
import 'package:peerscribe_mobile/core/protocol/event_signing.dart';
import 'package:peerscribe_mobile/core/settings/app_settings.dart';
import 'package:peerscribe_mobile/core/storage/database_helper.dart';
import 'package:peerscribe_mobile/ui/casualty_dossier.dart';
import 'package:peerscribe_mobile/ui/database_sync_screen.dart';
import 'package:peerscribe_mobile/ui/home_screen.dart';
import 'package:peerscribe_mobile/ui/theme.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> settleUntil(WidgetTester t, Finder finder) async {
  for (var i = 0; i < 50; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await t.pump();
    if (finder.evaluate().isNotEmpty) return;
  }
}

Finder titleIs(String v) =>
    find.byWidgetPredicate((w) => w is Text && w.key == const Key('casualty_title') && w.data == v);

Widget app(Widget home) => MaterialApp(theme: TacticalTheme.themeData, home: home);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ps_sections_');
    final db = DatabaseHelper();
    await db.close();
    db.setDatabasePath('${tmp.path}${Platform.pathSeparator}s.db');
    await db.initDatabase();
    await NodeIdentity().init(store: InMemoryIdentityKeyStore());
    AppSettings().resetForTest(mode: DutyMode.dormant);
  });

  tearDown(() async {
    await DatabaseHelper().close();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<void> phone(WidgetTester t) async {
    t.view.physicalSize = const Size(360 * 3, 2000 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  /// One casualty of each kind: created here (queued), received from another phone, and
  /// created here then delivered (no longer queued).
  Future<(String, String, String)> seed() async {
    final created = await PatientRepository().createPatient();
    await EventFactory().record(entityId: created, eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'RED'});

    final other = NodeIdentity.isolated();
    await other.init(store: InMemoryIdentityKeyStore());
    const received = 'pt_received0000000000000000000001';
    final ev = await EventSigner.sign(
        PeerScribeEvent(
          eventId: 'evt_received_create_01',
          operationId: 'OP_MOBILE_TACTICAL_01',
          entityId: received,
          eventType: 'PATIENT_CREATED',
          actorId: other.nodeId,
          actorRole: 'MEDICAL_RESPONDER',
          actorSequence: 1,
          lamportTimestamp: 1,
          occurredAtUtc: DateTime.now().toUtc().toIso8601String(),
          payload: {'ephemeral_id': 'TAG-RECV-0001'},
        ),
        identity: other);
    await DatabaseHelper().insertEvent(ev);
    final yellow = await EventSigner.sign(
        PeerScribeEvent(
          eventId: 'evt_received_triage_01',
          operationId: 'OP_MOBILE_TACTICAL_01',
          entityId: received,
          eventType: 'TRIAGE_STATUS_CHANGED',
          actorId: other.nodeId,
          actorRole: 'MEDICAL_RESPONDER',
          actorSequence: 2,
          lamportTimestamp: 2,
          occurredAtUtc: DateTime.now().toUtc().toIso8601String(),
          payload: {'triage_category': 'YELLOW'},
        ),
        identity: other);
    await DatabaseHelper().insertEvent(yellow);

    final passed = await PatientRepository().createPatient();
    final passedEvents = await DatabaseHelper().getEventsForPatient(passed);
    await DatabaseHelper().acknowledgeOutboxEvents(passedEvents.map((e) => e.eventId).toList());
    return (created, received, passed);
  }

  testWidgets('home splits casualties into CREATED HERE / RECEIVED / PASSED ON with clear triage labels', (t) async {
    await phone(t);
    late (String, String, String) ids;
    await t.runAsync(() async => ids = await seed());
    await t.pumpWidget(app(const HomeScreen()));
    await settleUntil(t, find.byKey(const Key('section_created')));

    expect(find.text('CREATED HERE (1)'), findsOneWidget);
    expect(find.text('RECEIVED (1)'), findsOneWidget);
    expect(find.text('PASSED ON (1)'), findsOneWidget);

    // Order: created section contains the created casualty, etc.
    double y(Finder f) => t.getTopLeft(f).dy;
    expect(y(find.byKey(Key('patient_${ids.$1}'))), greaterThan(y(find.byKey(const Key('section_created')))));
    expect(y(find.byKey(Key('patient_${ids.$1}'))), lessThan(y(find.byKey(const Key('section_received')))));
    expect(y(find.byKey(Key('patient_${ids.$2}'))), greaterThan(y(find.byKey(const Key('section_received')))));
    expect(y(find.byKey(Key('patient_${ids.$2}'))), lessThan(y(find.byKey(const Key('section_passed')))));
    expect(y(find.byKey(Key('patient_${ids.$3}'))), greaterThan(y(find.byKey(const Key('section_passed')))));

    // RED and YELLOW carry their meaning in text, not only colour.
    expect(find.text('RED · IMMEDIATE'), findsOneWidget);
    expect(find.text('YELLOW · DELAYED'), findsOneWidget);
    expect(TacticalTheme.triageRed, isNot(TacticalTheme.triageYellow));

    // Role picker sits next to the duty-mode badge.
    expect(find.byKey(const Key('role_badge')), findsOneWidget);
    expect(find.text('MEDIC'), findsOneWidget);
  });

  testWidgets('casualty header shows triage band, tag, details and origin', (t) async {
    await phone(t);
    late String p;
    await t.runAsync(() async {
      p = await PatientRepository().createPatient();
      await EventFactory().record(entityId: p, eventType: 'PATIENT_UPDATED', payload: {'name': 'Ravi', 'estimated_age': '40', 'sex': 'M'});
      await EventFactory().record(entityId: p, eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'YELLOW'});
    });
    await t.pumpWidget(app(CasualtyDossierScreen(patientId: p)));
    await settleUntil(t, find.byKey(const Key('casualty_header')));
    expect(find.byKey(const Key('casualty_header')), findsOneWidget);
    expect(find.text('YELLOW · DELAYED'), findsOneWidget);
    expect(find.textContaining('Ravi'), findsWidgets);
    expect(find.textContaining('Created on this phone', findRichText: true), findsOneWidget);
    expect(find.byKey(const Key('act_note')), findsOneWidget);
    expect(find.text('VOICE NOTE'), findsOneWidget);
  });

  testWidgets('Database Sync screen shows record counts, queue and the SYNC ALL NOW button', (t) async {
    await phone(t);
    await t.runAsync(() async => seed());
    await t.pumpWidget(app(const DatabaseSyncScreen()));
    await settleUntil(t, find.text('3'));
    expect(find.descendant(of: find.byKey(const Key('db_patients')), matching: find.text('3')), findsOneWidget);
    expect(find.descendant(of: find.byKey(const Key('db_events')), matching: find.text('5')), findsOneWidget);
    // created(2 events) + received(2 events) still queued for relay; passed(1) acknowledged.
    expect(find.descendant(of: find.byKey(const Key('db_outbox')), matching: find.text('4')), findsOneWidget);
    expect(find.byKey(const Key('sync_all_now')), findsOneWidget);
    expect(find.textContaining('DORMANT'), findsOneWidget);
  });

  testWidgets('a casualty can be renamed after creation; title shows on its screen and in the list', (t) async {
    await phone(t);
    late String p;
    late String tag;
    await t.runAsync(() async {
      p = await PatientRepository().createPatient();
      tag = (await PatientRepository().load(p))!.ephemeralId;
    });
    await t.pumpWidget(app(CasualtyDossierScreen(patientId: p)));
    await settleUntil(t, find.byKey(const Key('rename_title')));

    // Empty title is rejected.
    await t.tap(find.byKey(const Key('rename_title')));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(const Key('rename_field')), '');
    await t.tap(find.byKey(const Key('rename_save')));
    await t.pump();
    expect(find.text('Enter a title'), findsOneWidget);

    await t.enterText(find.byKey(const Key('rename_field')), 'Bus crash – driver');
    await t.tap(find.byKey(const Key('rename_save')));
    await t.pump();
    await settleUntil(t, titleIs('Bus crash – driver'));
    expect((t.widget(find.byKey(const Key('casualty_title'))) as Text).data, 'Bus crash – driver');
    expect((t.widget(find.byKey(const Key('appbar_title'))) as Text).data, 'Bus crash – driver');
    expect(find.text(tag), findsOneWidget, reason: 'tag is kept under the title');

    // Rename again: latest title wins; stored as a signed, synced record.
    await t.tap(find.byKey(const Key('rename_title')));
    await t.pumpAndSettle();
    expect(find.text('Bus crash – driver'), findsWidgets, reason: 'dialog starts with the current title');
    await t.enterText(find.byKey(const Key('rename_field')), 'Driver, bus crash');
    await t.tap(find.byKey(const Key('rename_save')));
    await t.pump();
    await settleUntil(t, titleIs('Driver, bus crash'));
    late List<dynamic> renames;
    await t.runAsync(() async {
      renames = (await DatabaseHelper().getEventsForPatient(p)).where((e) => e.eventType == 'PATIENT_UPDATED').toList();
    });
    expect(renames, hasLength(2));
    expect(renames.every((e) => e.signature != null), isTrue);

    // Home list shows the new title.
    await t.pumpWidget(app(const HomeScreen()));
    await settleUntil(t, find.text('Driver, bus crash'));
    expect(find.text('Driver, bus crash'), findsOneWidget);
  });
}
