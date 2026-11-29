import '../data/ios_device_info.dart';
import '../services/ios/ios_device_domains.dart';
import '../services/ios/ios_device_service.dart';
import 'trailer_devices.dart';
import 'trailer_marker.dart';

/// One invented iPhone, always attached. Real iPhones are never listed, so a
/// phone on the desk can't put its owner's name in a shot.
class TrailerIosDeviceService implements IosDeviceService {
  TrailerIosDeviceService() {
    noteStandIn('IosDeviceService');
  }

  @override
  Future<List<String>> listDeviceIds() async => const [
    TrailerDevices.iphoneUdid,
  ];

  @override
  Future<IosDeviceInfo> describeDevice(String deviceId) async {
    return IosDeviceInfo(
      deviceId: deviceId,
      status: 'device',
      deviceName: TrailerDevices.iphoneName,
      productName: 'iPhone OS',
      hardwareModel: TrailerDevices.iphoneHardwareModel,
      productType: TrailerDevices.iphoneProductType,
    );
  }

  @override
  Future<IosDeviceDomains> readDeviceDomains(String deviceId) async {
    return const IosDeviceDomains(
      root: {
        'DeviceName': TrailerDevices.iphoneName,
        'ProductVersion': TrailerDevices.iosVersion,
        'BuildVersion': TrailerDevices.iosBuild,
        'CPUArchitecture': 'arm64e',
      },
      battery: {'BatteryCurrentCapacity': '84', 'BatteryIsCharging': 'false'},
    );
  }

  @override
  bool get usbmuxdUnavailable => false;

  @override
  Set<String> get networkDeviceIds => const {};
}
