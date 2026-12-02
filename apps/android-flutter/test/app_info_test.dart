import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:peerscribe_mobile/core/app_info.dart';

void main() {
  test('displayed app version matches pubspec version (PS-037)', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final m = RegExp(r'^version:\s*([0-9.]+)\+', multiLine: true).firstMatch(pubspec);
    expect(m, isNotNull);
    expect(appVersion, m!.group(1));
  });
}
