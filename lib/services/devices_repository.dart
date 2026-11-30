import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:sentry_flutter/sentry_flutter.dart';

import '../data/device.dart';
import '../data/ios_device_info.dart';
import '../features/wireless_connection/data/wireless_debug_models.dart';
import '../features/app_log/app_logger.dart';
import 'app_breadcrumbs.dart';
import '../utils/android_device_mapping.dart';
import '../utils/apple_device_mapping.dart';
import 'service_overrides.dart';
import 'tools/adb_tool.dart';
import 'ios/apple_usb_probe.dart';
import 'ios/ios_device_service.dart';
import '../utils/utils.dart';

/// Looks up an Android device's marketing name from its `ro.product.brand`,
/// `ro.product.device` and `ro.product.model`.
typedef AndroidMarketingNameLookup = Future<String?> Function({
  String? brand,
  String? device,
  String? model,
});

class DevicesRepository._({
  AdbTool? adbTool,
  IosDeviceService? iosDeviceService,
  final AndroidMarketingNameLookup? _androidMarketingName,

  /// Looks for iOS devices on USB while usbmuxd is unreachable. Null where
  /// there is no such probe (everywhere but Windows).
  final AppleUsbProbe? _appleUsbProbe,

  /// Fires when the marketing-name list arrives after devices were already
  /// described without it.
  final Listenable? _androidMarketingNamesChanged,

  /// Time source for the refresh throttle. Tests pass a fake one.
  final DateTime Function() _clock = DateTime.now,
}) extends ChangeNotifier {
  this
    : _adbTool = adbTool ?? ServiceOverrides.adbTool?.call() ?? AdbTool(),
      _iosDeviceService = iosDeviceService ?? createIosDeviceService() {
    _androidMarketingNamesChanged?.addListener(_onAndroidMarketingNamesChanged);
  }

  /// Tests get no marketing-name lookup unless they pass one, so they never
  /// download Google Play's device list.
  factory forTesting({
    AdbTool? adbTool,
    IosDeviceService? iosDeviceService,
    AndroidMarketingNameLookup? androidMarketingName,
    Listenable? androidMarketingNamesChanged,
    AppleUsbProbe? appleUsbProbe,
    DateTime Function()? clock,
  }) {
    return DevicesRepository._(
      adbTool: adbTool,
      iosDeviceService: iosDeviceService,
      androidMarketingName: androidMarketingName,
      androidMarketingNamesChanged: androidMarketingNamesChanged,
      appleUsbProbe: appleUsbProbe,
      clock: clock ?? DateTime.now,
    );
  }

  static final DevicesRepository instance = DevicesRepository._(
    androidMarketingName: AndroidMarketingNames.instance.lookup,
    androidMarketingNamesChanged: AndroidMarketingNames.instance,
    appleUsbProbe: Platform.isWindows ? WindowsAppleUsbProbe() : null,
  );

  static const Duration _minimumRefreshInterval = Duration(seconds: 2);
  static const Duration _androidRefreshDebounce = Duration(milliseconds: 350);
  static const Duration _androidWatcherRestartDelay = Duration(seconds: 2);
  static const Duration _iosRefreshInterval = Duration(seconds: 4);
  static const Duration _manualRetryInterval = Duration(milliseconds: 500);
  static const int _manualRetryCountMax = 10;
  static const Duration _mdnsRetryInterval = Duration(milliseconds: 500);
  static const int _mdnsRetryCountMax = 20;

  final AdbTool _adbTool;
  final IosDeviceService _iosDeviceService;
  final AppLogger _logger = AppLogger(source: 'DevicesRepository');
  final Map<String, _CachedAndroidDeviceDescription> _androidDescriptionCache =
      {};
  final Map<String, _CachedIosDeviceDescription> _iosDescriptionCache = {};

  List<Device> _devices = const [];
  bool _iosSupportUnavailable = false;
  List<AppleUsbDevice> _unreachableIosDevices = const [];
  bool _isLoading = false;
  bool _hasAttemptedLoad = false;
  bool _started = false;
  bool _disposed = false;
  bool _refreshQueued = false;
  DateTime? _lastRefreshAt;

  Future<void>? _refreshInFlight;
  StreamSubscription<List<Device>>? _androidDeviceChangesSub;

  /// In-flight watcher (re)start, so restarts queue instead of racing.
  Future<void>? _androidWatcherStart;
  Timer? _androidRefreshTimer;
  Timer? _androidWatcherRestartTimer;
  Timer? _iosRefreshTimer;

  List<Device> get devices => List.unmodifiable(_devices);

  /// True when iOS detection failed because usbmuxd is unreachable (e.g. Apple
  /// Mobile Device Support is not installed on Windows). The UI surfaces a hint
  /// to install it. Stays false while iOS detection works, even with no devices.
  bool get iosSupportUnavailable => _iosSupportUnavailable;

  /// iPhones, iPads and iPods plugged in over USB that Eagly can't reach
  /// because usbmuxd is: the ones File Explorer shows on a Windows PC without
  /// Apple's software. Empty while [iosSupportUnavailable] is false.
  List<AppleUsbDevice> get unreachableIosDevices => _unreachableIosDevices;
  bool get isLoading => _isLoading;
  bool get hasAttemptedLoad => _hasAttemptedLoad;

  Future<void> ensureStarted({bool refreshImmediately = false}) async {
    if (_disposed) return;

    if (!_started) {
      _started = true;
      _startAndroidDeviceWatcher();
      _startIosRefreshTimer();
    }

    if (refreshImmediately || _devices.isEmpty) {
      await refreshDevices(force: true, showLoading: refreshImmediately);
    }
  }

  Future<void> refreshDevices({
    bool force = false,
    bool showLoading = false,
  }) async {
    if (_disposed) return;

    _hasAttemptedLoad = true;

    if (_refreshInFlight != null) {
      _refreshQueued = _refreshQueued || force;
      return _refreshInFlight!;
    }

    final now = _clock();
    if (!force &&
        _lastRefreshAt != null &&
        now.difference(_lastRefreshAt!) < _minimumRefreshInterval) {
      return;
    }

    if (showLoading) {
      _isLoading = true;
      _notify();
    }

    final refresh = _reloadDevicesWith(retry: showLoading, fresh: force);
    _refreshInFlight = refresh;

    try {
      await refresh;
    } finally {
      _refreshInFlight = null;
      if (showLoading && _isLoading) {
        _isLoading = false;
        _notify();
      }

      if (_refreshQueued) {
        _refreshQueued = false;
        unawaited(refreshDevices(force: true));
      }
    }
  }

  /// A [fresh] reload always reads `adb devices` anew; otherwise a listing
  /// from the last [AdbTool.recentDeviceListAge] will do.
  Future<void> _reloadDevicesWith({
    required bool retry,
    required bool fresh,
  }) async {
    await _reloadDevices(fresh: fresh);

    if (retry) {
      for (int attempt = 0; attempt < _manualRetryCountMax; attempt++) {
        if (_disposed) return;
        if (_devices.isNotEmpty) return;
        await Future.delayed(_manualRetryInterval);
        if (_disposed) return;
        await _reloadDevices(fresh: true);
      }
    }
  }

  /// Lists the wireless ADB services advertised on the local network.
  ///
  /// With [retry] the call keeps polling until something shows up, which suits
  /// a one-shot "discover now" action. Callers that poll on their own schedule
  /// (the wireless dialog's background scan) pass `false` for a single probe.
  Future<WirelessServiceDiscoveryResult> discoverMdnsServices({
    bool retry = true,
  }) async {
    WirelessServiceDiscoveryResult result = await _adbTool
        .discoverMdnsServices();
    if (!retry) return result;

    for (int attempt = 0; attempt < _mdnsRetryCountMax; attempt++) {
      if (_disposed) break;
      if (result.isSuccess && result.services.isNotEmpty) break;
      await Future.delayed(_mdnsRetryInterval);
      if (_disposed) break;
      result = await _adbTool.discoverMdnsServices();
    }

    return result;
  }

  Future<DeviceCommandResult> pairWirelessAndroidDevice({
    required String address,
    required String pairingCode,
  }) => _adbTool.pairDevice(address: address, pairingCode: pairingCode);

  Future<DeviceCommandResult> connectWirelessAndroidDevice(String address) =>
      _adbTool.connectDevice(address);

  /// Restarts the adb server from Eagly and reloads the device list. See
  /// [AdbTool.restartServer] for why and what it interrupts.
  Future<bool> restartAdbServer() async {
    final restarted = await _adbTool.restartServer();
    await refreshDevices(force: true);
    return restarted;
  }

  Future<void> _reloadDevices({required bool fresh}) async {
    final androidDevices = await _adbTool.getDevices(
      maxAge: fresh ? Duration.zero : AdbTool.recentDeviceListAge,
    );
    final describedAndroidDevices = await Future.wait(
      androidDevices.map(_resolveAndroidDevice),
    );
    final deduplicatedAndroid = _deduplicateWirelessAndroid(
      describedAndroidDevices,
    );
    final iosDeviceIds = await _iosDeviceService.listDeviceIds();
    final iosSupportUnavailable = _iosDeviceService.usbmuxdUnavailable;
    final unreachableIosDevices = iosSupportUnavailable
        ? _appleUsbProbe?.listConnected() ?? const <AppleUsbDevice>[]
        : const <AppleUsbDevice>[];
    final iosNetworkIds = _iosDeviceService.networkDeviceIds;
    // Transport is per listing, not per description: the same UDID can move
    // between a cable and Wi-Fi while its cached description stays valid.
    final iosDevices = [
      for (final device in await Future.wait(
        iosDeviceIds.map(_resolveIosDevice),
      ))
        device.copyWith(isWireless: iosNetworkIds.contains(device.id)),
    ];
    final nextDevices = _mergeDevices([...deduplicatedAndroid, ...iosDevices]);

    nextDevices.sort((left, right) {
      final platformOrder = left.platform.index.compareTo(right.platform.index);
      if (platformOrder != 0) return platformOrder;
      final statusOrder = left.status.compareTo(right.status);
      if (statusOrder != 0) return statusOrder;
      final nameOrder = left.displayName.toLowerCase().compareTo(
        right.displayName.toLowerCase(),
      );
      if (nameOrder != 0) return nameOrder;
      return left.id.compareTo(right.id);
    });

    _lastRefreshAt = _clock();
    final devicesChanged = !listEquals(_devices, nextDevices);
    final iosSupportChanged =
        _iosSupportUnavailable != iosSupportUnavailable ||
        !listEquals(_unreachableIosDevices, unreachableIosDevices);
    if (!devicesChanged && !iosSupportChanged) {
      return;
    }

    // Only when something changed: the list is re-read every few seconds, and
    // each log line becomes a crash-report breadcrumb.
    _logger.info(
      'Device list refreshed: '
      '${describedAndroidDevices.length} Android, '
      '${iosDevices.length} iOS',
    );

    if (devicesChanged) {
      _breadcrumbConnectionDiff(previous: _devices, next: nextDevices);
    }

    _devices = nextDevices;
    _iosSupportUnavailable = iosSupportUnavailable;
    _unreachableIosDevices = unreachableIosDevices;
    _notify();
  }

  List<Device> _mergeDevices(List<Device> currentDevices) {
    final currentById = {
      for (final device in currentDevices) device.id: device,
    };
    final previousById = {for (final device in _devices) device.id: device};
    final merged = <Device>[];

    for (final device in currentDevices) {
      final previous = previousById[device.id];
      // An Android device that appears in `adb devices` but is not in the
      // `device` (online) state — e.g. `offline` or `unauthorized` — cannot
      // stream logs, so treat it as disconnected even though it is listed.
      // iOS devices are only reported while reachable — attached, or over a
      // Wi-Fi tunnel — so their presence implies a usable connection
      // regardless of pairing/lock state.
      final isOnline = device is! AndroidDevice || device.status == 'device';
      merged.add(
        device.copyWith(
          brand: device.brand ?? previous?.brand,
          model: device.model ?? previous?.model,
          name: device.name ?? previous?.name,
          connectionState: isOnline
              ? DeviceConnectionState.connected
              : DeviceConnectionState.disconnected,
        ),
      );
    }

    for (final device in _devices) {
      if (currentById.containsKey(device.id)) {
        continue;
      }
      merged.add(
        device.copyWith(connectionState: DeviceConnectionState.disconnected),
      );
    }

    return merged;
  }

  /// When a device is connected wirelessly over ADB TLS (mDNS), two entries
  /// can appear: one with an IP:port ID and one with an mDNS service name that
  /// embeds the device serial. This removes the IP:port duplicate when a
  /// matching mDNS entry (by serial) is present.
  List<Device> _deduplicateWirelessAndroid(List<Device> devices) {
    // Collect serials from mDNS device IDs: adb-SERIAL-suffix._adb-tls-..._tcp
    final mdnsSerials =
        <String>{}; // serials already represented by mDNS entries
    for (final device in devices) {
      final serial = _extractMdnsSerial(device.id);
      if (serial != null) mdnsSerials.add(serial.toUpperCase());
    }

    if (mdnsSerials.isEmpty) return devices;

    return devices.where((device) {
      if (!_isIpPortAndroidId(device.id)) return true;
      final serial = (device is AndroidDevice) ? device.serialNumber : null;
      if (serial == null) return true;
      // Drop the IP:port entry when an mDNS entry covers the same serial.
      return !mdnsSerials.contains(serial.toUpperCase());
    }).toList();
  }

  bool _isIpPortAndroidId(String id) =>
      RegExp(r'^\d+\.\d+\.\d+\.\d+:\d+$').hasMatch(id);

  /// Extracts the device serial from an mDNS ADB service ID.
  /// Format: `adb-SERIAL-suffix._adb-tls-connect._tcp`
  String? _extractMdnsSerial(String id) {
    final match = RegExp(r'^adb-([A-Za-z0-9]+)-[^.]+\._adb-tls-')
        .firstMatch(id);
    return match?.group(1);
  }

  Future<Device> _resolveAndroidDevice(Device device) async {
    final cached = _androidDescriptionCache[device.id];
    if (cached != null) {
      return cached.applyTo(device);
    }

    if (device.status != 'device') {
      return device;
    }

    final described = await _adbTool.describeDevice(device.id);
    final describedSerial = described is AndroidDevice
        ? described.serialNumber
        : null;
    final marketingName = await _resolveAndroidMarketingName(described);
    Device enriched = device.copyWith(
      brand: described.brand ?? device.brand,
      model: marketingName ?? described.model ?? device.model,
      name: described.name ?? device.name,
    );
    if (describedSerial != null && enriched is AndroidDevice) {
      enriched = enriched.copyWith(serialNumber: describedSerial);
    }
    if (enriched.brand != null ||
        enriched.model != null ||
        enriched.name != null) {
      _androidDescriptionCache[device.id] = _CachedAndroidDeviceDescription(
        brand: enriched.brand,
        model: enriched.model,
        name: enriched.name,
        serialNumber: describedSerial,
      );
    }
    return enriched;
  }

  /// The marketing name for [described] ("Galaxy S23" rather than
  /// "SM-S911B"): the one the device reports for itself, else the one Google
  /// Play lists for it (`name` carries `ro.product.device`). Null when neither
  /// has one.
  Future<String?> _resolveAndroidMarketingName(Device described) async {
    if (described is AndroidDevice) {
      final own = described.marketName?.trim();
      if (own != null && own.isNotEmpty) return own;
    }
    final lookup = _androidMarketingName;
    if (lookup == null || described.model == null) return null;
    try {
      return await lookup(
        brand: described.brand,
        device: described.name,
        model: described.model,
      );
    } catch (error) {
      _logger.warning('Android marketing name lookup failed', detail: '$error');
      return null;
    }
  }

  /// Re-describes Android devices so ones named before the list arrived pick
  /// up their marketing names.
  void _onAndroidMarketingNamesChanged() {
    if (_disposed) return;
    _androidDescriptionCache.clear();
    unawaited(refreshDevices(force: true));
  }

  Future<Device> _resolveIosDevice(String deviceId) async {
    final cached = _iosDescriptionCache[deviceId];
    if (cached != null) {
      return cached.toIosDevice(deviceId);
    }

    final info = await _iosDeviceService.describeDevice(deviceId);
    final described = await _mapIosDeviceInfo(info);
    if (described.name != null || described.model != null) {
      _iosDescriptionCache[deviceId] = _CachedIosDeviceDescription(
        name: described.name,
        model: described.model,
      );
    }
    return described;
  }

  void _startAndroidDeviceWatcher() {
    _androidWatcherRestartTimer?.cancel();
    _androidWatcherStart = _restartAndroidDeviceWatcher(_androidWatcherStart);
  }

  /// Tears the previous watcher down *before* spawning the next one, and
  /// serialises overlapping restarts through [_androidWatcherStart].
  ///
  /// Cancelling the subscription is what stops the `adb track-devices` child,
  /// and that cancel is asynchronous. Firing it and immediately re-listening
  /// (or letting two restarts race) left the old tracker running: a duplicate
  /// per restart, each holding an adb server connection for the life of the
  /// app. The cancel is bounded so a wedged teardown can't permanently stop
  /// device discovery — a leaked tracker is recoverable, a dead watcher is not.
  Future<void> _restartAndroidDeviceWatcher(Future<void>? pending) async {
    await pending;

    final previous = _androidDeviceChangesSub;
    _androidDeviceChangesSub = null;
    if (previous != null) {
      await previous.cancel().timeout(
        const Duration(seconds: 2),
        onTimeout: () {},
      );
    }
    if (_disposed) return;

    _androidDeviceChangesSub = _adbTool.watchDeviceChanges().listen(
      (_) => _scheduleAndroidRefresh(),
      onError: (_, __) => _scheduleAndroidWatcherRestart(),
      onDone: _scheduleAndroidWatcherRestart,
      cancelOnError: true,
    );
  }

  Future<Device> _mapIosDeviceInfo(IosDeviceInfo info) async {
    if (!info.isAvailable) {
      return Device.ios(info.deviceId, info.status);
    }

    return Device.ios(
      info.deviceId,
      info.status,
      name: firstNonBlank(info.deviceName, info.productName),
      model: await _resolveIosModel(info),
    );
  }

  Future<String?> _resolveIosModel(IosDeviceInfo info) async {
    final productType = info.productType;
    if (productType != null && productType.trim().isNotEmpty) {
      final normalizedProductType = productType.trim();
      final human = await getAppleDeviceName(normalizedProductType);
      return human ?? normalizedProductType;
    }

    return firstNonBlank(info.hardwareModel);
  }

  void _scheduleAndroidRefresh() {
    if (_disposed) return;

    _androidRefreshTimer?.cancel();
    _androidRefreshTimer = Timer(_androidRefreshDebounce, () {
      if (_disposed) return;
      unawaited(refreshDevices(force: true));
    });
  }

  void _scheduleAndroidWatcherRestart() {
    if (_disposed || !_started) return;

    _androidWatcherRestartTimer?.cancel();
    _androidWatcherRestartTimer = Timer(_androidWatcherRestartDelay, () {
      if (_disposed || !_started) return;
      _startAndroidDeviceWatcher();
    });
  }

  void _startIosRefreshTimer() {
    _iosRefreshTimer?.cancel();
    _iosRefreshTimer = Timer.periodic(_iosRefreshInterval, (_) {
      if (_disposed) return;
      unawaited(refreshDevices());
    });
  }

  /// Diffs the previous and next device lists and emits a breadcrumb per
  /// device that newly appeared, connected, or disconnected — the raw signal
  /// behind most "why did the stream drop" journeys.
  void _breadcrumbConnectionDiff({
    required List<Device> previous,
    required List<Device> next,
  }) {
    final previousById = {for (final device in previous) device.id: device};
    for (final device in next) {
      final before = previousById[device.id];
      if (before == null) {
        AppBreadcrumbs.action(
          '${device.displayName} appeared (${device.isConnected ? 'connected' : 'disconnected'})',
          category: 'device.connection',
          data: {'deviceId': device.id, 'platform': device.platform.name},
        );
      } else if (before.isConnected != device.isConnected) {
        AppBreadcrumbs.action(
          '${device.displayName} ${device.isConnected ? 'connected' : 'disconnected'}',
          category: 'device.connection',
          level: device.isConnected ? SentryLevel.info : SentryLevel.warning,
          data: {'deviceId': device.id, 'platform': device.platform.name},
        );
      }
    }
  }

  void _notify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _androidMarketingNamesChanged?.removeListener(
      _onAndroidMarketingNamesChanged,
    );
    _androidRefreshTimer?.cancel();
    _androidWatcherRestartTimer?.cancel();
    _iosRefreshTimer?.cancel();
    unawaited(_androidDeviceChangesSub?.cancel());
    super.dispose();
  }
}

class const _CachedAndroidDeviceDescription({
  final String? brand,
  final String? model,
  final String? name,
  final String? serialNumber,
}) {
  Device applyTo(Device device) {
    Device enriched = device.copyWith(
      brand: brand ?? device.brand,
      model: model ?? device.model,
      name: name ?? device.name,
    );
    if (serialNumber != null && enriched is AndroidDevice) {
      enriched = enriched.copyWith(serialNumber: serialNumber);
    }
    return enriched;
  }
}

class const _CachedIosDeviceDescription({
  final String? name,
  final String? model,
}) {
  Device toIosDevice(String deviceId) {
    return Device.ios(
      deviceId,
      'device',
      name: name,
      model: model,
      connectionState: DeviceConnectionState.connected,
    );
  }
}
