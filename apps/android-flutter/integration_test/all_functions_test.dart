// Drives the REAL app (real bootstrap, real window) through every user-facing function and
// fails on any exception or layout overflow. Runs on Windows or an Android device:
//   flutter test integration_test/all_functions_test.dart -d windows
//   flutter test integration_test/all_functions_test.dart -d <android-device-id>
// Uses a temporary database and a throw-away identity, so real app data is untouched.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:peerscribe_mobile/core/identity/node_identity.dart';
import 'package:peerscribe_mobile/core/settings/app_settings.dart';
import 'package:peerscribe_mobile/core/storage/database_helper.dart';
import 'package:peerscribe_mobile/main.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Pumps frames for [ms] of real time (screens with periodic timers never "settle").
Future<void> waitFor(WidgetTester t, Finder f, {int ms = 8000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (DateTime.now().isBefore(end)) {
    await t.pump(const Duration(milliseconds: 100));
    if (f.evaluate().isNotEmpty) return;
  }
  expect(f, findsWidgets, reason: 'timed out waiting');
}

/// Like a user: scroll the screen to the top, then down until [f] is visible.
Future<void> seek(WidgetTester t, Finder f) async {
  await pumpFor(t, 400);
  if (f.evaluate().isNotEmpty) return;
  final list = find.byType(Scrollable).first;
  for (var i = 0; i < 12; i++) {
    await t.drag(list, const Offset(0, 600), warnIfMissed: false);
    await t.pump(const Duration(milliseconds: 100));
  }
  for (var i = 0; i < 40 && f.evaluate().isEmpty; i++) {
    await t.drag(list, const Offset(0, -250), warnIfMissed: false);
    await pumpFor(t, 150);
  }
  expect(f, findsWidgets, reason: 'not found after scrolling');
}

Future<void> pumpFor(WidgetTester t, int ms) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (DateTime.now().isBefore(end)) {
    await t.pump(const Duration(milliseconds: 100));
  }
}

/// Scrolls the field into view and types into it (typing into an off-screen field would land
/// in whichever field still has focus).
Future<void> type(WidgetTester t, Finder f, String text) async {
  await t.ensureVisible(f.first);
  await t.pump(const Duration(milliseconds: 200));
  await t.tap(f.first, warnIfMissed: false);
  await t.pump(const Duration(milliseconds: 100));
  await t.enterText(f.first, text);
  await t.pump(const Duration(milliseconds: 200));
}

Future<void> tap(WidgetTester t, Finder f) async {
  await t.ensureVisible(f.first);
  await t.pump(const Duration(milliseconds: 200));
  await t.tap(f.first, warnIfMissed: false);
  await pumpFor(t, 600);
}

