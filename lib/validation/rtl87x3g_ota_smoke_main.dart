import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../services/ota/rtl87x3g_ota_platform.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Allow the target to be handed over per run (adb push), so one build can
  // walk several images instead of rebuilding per image.
  const external =
      '/storage/emulated/0/Android/data/com.honeygui.honeybox/files';
  final request = File('$external${Platform.pathSeparator}ota_target.txt');
  var deviceArg = const String.fromEnvironment('DEVICE_ID');
  var imageArg = const String.fromEnvironment('IMAGE_PATH');
  if ((deviceArg.isEmpty || imageArg.isEmpty) && request.existsSync()) {
    final lines = request.readAsLinesSync();
    if (lines.length >= 2) {
      deviceArg = lines[0].trim();
      imageArg = lines[1].trim();
    }
  }
  final log = File(
    '$external${Platform.pathSeparator}honeybox_rtl87x3g_ota.log',
  );
  log.parent.createSync(recursive: true);
  log.writeAsStringSync('', flush: true);
  void writeLog(String line) {
    stdout.writeln(line);
    log.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
  }

  final deviceId = deviceArg;
  final imagePath = imageArg;
  if (deviceId.isEmpty || imagePath.isEmpty) {
    writeLog('DEVICE_ID and IMAGE_PATH are required');
    exitCode = 2;
    return;
  }

  writeLog('OTA_SMOKE_START device=$deviceId image=$imagePath');
  final platform = Rtl87x3gOtaPlatform();
  final finished = Completer<void>();
  final subscription = platform.events.listen((event) {
    writeLog('OTA_EVENT ${event.toString()}');
    if (event['done'] == true && !finished.isCompleted) {
      finished.complete();
    }
  });
  try {
    await platform.prepare(
      deviceId,
      sessionId: 'smoke-${DateTime.now().millisecondsSinceEpoch}',
    );
    await platform.start(imagePath);
    await finished.future.timeout(const Duration(minutes: 20));
    writeLog('OTA_SMOKE_OK');
  } catch (error, stack) {
    writeLog('OTA_SMOKE_FAIL $error');
    writeLog(stack.toString());
    exitCode = 1;
  } finally {
    writeLog('OTA_SMOKE_EXIT code=$exitCode');
    await subscription.cancel();
    await Future<void>.delayed(const Duration(seconds: 1));
    exit(exitCode);
  }
}
