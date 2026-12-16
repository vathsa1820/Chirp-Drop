import 'dart:async';
import 'dart:io' show Platform;

import 'package:material_ui/material_ui.dart';

import 'screens/home_screen.dart';
import 'services/attachment_picker.dart';
import 'theme/chirpdrop_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS) {
    await PlatformStoragePaths.ensureInitialized();
  }
  runApp(const ChirpDropApp());
}

/// Root widget for ChirpDrop 2.0 configuring the dark OLED reference theme
/// and launching directly into the responsive main home screen.
class ChirpDropApp extends StatelessWidget {
  const ChirpDropApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ChirpDrop',
      debugShowCheckedModeBanner: false,
      theme: ChirpDropTheme.dark,
      home: const HomeScreen(),
    );
  }
}
