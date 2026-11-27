import '../data/device.dart';
import '../features/wireless_connection/data/wireless_debug_models.dart';
import '../services/tools/adb_tool.dart';
import 'trailer_devices.dart';
import 'trailer_marker.dart';

/// The real adb, with two changes for trailer mode: only emulators of a
/// trailer AVD are listed (see [TrailerDevices.isTrailerAvd]), so neither a
/// physical phone plugged in by habit nor an everyday emulator full of real
/// apps appears on screen; and the emulator is named like the phone it
/// stands in for.
class TrailerAdbTool extends AdbTool {
  TrailerAdbTool() {
    noteStandIn('AdbTool');
  }

  @override
  Future<List<Device>> getDevices({Duration maxAge = Duration.zero}) async {
    final devices = await super.getDevices(maxAge: maxAge);
    final shown = <Device>[];
    for (final device in devices) {
      if (!TrailerDevices.isEmulator(device.id)) continue;
      // Asked on every refresh, not cached: a closed emulator's port goes to
      // the next one booted, which may be an everyday AVD full of real apps.
      final avd = await emulatorAvdName(device.id);
      if (avd != null && TrailerDevices.isTrailerAvd(avd)) shown.add(device);
    }
    return shown;
  }

  /// Nearby phones offering wireless debugging are real people's devices
  /// (their serials are in the service names), so none are found.
  @override
  Future<WirelessServiceDiscoveryResult> discoverMdnsServices() async =>
      const WirelessServiceDiscoveryResult();

  @override
  Future<Device> describeDevice(String deviceId) async {
    final device = await super.describeDevice(deviceId);
    if (!TrailerDevices.isEmulator(deviceId) || device is! AndroidDevice) {
      return device;
    }
    return device.copyWith(
      brand: TrailerDevices.emulatorBrand,
      model: TrailerDevices.emulatorModel,
      marketName: TrailerDevices.emulatorModel,
    );
  }
}
