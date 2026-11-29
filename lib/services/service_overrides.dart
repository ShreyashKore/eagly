import 'ios/ios_crash_report_service.dart';
import 'ios/ios_device_service.dart';
import 'ios/ios_log_service.dart';
import 'tools/adb_tool.dart';

/// Stand-ins for the services that talk to real devices, set by a separate
/// entry point before the app starts. The shipped app (`lib/main.dart`) never
/// sets them, so every field stays null and the real services are used.
///
/// The only setter is `lib/main_trailer.dart` (trailer mode, for videos and
/// screenshots without real devices), whose fakes live in `lib/trailer/`.
/// Nothing else may import `lib/trailer/`: `test/trailer_isolation_test.dart`
/// fails the build if anything does, and the release workflow checks the built
/// app for the fakes' marker string.
abstract final class ServiceOverrides {
  /// Replaces [AdbTool] for device discovery in `DevicesRepository`.
  static AdbTool Function()? adbTool;

  /// Replaces `createIosDeviceService()`.
  static IosDeviceService Function()? iosDeviceService;

  /// Replaces `createIosLogService()`.
  static IosLogService Function()? iosLogService;

  /// Replaces `createIosCrashReportService()`.
  static IosCrashReportService Function()? iosCrashReportService;

  /// Replaces this Mac's host name (often its owner's name) where the iPhone
  /// wireless-pairing dialog shows it.
  static String? hostName;
}
