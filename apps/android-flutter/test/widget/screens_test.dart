// Widget tests of the real screens at phone width. Layout overflows are reported as test
// failures by flutter_test, so these also cover PS-039.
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
import 'package:peerscribe_mobile/ui/forms/clinical_forms.dart';
import 'package:peerscribe_mobile/ui/home_screen.dart';
import 'package:peerscribe_mobile/ui/theme.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> settle(WidgetTester t, [int ms = 400]) async {
  await t.runAsync(() => Future<void>.delayed(Duration(milliseconds: ms)));
  await t.pump();
  await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
  await t.pump();
}

/// Lets real (sqflite ffi) I/O complete until [finder] shows up, or fails after ~5 s.
Future<void> settleUntil(WidgetTester t, Finder finder) async {
  for (var i = 0; i < 50; i++) {
    await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await t.pump();
    if (finder.evaluate().isNotEmpty) return;
  }
}

Widget app(Widget home) => MaterialApp(theme: TacticalTheme.themeData, home: home);

void main() {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('ps_widget_');
    final db = DatabaseHelper();
    await db.close();
    db.setDatabasePath('${tmp.path}${Platform.pathSeparator}w.db');
    await db.initDatabase();
    await NodeIdentity().init(store: InMemoryIdentityKeyStore());
    AppSettings().resetForTest(mode: DutyMode.dormant); // no sockets in widget tests
  });

  tearDown(() async {
    await DatabaseHelper().close();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  Future<void> phone(WidgetTester t) async {
    t.view.physicalSize = const Size(360 * 3, 780 * 3);
    t.view.devicePixelRatio = 3;
    addTearDown(t.view.reset);
  }

  testWidgets('home lists stored casualties and search filters them', (t) async {
    await phone(t);
    late String a;
    await t.runAsync(() async {
      a = await PatientRepository().createPatient();
      await PatientRepository().createPatient();
      await EventFactory().record(entityId: a, eventType: 'OBSERVATION_RECORDED', payload: {'text': 'open femur fracture'});
    });
    await t.pumpWidget(app(const HomeScreen()));
    await settleUntil(t, find.textContaining('CASUALTIES (2)'));

    expect(find.textContaining('CASUALTIES (2)'), findsOneWidget);
    await t.enterText(find.byKey(const Key('patient_search')), 'femur');
    await t.pump();
    expect(find.textContaining('CASUALTIES (1 of 2)'), findsOneWidget);
    expect(find.byKey(Key('patient_$a')), findsOneWidget);
    await t.enterText(find.byKey(const Key('patient_search')), 'nothing-matches');
    await t.pump();
    expect(find.textContaining('No casualty matches'), findsOneWidget);
  });

  testWidgets('dossier renders every section at 360 dp and shows a resolvable conflict banner', (t) async {
    await phone(t);
    late String p;
    await t.runAsync(() async {
      p = await PatientRepository().createPatient();
      final f = EventFactory();
      // Local GREEN, plus a concurrent RED from another (signed) node that never saw it.
      final other = NodeIdentity.isolated();
      await other.init(store: InMemoryIdentityKeyStore());
      final created = (await DatabaseHelper().getEventsForPatient(p)).single;
      await f.record(entityId: p, eventType: 'TRIAGE_STATUS_CHANGED', payload: {'triage_category': 'GREEN', 'rationale': 'walking'});
      final red = await EventSigner.sign(
          PeerScribeEvent(
            eventId: 'evt_remote_red_0001',
            operationId: created.operationId,
            entityId: p,
            eventType: 'TRIAGE_STATUS_CHANGED',
            actorId: other.nodeId,
            actorRole: 'MEDICAL_RESPONDER',
            actorSequence: 1,
            lamportTimestamp: 2,
            causalContext: {created.actorId: created.actorSequence},
            occurredAtUtc: DateTime.now().toUtc().toIso8601String(),
            payload: {'triage_category': 'RED', 'rationale': 'RR 36'},
          ),
          identity: other);
      await DatabaseHelper().insertEvent(red);
      await f.record(entityId: p, eventType: 'VITALS_RECORDED', payload: {'heart_rate': 120, 'systolic_bp': 90, 'diastolic_bp': 60});
      await f.record(entityId: p, eventType: 'ALLERGY_RECORDED', payload: {'allergy': 'Penicillin'});
    });

    await t.pumpWidget(app(CasualtyDossierScreen(patientId: p)));
    await settle(t);

    expect(find.byKey(const Key('conflict_banner')), findsOneWidget);
    expect(find.byKey(const Key('resolve_button')), findsOneWidget);
    expect(find.textContaining('GREEN vs RED'), findsWidgets);
    for (final k in ['act_triage', 'act_vitals', 'act_note', 'act_meds', 'act_photo', 'act_location']) {
      expect(find.byKey(Key(k)), findsOneWidget);
    }
    await t.scrollUntilVisible(find.text('Penicillin'), 200);
    expect(find.textContaining('HR 120'), findsOneWidget);
  });

  testWidgets('triage form requires a respiratory rate and returns RED for RR 36', (t) async {
    await phone(t);
    Map<String, dynamic>? result;
    await t.pumpWidget(app(Builder(
      builder: (ctx) => Scaffold(
        body: Center(
          child: ElevatedButton(
            onPressed: () async => result = await showTriageForm(ctx),
            child: const Text('open'),
          ),
        ),
      ),
    )));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();

    await t.ensureVisible(find.byKey(const Key('triage_submit')));
    await t.tap(find.byKey(const Key('triage_submit')));
    await t.pump();
    expect(find.byKey(const Key('form_error')), findsWidgets);
    expect(result, isNull);

    await t.enterText(find.byKey(const Key('triage_rr')), '36');
    await t.ensureVisible(find.byKey(const Key('triage_submit')));
    await t.tap(find.byKey(const Key('triage_submit')));
    await t.pumpAndSettle();
    expect(result?['triage_category'], 'RED');
    expect(result?['inputs']['respiratory_rate'], 36);
  });

  testWidgets('apnoeic adult: airway question changes BLACK to RED', (t) async {
    await phone(t);
    Map<String, dynamic>? result;
    await t.pumpWidget(app(Builder(
      builder: (ctx) => Scaffold(
        body: ElevatedButton(onPressed: () async => result = await showTriageForm(ctx), child: const Text('open')),
      ),
    )));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    await t.tap(find.byKey(const Key('triage_breathing')));
    await t.pump();
    expect(find.byKey(const Key('triage_airway')), findsOneWidget);
    await t.tap(find.byKey(const Key('triage_airway')));
    await t.pump();
    await t.ensureVisible(find.byKey(const Key('triage_submit')));
    await t.tap(find.byKey(const Key('triage_submit')));
    await t.pumpAndSettle();
    expect(result?['triage_category'], 'RED');
  });
}
