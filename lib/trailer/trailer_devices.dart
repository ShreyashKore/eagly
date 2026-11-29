/// The stand-in devices trailer mode shows. Every value is invented: no real
/// device's name, serial or UDID belongs here (`test/trailer_fixtures_test.dart`
/// checks).
abstract final class TrailerDevices {
  /// Shaped like a modern UDID (8 hex, dash, 16 hex) but belongs to nothing.
  static const iphoneUdid = '00008140-000C5A1E3F20801E';
  static const iphoneName = 'iPhone';
  static const iphoneProductType = 'iPhone17,3';
  static const iphoneModelName = 'iPhone 16';
  static const iphoneHardwareModel = 'D47AP';
  static const iosVersion = '26.1';
  static const iosBuild = '23B85';

  /// What a running emulator is called on screen, in place of the system
  /// image's `sdk_gphone64_arm64`.
  static const emulatorBrand = 'Google';
  static const emulatorModel = 'Pixel 7a';

  /// adb names emulators `emulator-<port>`. Only these are shown in trailer
  /// mode: a physical Android phone carries its owner's name and serial.
  static bool isEmulator(String serial) =>
      RegExp(r'^emulator-\d+$').hasMatch(serial);

  /// An emulator is shown only if its AVD's name contains this. An everyday
  /// emulator holds real apps (the device page lists recent installs, logcat
  /// prints their package names), so trailer mode uses a clean AVD made for
  /// it, e.g. `Trailer_Pixel_7a` with only the Kettle demo installed.
  static const avdNameMarker = 'trailer';

  static bool isTrailerAvd(String avdName) =>
      avdName.toLowerCase().contains(avdNameMarker);
}
