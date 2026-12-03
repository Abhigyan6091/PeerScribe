import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'core/gateway/internet_gateway.dart';
import 'core/identity/node_identity.dart';
import 'core/settings/app_settings.dart';
import 'core/storage/database_helper.dart';
import 'core/sync/network_controller.dart';
import 'ui/home_screen.dart';
import 'ui/theme.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      systemNavigationBarColor: TacticalTheme.surface,
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );
  runApp(const PeerScribeApp());
}

/// Startup order: database (and migrations) -> device identity -> settings -> networking.
Future<void> bootstrap() async {
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    // Same app on the laptop: SQLite through FFI (Android/iOS use the sqflite plugin).
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  await DatabaseHelper().getDatabase();
  await NodeIdentity().init();
  await AppSettings().load();
  await NetworkController().applyMode();
}

class PeerScribeApp extends StatelessWidget {
  final Future<void> Function() init;
  const PeerScribeApp({super.key, this.init = bootstrap});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PeerScribe',
      debugShowCheckedModeBanner: false,
      theme: TacticalTheme.themeData,
      home: _Bootstrap(init: init),
    );
  }
}

class _Bootstrap extends StatefulWidget {
  final Future<void> Function() init;
  const _Bootstrap({required this.init});
  @override
  State<_Bootstrap> createState() => _BootstrapState();
}

class _BootstrapState extends State<_Bootstrap> with WidgetsBindingObserver {
  late Future<void> _future = widget.init();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Trigger: the app is opened / brought back to the screen -> sync with nearby phones and the
  /// internet straight away.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    _future.then((_) {
      NetworkController().tick();
      InternetGateway().syncNow();
    }).catchError((_) {});
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<void>(
      future: _future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Scaffold(body: Center(child: CircularProgressIndicator()));
        }
        if (snap.hasError) {
          return Scaffold(
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.error_outline, color: TacticalTheme.triageRed, size: 48),
                  const SizedBox(height: 12),
                  const Text('PeerScribe could not start', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 8),
                  Text('Secure storage or the local database is unavailable (${snap.error.runtimeType}). '
                      'No data was modified.',
                      textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  ElevatedButton(
                    onPressed: () => setState(() => _future = widget.init()),
                    child: const Text('RETRY'),
                  ),
                ]),
              ),
            ),
          );
        }
        return const HomeScreen();
      },
    );
  }
}