Future<void> back(WidgetTester t) async {
  await t.pageBack();
  await pumpFor(t, 800);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('every function of the app runs without errors', (t) async {
    // Isolated data for the test run.
    final tmp = await Directory.systemTemp.createTemp('peerscribe_it_');
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }
    DatabaseHelper().setDatabasePath('${tmp.path}${Platform.pathSeparator}it.db');
    await NodeIdentity().init(store: InMemoryIdentityKeyStore());

    // Test casualties must never be uploaded to the public internet relays: internet sync off
    // for this run (in memory only; the user's saved setting is untouched).
    AppSettings().resetForTest(internetSync: false);
    final who = 'IT Person ${DateTime.now().millisecondsSinceEpoch}';
    await t.pumpWidget(const PeerScribeApp());
    await waitFor(t, find.byKey(const Key('new_casualty')));
    expect(find.byKey(const Key('role_badge')), findsOneWidget);
    expect(find.text('FIELD'), findsOneWidget);

    // --- New casualty -> casualty screen with header
    await tap(t, find.byKey(const Key('new_casualty')));
    await waitFor(t, find.byKey(const Key('casualty_header')));

    // Details
    await tap(t, find.byKey(const Key('act_details')));
    await type(t, find.byKey(const Key('field_name')), who);
    await type(t, find.byKey(const Key('field_estimated_age')), '40');
    await type(t, find.byKey(const Key('field_sex')), 'M');
    await tap(t, find.byKey(const Key('text_form_submit')));
    await pumpFor(t, 800);
    await seek(t, find.textContaining(who));

    // Rename the casualty title after creation
    await seek(t, find.byKey(const Key('rename_title')));
    await tap(t, find.byKey(const Key('rename_title')));
    await type(t, find.byKey(const Key('rename_field')), '$who title');
    await tap(t, find.byKey(const Key('rename_save')));
    await pumpFor(t, 800);
    await seek(t, find.text('$who title'));

    // START triage: validation, then RR 36 -> RED · IMMEDIATE
    await tap(t, find.byKey(const Key('act_triage')));
    await tap(t, find.byKey(const Key('triage_submit')));
    expect(find.byKey(const Key('form_error')), findsWidgets);
    await type(t, find.byKey(const Key('triage_rr')), '36');
    await tap(t, find.byKey(const Key('triage_submit')));
    await pumpFor(t, 800);
    await seek(t, find.text('RED · IMMEDIATE'));

    // Vitals: invalid then valid
    await tap(t, find.byKey(const Key('act_vitals')));
    await type(t, find.byKey(const Key('vital_spo2_percent')), '150');
    await tap(t, find.byKey(const Key('vitals_submit')));
    expect(find.byKey(const Key('form_error')), findsWidgets);
    await type(t, find.byKey(const Key('vital_spo2_percent')), '94');
    await type(t, find.byKey(const Key('vital_heart_rate')), '118');
    await tap(t, find.byKey(const Key('vitals_submit')));
    await pumpFor(t, 800);
    await seek(t, find.textContaining('HR 118'));

    // Voice note (typed here; the extractor works the same on dictated text)
    await tap(t, find.byKey(const Key('act_note')));
    await t.enterText(find.byKey(const Key('observation_text')),
        'respiratory rate twenty eight, pulse 110, allergic to penicillin, laceration left forearm');
    await pumpFor(t, 500);
    expect(find.byKey(const Key('voice_extraction')), findsOneWidget);
    expect(find.text('RR 28'), findsOneWidget);
    await tap(t, find.byKey(const Key('observation_submit')));
    await pumpFor(t, 800);
    await seek(t, find.text('penicillin'));

    // Allergy + injury forms
    await tap(t, find.byKey(const Key('act_allergy')));
    await type(t, find.byKey(const Key('field_allergy')), 'Latex');
    await tap(t, find.byKey(const Key('text_form_submit')));
    await pumpFor(t, 800);
    await seek(t, find.text('Latex'));
    await tap(t, find.byKey(const Key('act_injury')));
    await type(t, find.byKey(const Key('field_body_region')), 'Head');
    await type(t, find.byKey(const Key('field_description')), 'Scalp wound');
    await tap(t, find.byKey(const Key('text_form_submit')));
    await pumpFor(t, 800);
    await seek(t, find.textContaining('Scalp wound'));

    // Medication: allergy conflict warning appears; cancel it
    await tap(t, find.byKey(const Key('act_meds')));
    await type(t, find.byKey(const Key('med_drug')), 'Amoxicillin');
    await type(t, find.byKey(const Key('med_dose')), '500 mg');
    await tap(t, find.byKey(const Key('med_submit')));
    await waitFor(t, find.text('ALLERGY CONFLICT'));
    await tap(t, find.text('CANCEL'));

    // Location / vault: must answer with a message, never crash or invent data
    await tap(t, find.byKey(const Key('act_location')));
    await pumpFor(t, 2500);
    await tap(t, find.byKey(const Key('act_vault')));
    await pumpFor(t, 1500);

    // Photo: caption dialog opens; cancel (file/camera pickers are OS windows)
    await tap(t, find.byKey(const Key('act_photo')));
    await waitFor(t, find.text('Photo caption'));
    await tap(t, find.text('CANCEL'));

    // Search-area screen
    await tap(t, find.byTooltip('Search area'));
    await pumpFor(t, 800);
    await back(t);

    // --- Home: sections + search
    await back(t);
    await waitFor(t, find.byKey(const Key('section_created')));
    // The casualty is either still queued ("created here") or was already delivered to another
    // PeerScribe on the network by the 30 s auto sync ("passed on").
    final created = find.text('CREATED HERE (1)').evaluate().isNotEmpty;
    final passed = find.text('PASSED ON (1)').evaluate().isNotEmpty;
    // ignore: avoid_print
    print('RESULT home section: ${created ? 'CREATED HERE' : passed ? 'PASSED ON (auto-synced to another device)' : 'none'}');
    expect(created || passed, isTrue);
    await t.enterText(find.byKey(const Key('patient_search')), who);
    await pumpFor(t, 400);
    expect(find.textContaining('CASUALTIES (1 of '), findsOneWidget);
    await t.enterText(find.byKey(const Key('patient_search')), '');
    await pumpFor(t, 400);

    // Role picker
    await tap(t, find.byKey(const Key('role_badge')));
    await tap(t, find.text('COORDINATOR').last);
    expect(AppSettings().role.name, 'coordinator');

    // Database Sync screen
    await tap(t, find.byKey(const Key('database_sync')));
    await waitFor(t, find.byKey(const Key('sync_all_now')));
    await tap(t, find.byKey(const Key('sync_all_now')));
    await pumpFor(t, 3000);
    await back(t);

    // Devices & Sync screen
    await tap(t, find.text('DEVICES & SYNC'));
    await waitFor(t, find.byKey(const Key('auto_connect')));
    await pumpFor(t, 1000);
    await back(t);

    // Settings
    await tap(t, find.byTooltip('Settings'));
    await pumpFor(t, 1500);
    expect(find.text('RESPONDER ROLE'), findsOneWidget);
    await seek(t, find.byKey(const Key('internet_status')));
    expect(find.text('Internet sync is off'), findsOneWidget);
    await back(t);

    // Duty mode: DORMANT then FIELD
    await tap(t, find.text('FIELD'));
    await tap(t, find.text('DORMANT (all radios off)'));
    await pumpFor(t, 1500);
    expect(AppSettings().mode, DutyMode.dormant);
    await tap(t, find.text('DORMANT'));
    await tap(t, find.text('FIELD (networking on)'));
    await pumpFor(t, 1500);
    expect(AppSettings().mode, DutyMode.field);

    // Everything was stored durably and signed by this device.
    final events = await DatabaseHelper().getAllEvents();
    expect(events.length, greaterThanOrEqualTo(9));
    expect(events.every((e) => e.signature != null && e.actorId == NodeIdentity().nodeId), isTrue);
  }, timeout: const Timeout(Duration(minutes: 5)));
}
