import 'package:shared_preferences/shared_preferences.dart';

import 'features/logs/log_controller.dart';
import 'main.dart';
import 'services/preferences_service.dart';
import 'services/service_overrides.dart';
import 'trailer/trailer_adb_tool.dart';
import 'trailer/trailer_director.dart';
import 'trailer/trailer_ios_crash_report_service.dart';
import 'trailer/trailer_ios_device_service.dart';
import 'trailer/trailer_ios_log_service.dart';
import 'utils/record_mode.dart';

/// Trailer mode: Eagly with stand-in devices, for product videos and
/// screenshots. Run it with
///
///     fvm flutter run -d macos -t lib/main_trailer.dart
///
/// (add `-a --record-mode` for the fixed 1920x1080 window). It is never part
/// of the app users download: release builds compile `lib/main.dart`, which
/// imports nothing from `lib/trailer/`, and `test/trailer_isolation_test.dart`
/// keeps it that way.
///
/// What changes, so nothing personal reaches a shot:
/// - One invented iPhone; real iPhones are never listed.
/// - Android shows only emulators whose AVD name contains "Trailer", named
///   "Pixel 7a"; physical phones and everyday emulators are hidden.
/// - Ids are stand-ins and names short, as in record mode.
/// - Settings live in their own store, so recent files, saved filters and
///   layouts from everyday use don't appear. Text starts larger for video.
/// - Nothing is sent to Sentry. The wireless dialog finds no nearby phones and
///   shows a stand-in Mac name.
/// - Still real, so keep them out of shots: the emulator manager (lists every
///   AVD) and any pane other than Logs, Crashes and Mirror on the stand-in iPhone.
///
/// Shots are set up by writing a scene file instead of typing into the
/// window; see [TrailerDirector].
Future<void> main(List<String> args) async {
  SharedPreferences.setPrefix('eagly.trailer.');
  ServiceOverrides.adbTool = TrailerAdbTool.new;
  ServiceOverrides.iosDeviceService = TrailerIosDeviceService.new;
  ServiceOverrides.iosLogService = TrailerIosLogService.new;
  ServiceOverrides.iosCrashReportService = TrailerIosCrashReportService.new;
  ServiceOverrides.hostName = 'MacBook Pro';
  LogController.onCreated = TrailerDirector().register;
  RecordMode.anonymizeDevices();
  RecordMode.hideTips();
  await runEagly(args, reportErrors: false, onPreferencesReady: _seedFirstRun);
}

const _seededKey = 'trailerSeeded';

/// Larger log text on the trailer store's first launch, so lines read at
/// video size. Changed afterwards, the settings stay as left.
Future<void> _seedFirstRun() async {
  final prefs = await SharedPreferences.getInstance();
  if (prefs.getBool(_seededKey) ?? false) return;
  PreferencesService.logFontSize = 16;
  PreferencesService.zoomLevel = 1.25;
  await prefs.setBool(_seededKey, true);
}
