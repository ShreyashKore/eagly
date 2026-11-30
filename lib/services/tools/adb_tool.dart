import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:eagly/features/logs/services/log_parsers/logcat_parser.dart';

import '../../data/app_install_conflict.dart';
import '../../data/device.dart';
import '../../features/apps/data/app_info.dart';
import '../../features/device_home/data/device_info.dart';
import '../../features/device_home/data/installed_app_info.dart';
import '../../features/logs/data/models/log_entry.dart';
import '../../features/wireless_connection/data/wireless_debug_models.dart';
import '../../utils/utils.dart';
import 'adb_install_failure.dart';
import 'android_apk_icon_extractor.dart';
import 'tool_process_runner.dart';

class AdbTool({super.executablePath}) extends ToolProcessRunner {
  this : super(executableName: 'adb');

  static const int _defaultServerPort = 5037;

  Future<void>? _serverStartup;

  /// Ensures an adb server is listening before any command runs. We must not
  /// rely on adb's implicit `start-server`: its fork-server readiness handshake
  /// hangs on some Windows setups (the client never sees the server's "ready"
  /// signal), wedging the very first `adb devices`. Instead we launch the
  /// server directly in `nodaemon` mode as a *detached* process — it binds the
  /// port and runs independently of us — then wait until it accepts
  /// connections. Once up, every normal adb command connects and returns.
  /// Idempotent and cached, so concurrent callers share one startup; a
  /// no-op when a server is already running.
  Future<void> ensureServerRunning() => _serverStartup ??= _startServer();

  int get _serverPort =>
      int.tryParse(Platform.environment['ANDROID_ADB_SERVER_PORT'] ?? '') ??
      _defaultServerPort;

  /// Stops the running adb server and starts a fresh one from Eagly.
  ///
  /// macOS gives local-network access to the app that *started* a process.
  /// If another tool started the server and isn't allowed on the local
  /// network, every Wi-Fi `adb connect` fails with "No route to host" while
  /// USB keeps working. A server Eagly starts gets Eagly's permission. This
  /// drops every adb connection, so running logcat streams and mirrors stop
  /// until they reconnect.
  Future<bool> restartServer() async {
    final port = _serverPort;
    try {
      await runText(['kill-server']);
    } catch (error) {
      logWarning('adb kill-server failed', error);
    }

    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (await serverIsListening(port) && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }

    _serverStartup = null;
    // A listing taken from the old server says nothing about the new one,
    // including one still running that would cache its result on return.
    _serverGeneration++;
    _lastDevices = null;
    _lastDevicesAt = null;
    await ensureServerRunning();
    final running = await serverIsListening(port);
    if (running) logSuccess('Restarted the adb server');
    return running;
  }

  Future<void> _startServer() async {
    final port = _serverPort;

    if (await serverIsListening(port)) return;

    try {
      // Detached so the server's stdio isn't tied to ours (avoiding the
      // inherited-handle hang) and it outlives this call like a normal adb
      // server. A second server can't bind a busy port and simply exits, which
      // is harmless — we connect to whichever server ends up listening.
      await startProcess([
        '-L',
        'tcp:$port',
        'nodaemon',
        'server',
      ], mode: ProcessStartMode.detached);
    } catch (error) {
      logError('Failed to launch adb server', error);
    }

    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      if (await serverIsListening(port)) return;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    logError('adb server did not start listening on port $port within timeout');
    _serverStartup = null; // allow a retry on the next call
  }

  /// Whether an adb server accepts connections on [port]. Tests override it
  /// so a server running on the machine doesn't leak in.
  @visibleForTesting
  Future<bool> serverIsListening(int port) async {
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        port,
        timeout: const Duration(milliseconds: 500),
      );
      socket.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// How old a listing may be for a caller of [getDevices] that passes
  /// `maxAge: recentDeviceListAge`: the periodic refresh, which wants "the
  /// current list" rather than proof of a change it was just told about.
  static const Duration recentDeviceListAge = Duration(seconds: 1);

  /// Clock behind the [getDevices] cache. Tests swap it to step time.
  @visibleForTesting
  DateTime Function() clock = DateTime.now;

  /// The listing in progress, shared by every caller that arrives while it
  /// runs (see [getDevices]).
  Future<List<Device>>? _devicesInFlight;

  /// The last successful listing, and when the read that produced it started.
  List<Device>? _lastDevices;
  DateTime? _lastDevicesAt;

  /// Bumped by [restartServer], so a listing that began before a restart
  /// does not cache what the old server said.
  int _serverGeneration = 0;

  /// What the last "Found N device(s)" line described, so an unchanged list
  /// does not log again on every poll.
  String? _lastLoggedDevices;

  /// The Android devices adb reports (`adb devices -l`).
  ///
  /// Single-flight: calls that arrive while a listing runs share it, so any
  /// number of concurrent callers cost one `adb` process. Without [maxAge]
  /// the result is always a real read, the one in flight or a new one. A
  /// caller that only needs a recent list passes [maxAge] and is served the
  /// last listing when the read behind it started no more than [maxAge] ago.
  ///
  /// A shared read may have started just before the caller's reason to ask
  /// (a device that dropped a moment ago). [DevicesRepository] covers that by
  /// queueing one more refresh behind a refresh in flight.
  ///
  /// This used to spawn `adb` on every call, and [watchDeviceChanges] called
  /// it once per *line* `adb track-devices` printed: one line per device, per
  /// change. With four phones attached a burst of state changes queued a
  /// backlog of serial listings, one every ~50 ms for seconds on end.
  Future<List<Device>> getDevices({Duration maxAge = Duration.zero}) {
    final cached = _lastDevices;
    final cachedAt = _lastDevicesAt;
    if (maxAge > Duration.zero && cached != null && cachedAt != null) {
      final age = clock().difference(cachedAt);
      // A negative age means the clock stepped back: the listing's real age
      // is unknown, so it is not served.
      if (age >= Duration.zero && age <= maxAge) {
        return Future.value(List.of(cached));
      }
    }
    return (_devicesInFlight ?? _startDeviceListing()).then(List.of);
  }

  Future<List<Device>> _startDeviceListing() {
    final startedAt = clock();
    final generation = _serverGeneration;
    late final Future<List<Device>> listing;
    listing = () async {
      try {
        final devices = await _listDevices();
        if (devices == null) return const <Device>[];
        if (generation == _serverGeneration) {
          _lastDevices = List.unmodifiable(devices);
          _lastDevicesAt = startedAt;
        }
        return devices;
      } finally {
        if (identical(_devicesInFlight, listing)) _devicesInFlight = null;
      }
    }();
    _devicesInFlight = listing;
    return listing;
  }

  /// Runs `adb devices -l` once. Null when adb failed, so a failure is never
  /// served from the cache as "no devices".
  Future<List<Device>?> _listDevices() async {
    try {
      await ensureServerRunning();
      final result = await runText(['devices', '-l']);
      if (!result.isSuccess) {
        logError(
          'adb devices -l returned non-zero exit code',
          '${result.exitCode} ${result.combinedOutput}',
        );
        return null;
      }

      final deviceList = _parseDeviceLines(result.stdout.split('\n').skip(1));
      _logDevicesIfChanged(deviceList);
      return deviceList;
    } on ProcessException catch (error) {
      logError('ProcessException while listing Android devices', error);
      return null;
    } catch (error) {
      logError('Unexpected error while listing Android devices', error);
      return null;
    }
  }

  /// Logs a listing only when it differs from the last one logged. The list is
  /// re-read every few seconds, and every log line becomes a crash-report
  /// breadcrumb.
  void _logDevicesIfChanged(List<Device> devices) {
    final summary = [
      for (final device in devices) '${device.id} ${device.status}',
    ].join('\n');
    if (summary == _lastLoggedDevices) return;
    _lastLoggedDevices = summary;
    logInfo('Found ${devices.length} device(s)');
  }

  /// Parses `adb devices -l` lines, without the "List of devices attached"
  /// header, skipping blanks.
  List<Device> _parseDeviceLines(Iterable<String> lines) => [
    for (final line in lines) ?_parseDeviceLine(line),
  ];

  /// Emits the device list each time adb reports a change.
  ///
  /// `adb track-devices` writes one frame per change (see
  /// [TrackDevicesFrameDecoder]) holding the same lines as `adb devices -l`.
  /// The list is parsed straight from the frame, so tracking costs no further
  /// adb calls; the consumer decides whether to re-read.
  ///
  /// Cancelling stops the tracker at once. (An `async*` generator parked in
  /// `await for` only notices a cancel when the next frame arrives, which for
  /// an idle device list can be never.)
  Stream<List<Device>> watchDeviceChanges() {
    Process? process;
    StreamSubscription<List<int>>? output;
    var cancelled = false;
    late final StreamController<List<Device>> controller;

    void emit(List<Device> devices) {
      if (!cancelled && !controller.isClosed) controller.add(devices);
    }

    controller = StreamController<List<Device>>(
      onListen: () async {
        try {
          await ensureServerRunning();
          if (cancelled) return;
          final started = process = await startProcess(['track-devices', '-l']);
          if (cancelled) {
            await stopProcess(started);
            return;
          }
          final frames = TrackDevicesFrameDecoder();
          output = started.stdout.listen(
            (chunk) {
              final payloads = frames.add(chunk);
              if (payloads == null) {
                logWarning(
                  'Unreadable adb track-devices output; re-reading devices',
                );
                unawaited(getDevices(maxAge: recentDeviceListAge).then(emit));
                return;
              }
              for (final payload in payloads) {
                emit(_parseDeviceLines(payload.split('\n')));
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              if (!cancelled) controller.addError(error, stackTrace);
            },
            onDone: () {
              unawaited(stopProcess(started));
              if (!cancelled) unawaited(controller.close());
            },
          );
        } catch (error, stackTrace) {
          if (cancelled) return;
          controller.addError(error, stackTrace);
          unawaited(controller.close());
        }
      },
      onCancel: () async {
        cancelled = true;
        await output?.cancel();
        await stopProcess(process);
      },
    );
    return controller.stream;
  }

  Future<Device> describeDevice(String deviceId) async {
    try {
      final result = await runTextWithTimeout([
        '-s',
        deviceId,
        'shell',
        'getprop',
      ], timeout: _deviceInfoTimeout);
      if (!result.isSuccess) {
        logError(
          'adb shell getprop returned non-zero exit for $deviceId',
          result.combinedOutput,
        );
        return Device.android(deviceId, 'unavailable');
      }

      final properties = _parseAndroidGetPropOutput(result.stdout);
      final brand = _normalizeAndroidBrand(
        firstNonBlank(
          properties['ro.product.brand'],
          properties['ro.product.manufacturer'],
        ),
      );
      final model = firstNonBlank(properties['ro.product.model']);
      final marketName = firstNonBlank(properties['ro.product.marketname']);
      final name = firstNonBlank(
        properties['ro.product.device'],
        properties['ro.product.name'],
      );
      final serialNumber = firstNonBlank(
        properties['ro.serialno'],
        properties['ro.boot.serialno'],
      );

      return AndroidDevice(
        deviceId,
        'device',
        brand: brand,
        model: model,
        name: name,
        serialNumber: serialNumber,
        marketName: marketName,
      );
    } on ProcessException catch (error) {
      logError('ProcessException describing Android device $deviceId', error);
      return Device.android(deviceId, 'unavailable');
    } catch (error) {
      logError('Unexpected error describing Android device $deviceId', error);
      return Device.android(deviceId, 'unavailable');
    }
  }

  /// Ceiling on a device-info round-trip. `Process.run` cannot be interrupted,
  /// so a wedged transport used to hang one of these forever — and since the
  /// device home polls every few seconds, a single unresponsive device leaked a
  /// stranded `adb` child per poll rather than one in total. Generous next to a
  /// healthy device (tens of milliseconds) and still far under the poll gap.
  static const Duration _deviceInfoTimeout = Duration(seconds: 10);

  /// Marker printed before each section of [_deviceInfoScript]'s output so the
  /// sections can be split apart again host-side.
  static const String _deviceInfoSectionMarker = '__EAGLY_SECTION__';

  /// The device-info commands, in the order [_splitDeviceInfoSections] returns
  /// their output. Indices are referenced positionally by [fetchDeviceInfo].
  static const List<String> _deviceInfoCommands = [
    'getprop',
    'dumpsys battery',
    'df /data',
    'wm size',
    'wm density',
    'dumpsys display',
    'settings get global wifi_on',
    'settings get global bluetooth_on',
    'settings get global development_settings_enabled',
    'settings get global adb_enabled',
    'ip -f inet addr show wlan0',
  ];

  /// One `sh` script running every [_deviceInfoCommands] entry, each preceded
  /// by [_deviceInfoSectionMarker].
  ///
  /// This is deliberately a *single* `adb shell` invocation. Fanning the
  /// commands out concurrently spawned eleven adb clients and opened eleven
  /// simultaneous adbd streams on every poll — five seconds apart, forever —
  /// which contends with everything else sharing that one device transport.
  /// An `adb reverse` tunnel is the casualty that shows up in practice: React
  /// Native's Metro connection rides the same transport and drops under the
  /// burst.
  ///
  /// Commands stay independent: `sh` runs on past a non-zero exit, stderr is
  /// discarded per command, and a section the device never printed parses as
  /// empty — so one unsupported command still only nulls its own fields.
  static final String _deviceInfoScript = _deviceInfoCommands
      .map((command) => 'echo $_deviceInfoSectionMarker\n$command 2>/dev/null')
      .join('\n');

  /// Splits [_deviceInfoScript] output into one entry per
  /// [_deviceInfoCommands], padded with empty strings when the device emitted
  /// fewer sections than expected.
  static List<String> _splitDeviceInfoSections(String output) {
    final sections = <String>[];
    StringBuffer? current;
    for (final line in const LineSplitter().convert(output)) {
      final trimmed = line.trimRight();
      // A command whose output has no trailing newline leaves the next marker
      // glued to its last line, so match on the suffix and keep the prefix
      // with the section it belongs to.
      if (trimmed.endsWith(_deviceInfoSectionMarker)) {
        final leading = trimmed.substring(
          0,
          trimmed.length - _deviceInfoSectionMarker.length,
        );
        if (leading.isNotEmpty) current?.writeln(leading);
        if (current != null) sections.add(current.toString());
        current = StringBuffer();
        continue;
      }
      current?.writeln(line);
    }
    if (current != null) sections.add(current.toString());
    while (sections.length < _deviceInfoCommands.length) {
      sections.add('');
    }
    return sections;
  }

  /// Broader device info for the device home screen: battery, storage,
  /// display, connectivity, cellular, developer state and software details.
  /// Every sub-command runs in one `adb shell` round-trip (see
  /// [_deviceInfoScript]); any single command failing just leaves its fields
  /// null rather than failing the whole fetch.
  Future<DeviceInfo> fetchDeviceInfo(AndroidDevice device) async {
    final deviceId = device.id;
    try {
      final result = await runTextWithTimeout([
        '-s',
        deviceId,
        'shell',
        _deviceInfoScript,
      ], timeout: _deviceInfoTimeout);
      final results = _splitDeviceInfoSections(result.stdout);

      final properties = _parseAndroidGetPropOutput(results[0]);
      final mccMnc = _splitMccMnc(properties['gsm.operator.numeric']);
      final sdkLevel = int.tryParse(properties['ro.build.version.sdk'] ?? '');

      return DeviceInfo(
        identity: DeviceIdentityInfo(
          deviceName: device.name ?? device.model,
          manufacturer: firstNonBlank(
            properties['ro.product.manufacturer'],
            device.brand,
          ),
          model: device.model,
          osName: 'Android',
          osVersion: properties['ro.build.version.release'],
          buildVersion: properties['ro.build.display.id'],
          serialNumber: device.serialNumber,
          cpuArchitecture: properties['ro.product.cpu.abi'],
        ),
        battery: _parseAndroidBattery(results[1]),
        storage: _parseAndroidStorage(results[2]),
        display: _parseAndroidDisplay(
          sizeOutput: results[3],
          densityOutput: results[4],
          displayDumpOutput: results[5],
        ),
        connectivity: DeviceConnectivityInfo(
          usbConnected: !device.isWireless,
          wifiEnabled: _parseAndroidBoolSetting(results[6]),
          bluetoothEnabled: _parseAndroidBoolSetting(results[7]),
          ipAddress: _parseAndroidIpAddress(results[10]),
        ),
        cellular: DeviceCellularInfo(
          carrierName: properties['gsm.operator.alpha'],
          simOperatorName: properties['gsm.sim.operator.alpha'],
          networkType: properties['gsm.network.type'],
          simState: properties['gsm.sim.state'],
          mcc: mccMnc?.mcc,
          mnc: mccMnc?.mnc,
        ),
        developerState: DeviceDeveloperStateInfo(
          developerModeEnabled: _parseAndroidBoolSetting(results[8]),
          adbEnabled: _parseAndroidBoolSetting(results[9]),
          debuggingReady: device.status == 'device',
        ),
        software: DeviceSoftwareInfo(
          sdkLevel: sdkLevel,
          securityPatch: properties['ro.build.version.security_patch'],
          locale: properties['persist.sys.locale'],
          timeZone: properties['persist.sys.timezone'],
        ),
      );
    } catch (error) {
      logError('Failed to fetch device info for $deviceId', error);
      return const DeviceInfo();
    }
  }

  /// `dumpsys battery` reports BatteryManager int constants for status/health
  /// and temperature in tenths of a degree Celsius.
  DeviceBatteryInfo _parseAndroidBattery(String output) {
    final values = parseColonSeparated(output);
    final level = int.tryParse(values['level'] ?? '');
    final scale = int.tryParse(values['scale'] ?? '');
    final percentage = (level != null && scale != null && scale > 0)
        ? (level / scale * 100).round()
        : level;

    final chargingState = switch (int.tryParse(values['status'] ?? '')) {
      2 => BatteryChargingState.charging,
      3 => BatteryChargingState.discharging,
      4 => BatteryChargingState.notCharging,
      5 => BatteryChargingState.full,
      _ => null,
    };

    final health = switch (int.tryParse(values['health'] ?? '')) {
      2 => BatteryHealth.good,
      3 => BatteryHealth.overheat,
      4 => BatteryHealth.dead,
      5 => BatteryHealth.overVoltage,
      7 => BatteryHealth.cold,
      _ => null,
    };

    final temperatureTenths = int.tryParse(values['temperature'] ?? '');

    return DeviceBatteryInfo(
      percentage: percentage,
      chargingState: chargingState,
      health: health,
      temperatureCelsius: temperatureTenths != null
          ? temperatureTenths / 10
          : null,
    );
  }

  /// Parses `df /data` — the closest reliable, permission-free proxy for
  /// overall device storage (the shared userdata partition).
  DeviceStorageInfo _parseAndroidStorage(String output) {
    for (final rawLine in output.split('\n')) {
      final columns = rawLine.trim().split(RegExp(r'\s+'));
      if (columns.length < 6 || columns.last != '/data') continue;
      final totalKb = int.tryParse(columns[columns.length - 5]);
      final usedKb = int.tryParse(columns[columns.length - 4]);
      final availableKb = int.tryParse(columns[columns.length - 3]);
      if (totalKb == null) continue;
      return DeviceStorageInfo(
        totalBytes: totalKb * 1024,
        usedBytes: usedKb != null ? usedKb * 1024 : null,
        availableBytes: availableKb != null ? availableKb * 1024 : null,
      );
    }
    return const DeviceStorageInfo();
  }

  DeviceDisplayInfo _parseAndroidDisplay({
    required String sizeOutput,
    required String densityOutput,
    required String displayDumpOutput,
  }) {
    final sizeMatch =
        RegExp(r'Override size:\s*(\d+)x(\d+)').firstMatch(sizeOutput) ??
        RegExp(r'Physical size:\s*(\d+)x(\d+)').firstMatch(sizeOutput);
    final densityMatch =
        RegExp(r'Override density:\s*(\d+)').firstMatch(densityOutput) ??
        RegExp(r'Physical density:\s*(\d+)').firstMatch(densityOutput);
    final refreshMatch = RegExp(r'refreshRate=([\d.]+)')
        .firstMatch(displayDumpOutput);
    final rotationMatch = RegExp(r'\brotation=(\d)')
        .firstMatch(displayDumpOutput);

    DisplayOrientation? orientation;
    final rotation = rotationMatch != null
        ? int.tryParse(rotationMatch.group(1)!)
        : null;
    if (rotation != null) {
      orientation = (rotation == 0 || rotation == 2)
          ? DisplayOrientation.portrait
          : DisplayOrientation.landscape;
    }

    return DeviceDisplayInfo(
      widthPx: sizeMatch != null ? int.tryParse(sizeMatch.group(1)!) : null,
      heightPx: sizeMatch != null ? int.tryParse(sizeMatch.group(2)!) : null,
      densityDpi: densityMatch != null
          ? int.tryParse(densityMatch.group(1)!)
          : null,
      refreshRateHz: refreshMatch != null
          ? double.tryParse(refreshMatch.group(1)!)
          : null,
      orientation: orientation,
    );
  }

  bool? _parseAndroidBoolSetting(String output) {
    return switch (output.trim()) {
      '1' => true,
      '0' => false,
      _ => null,
    };
  }

  String? _parseAndroidIpAddress(String output) {
    return RegExp(r'inet (\d+\.\d+\.\d+\.\d+)').firstMatch(output)?.group(1);
  }

  /// Splits a `gsm.operator.numeric` MCC+MNC string (e.g. `"311480"`) into its
  /// 3-digit MCC and (2 or 3-digit) MNC parts.
  ({String mcc, String mnc})? _splitMccMnc(String? numeric) {
    if (numeric == null) return null;
    final trimmed = numeric.trim();
    if (!RegExp(r'^\d{5,6}$').hasMatch(trimmed)) return null;
    return (mcc: trimmed.substring(0, 3), mnc: trimmed.substring(3));
  }

  Future<WirelessServiceDiscoveryResult> discoverMdnsServices() async {
    try {
      final result = await runText(['mdns', 'services']);
      if (!result.isSuccess) {
        final details = describeCommandFailure(
          'Failed to discover wireless ADB services.',
          result,
        );
        logError('Failed to discover wireless ADB services', details);
        return WirelessServiceDiscoveryResult.failure(error: details);
      }

      final services = <WirelessDebugService>[];
      for (final rawLine in result.stdout.split('\n')) {
        final line = rawLine.trim();
        if (line.isEmpty ||
            line.startsWith('List of discovered mdns services')) {
          continue;
        }

        final match = RegExp(
          r'^(.+?)\s+(_adb-tls-(?:connect|pairing)\._tcp)\.?\s+([^\s:]+):(\d+)$',
        ).firstMatch(line);
        if (match == null) {
          continue;
        }

        final port = int.tryParse(match.group(4)!);
        if (port == null) {
          continue;
        }

        services.add(
          WirelessDebugService(
            name: match.group(1)!.trim(),
            type: _parseMdnsServiceType(match.group(2)!),
            host: match.group(3)!.trim(),
            port: port,
          ),
        );
      }

      services.sort((left, right) {
        final typeOrder = left.type.index.compareTo(right.type.index);
        if (typeOrder != 0) return typeOrder;
        final hostOrder = left.host.compareTo(right.host);
        if (hostOrder != 0) return hostOrder;
        return left.port.compareTo(right.port);
      });

      return WirelessServiceDiscoveryResult.success(services: services);
    } catch (error) {
      logError('Exception while discovering mdns services', error);
      return WirelessServiceDiscoveryResult.failure(
        error:
            'Failed to discover wireless ADB services: ${describeError(error)}',
      );
    }
  }

  Future<DeviceCommandResult> pairDevice({
    required String address,
    required String pairingCode,
  }) async {
    logInfo('Pairing with $address…');
    try {
      final result = await runText(['pair', address, pairingCode]);
      if (!result.isSuccess) {
        final details = describeCommandFailure(
          'Failed to pair with $address.',
          result,
        );
        logError('Pair command failed for $address', details);
        return DeviceCommandResult.failure(error: details);
      }

      final message = result.combinedOutput;
      logSuccess('Paired with $address');
      return DeviceCommandResult.success(
        message: message.isEmpty
            ? 'Successfully paired with $address.'
            : message,
      );
    } catch (error) {
      logError('Exception while pairing with $address', error);
      return DeviceCommandResult.failure(
        error: 'Failed to pair with $address: ${describeError(error)}',
      );
    }
  }

  Future<DeviceCommandResult> connectDevice(String address) async {
    logInfo('Connecting to $address…');
    try {
      final result = await runText(['connect', address]);
      final output = result.combinedOutput;
      final failed =
          !result.isSuccess || output.toLowerCase().contains('failed');

      if (failed) {
        final details = describeCommandFailure(
          'Failed to connect to $address.',
          result,
        );
        logError('Connect command failed for $address', details);
        return DeviceCommandResult.failure(error: details);
      }

      logSuccess('Connected to $address');
      return DeviceCommandResult.success(
        message: output.isEmpty ? 'Connected to $address.' : output,
      );
    } catch (error) {
      logError('Exception while connecting to $address', error);
      return DeviceCommandResult.failure(
        error: 'Failed to connect to $address: ${describeError(error)}',
      );
    }
  }

  Future<DeviceCommandResult> installApk({
    required String deviceId,
    required String apkPath,
  }) async {
    try {
      // -r replaces an installed copy; -t accepts android:testOnly builds,
      // which is what Android Studio's Run button produces.
      final result = await runText([
        '-s',
        deviceId,
        'install',
        '-r',
        '-t',
        apkPath,
      ]);
      final output = result.combinedOutput;
      final failed = !result.isSuccess || _looksLikeInstallFailure(output);

      if (failed) {
        final details = describeCommandFailure(
          'Failed to install APK on $deviceId.',
          result,
        );
        logError('APK install failed for $deviceId', details);
        return DeviceCommandResult(
          error: describeAdbInstallFailure(output) ?? details,
          installConflict: _installConflict(output, apkPath),
        );
      }

      return DeviceCommandResult.success(
        message: output.isEmpty ? 'Installed APK on $deviceId.' : output,
      );
    } catch (error) {
      logError('Exception while installing APK on $deviceId', error);
      return DeviceCommandResult.failure(
        error: 'Failed to install APK on $deviceId: ${describeError(error)}',
      );
    }
  }

  /// The conflict a failed install hit, when uninstalling the device's copy
  /// would clear it. adb names the package for a signature mismatch only, so
  /// otherwise it is read from the APK; without one there is nothing to
  /// uninstall, and so no conflict to offer.
  AppInstallConflict? _installConflict(String output, String apkPath) {
    final conflict = adbInstallConflict(output);
    if (conflict == null) return null;
    final packageName =
        conflict.packageName ?? ApkIconExtractor.readPackageName(apkPath);
    if (packageName == null) return null;
    return AppInstallConflict(kind: conflict.kind, packageName: packageName);
  }

  Future<Map<String, String>> getPidToPackageMap(String deviceId) async {
    try {
      final result = await runText(['-s', deviceId, 'shell', 'ps', '-A']);
      final pidToPackage = <String, String>{};

      for (final line in result.stdout.split('\n').skip(1)) {
        if (line.trim().isEmpty) continue;

        final parts = line.trim().split(RegExp(r'\s+'));
        if (parts.length >= 9) {
          pidToPackage[parts[1]] = parts[8];
        }
      }

      return pidToPackage;
    } catch (error) {
      logError('Failed to read PID->package map for $deviceId', error);
      return const {};
    }
  }

  ToolStreamSession<LogEntry> startLogcat(String deviceId) => streamLogLines(
    ['-s', deviceId, 'logcat', '-v', 'long'],
    parser: LogcatParser(),
    tag: 'adb logcat',
    subject: deviceId,
  );

  Future<void> stopLogcat(String deviceId) async {
    logInfo('Stopping logcat for $deviceId');
    await runText(['-s', deviceId, 'shell', 'pkill', 'logcat']);
  }

  /// Best-effort `adb reconnect <id>` to recover a wedged USB/TCP transport.
  /// The device briefly bounces (drops offline then re-enumerates), which the
  /// device watcher observes and reflects in the device list.
  Future<void> reconnectDevice(String deviceId) async {
    logInfo('Reconnecting $deviceId');
    try {
      await runText(['-s', deviceId, 'reconnect']);
    } catch (error) {
      logError('Failed to reconnect $deviceId', error);
    }
  }

  /// Returns true when the device answers a lightweight shell round-trip within
  /// [timeout]. A healthy (even idle) device replies almost immediately, while
  /// a wedged transport hangs — so the timeout elapses and this returns false.
  Future<bool> pingDevice(
    String deviceId, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    Process? process;
    try {
      process = await startProcess(['-s', deviceId, 'shell', 'true']);
      final exitCode = await process.exitCode.timeout(
        timeout,
        onTimeout: () {
          process?.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
      return exitCode == 0;
    } catch (error) {
      logError('Liveness probe failed for $deviceId', error);
      return false;
    }
  }

  // ── Emulators ────────────────────────────────────────────────────────────

  /// True for a serial adb assigns to a local emulator (`emulator-5554`).
  ///
  /// The `emu` subcommand exists only on an emulator's console transport, so
  /// this guard is what stops a poll over a mixed device list from spawning a
  /// doomed adb call per physical phone.
  static bool isEmulatorSerial(String deviceId) =>
      _emulatorSerialPattern.hasMatch(deviceId);

  static final RegExp _emulatorSerialPattern = RegExp(r'^emulator-\d+$');

  /// The AVD a running emulator was booted from, or `null` when [deviceId] is
  /// not an emulator or its console did not answer.
  ///
  /// This is the only link between a booted emulator and the AVD it came from:
  /// the serial carries a console port, not a name.
  Future<String?> emulatorAvdName(
    String deviceId, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (!isEmulatorSerial(deviceId)) return null;

    try {
      final result = await runTextWithTimeout([
        '-s',
        deviceId,
        'emu',
        'avd',
        'name',
      ], timeout: timeout);
      return parseEmulatorAvdName(result);
    } catch (error) {
      logError('Failed to read the AVD name of $deviceId', error);
      return null;
    }
  }

  /// The emulator console answers with the value and then its acknowledgement
  /// line — `OK` on success, `KO` with a reason on failure. Neither is part of
  /// the name.
  String? parseEmulatorAvdName(ToolCommandResult result) {
    if (!result.isSuccess) return null;

    for (final line in const LineSplitter().convert(result.stdout)) {
      final value = line.trim();
      if (value.isEmpty || value == 'OK') continue;
      if (value.startsWith('KO')) return null;
      return value;
    }
    return null;
  }

  /// Asks a running emulator to shut itself down (`adb emu kill`).
  ///
  /// Killable, unlike `Process.run`: a wedged emulator console accepts the
  /// connection and then never answers, so an uninterruptible call would hang
  /// the caller for good.
  Future<DeviceCommandResult> killEmulator(
    String deviceId, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (!isEmulatorSerial(deviceId)) {
      return DeviceCommandResult.failure(
        error: '$deviceId is not a local emulator.',
      );
    }

    logInfo('Stopping emulator $deviceId');
    try {
      final result = await runTextWithTimeout([
        '-s',
        deviceId,
        'emu',
        'kill',
      ], timeout: timeout);

      if (!result.isSuccess) {
        final details = describeCommandFailure(
          'Failed to stop $deviceId.',
          result,
        );
        logError('Emulator kill failed for $deviceId', details);
        return DeviceCommandResult.failure(error: details);
      }

      logSuccess('Stopped emulator $deviceId');
      return DeviceCommandResult.success(message: 'Stopping $deviceId\u2026');
    } catch (error) {
      logError('Exception while stopping $deviceId', error);
      return DeviceCommandResult.failure(
        error: 'Failed to stop $deviceId: ${describeError(error)}',
      );
    }
  }

  Future<void> clearLogs(String deviceId) async {
    logInfo('Clearing adb logcat buffer for $deviceId');
    await runText(['-s', deviceId, 'logcat', '-c']);
  }

  /// Captures the device framebuffer as PNG bytes via `screencap`.
  Future<Uint8List> captureScreenshotPng(String deviceId) async {
    final bytes = await runBytes([
      '-s',
      deviceId,
      'exec-out',
      'screencap',
      '-p',
    ]);
    return Uint8List.fromList(bytes);
  }

  /// Starts `screenrecord` writing to [devicePath] on the device. Stop it with
  /// [signalStopScreenRecord] (so the mp4 is finalized), then [pullFile] it.
  Future<Process> startScreenRecord(
    String deviceId,
    String devicePath, {
    int? bitRate,
    int? timeLimitSeconds,
  }) {
    final args = <String>['-s', deviceId, 'shell', 'screenrecord'];
    if (bitRate != null) args.addAll(['--bit-rate', '$bitRate']);
    if (timeLimitSeconds != null) {
      args.addAll(['--time-limit', '$timeLimitSeconds']);
    }
    args.add(devicePath);
    return startProcess(args);
  }

  /// Sends SIGINT to `screenrecord` so it flushes and finalizes the mp4.
  Future<void> signalStopScreenRecord(String deviceId) async {
    await runText(['-s', deviceId, 'shell', 'pkill', '-INT', 'screenrecord']);
  }

  Future<void> pullFile(String deviceId, String devicePath, String localPath) {
    return runText(['-s', deviceId, 'pull', devicePath, localPath]);
  }

  Future<void> removeFile(String deviceId, String devicePath) {
    return runText(['-s', deviceId, 'shell', 'rm', '-f', devicePath]);
  }

  Future<int> getUserRotation(String deviceId) async {
    final result = await runText([
      '-s',
      deviceId,
      'shell',
      'settings',
      'get',
      'system',
      'user_rotation',
    ]);
    return int.tryParse(result.stdout.trim()) ?? 0;
  }

  /// Forces the device display [rotation] (0–3). Disables auto-rotate so it
  /// sticks; the user can re-enable auto-rotate on the device afterwards.
  Future<void> setUserRotation(String deviceId, int rotation) async {
    await runText([
      '-s',
      deviceId,
      'shell',
      'settings',
      'put',
      'system',
      'accelerometer_rotation',
      '0',
    ]);
    await runText([
      '-s',
      deviceId,
      'shell',
      'settings',
      'put',
      'system',
      'user_rotation',
      '${rotation % 4}',
    ]);
  }

  Device? _parseDeviceLine(String line) {
    if (line.trim().isEmpty) return null;

    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length < 2) return null;

    final deviceId = parts[0];
    final status = parts[1];

    String? model;
    String? product;

    for (var index = 2; index < parts.length; index++) {
      if (parts[index].startsWith('model:')) {
        model = parts[index].substring('model:'.length);
      } else if (parts[index].startsWith('product:')) {
        product = parts[index].substring('product:'.length);
      }
    }

    return Device.android(deviceId, status, model: model, name: product);
  }

  WirelessDebugServiceType _parseMdnsServiceType(String rawValue) {
    return switch (rawValue.trim()) {
      '_adb-tls-connect._tcp' => WirelessDebugServiceType.connect,
      '_adb-tls-pairing._tcp' => WirelessDebugServiceType.pairing,
      _ => WirelessDebugServiceType.unknown,
    };
  }

  String? _normalizeAndroidBrand(String? brand) {
    if (brand == null) {
      return null;
    }

    final trimmed = brand.trim();
    if (trimmed.isEmpty || trimmed != trimmed.toLowerCase()) {
      return trimmed.isEmpty ? null : trimmed;
    }

    final words = trimmed.split(RegExp(r'\s+'));
    return words
        .map(
          (word) => word.isEmpty
              ? word
              : '${word[0].toUpperCase()}${word.substring(1)}',
        )
        .join(' ');
  }

  bool _looksLikeInstallFailure(String output) {
    final normalized = output.toLowerCase();
    return normalized.contains('failure [') ||
        normalized.contains('install_failed') ||
        normalized.contains('failed');
  }

  Map<String, String> _parseAndroidGetPropOutput(String stdout) {
    final properties = <String, String>{};
    final propertyPattern = RegExp(r'^\[([^\]]+)\]:\s*\[(.*)\]$');

    for (final rawLine in stdout.split('\n')) {
      final line = rawLine.trim();
      final match = propertyPattern.firstMatch(line);
      if (match == null) {
        continue;
      }

      final key = match.group(1)?.trim();
      final value = match.group(2)?.trim();
      if (key == null || key.isEmpty || value == null || value.isEmpty) {
        continue;
      }

      properties[key] = value;
    }

    return properties;
  }

  /// Forwards a free host TCP port to the abstract Unix socket [socketName]
  /// on the device (`adb forward tcp:0 localabstract:<name>`) and returns the
  /// port. Throws a [StateError] carrying adb's message when it fails.
  ///
  /// The forward lives in the adb server until [removeForward], or until the
  /// device's transport goes away — a device that drops offline even briefly
  /// loses every forward, so callers re-forward rather than reuse one.
  Future<int> forwardToAbstractSocket(
    String deviceId,
    String socketName,
  ) async {
    final result = await runTextWithTimeout([
      '-s',
      deviceId,
      'forward',
      'tcp:0',
      'localabstract:$socketName',
    ], timeout: const Duration(seconds: 10));
    final port = int.tryParse(result.stdout.trim());
    if (!result.isSuccess || port == null) {
      throw StateError(
        'adb forward to $socketName failed: ${result.combinedOutput.trim()}',
      );
    }
    return port;
  }

  /// Removes the forward on host [port]. Failures are ignored: the forward is
  /// gone either way once the device disconnects.
  Future<void> removeForward(String deviceId, int port) async {
    try {
      await runTextWithTimeout([
        '-s',
        deviceId,
        'forward',
        '--remove',
        'tcp:$port',
      ], timeout: const Duration(seconds: 10));
    } catch (_) {}
  }

  /// The lines of the device's `/proc/net/unix` containing [needle], as one
  /// `adb shell` — it runs on a poll, and bursts of adb clients starve other
  /// users of the transport (see `_deviceInfoScript`). Empty when nothing
  /// matches: `grep` exits 1 then, which is an answer, not an error.
  Future<String> grepProcNetUnix(String deviceId, String needle) async {
    final result = await runTextWithTimeout([
      '-s',
      deviceId,
      'shell',
      'grep',
      '-F',
      needle,
      '/proc/net/unix',
    ], timeout: const Duration(seconds: 10));
    return result.exitCode == 0 ? result.stdout : '';
  }

  // ── Layout inspector (docs/LAYOUT_INSPECTOR.md) ───────────────────────

  /// `uiautomator dump`'s XML on stdout, trailer and all; see
  /// `parseUiAutomatorDump`. Its own failures (`could not get idle state`)
  /// come back as text, not as an exception. ~2 s: most of it is the
  /// `uiautomator` JVM starting and waiting for the UI to go idle.
  Future<String> dumpUiHierarchy(String deviceId) async {
    final result = await runTextWithTimeout([
      '-s',
      deviceId,
      'exec-out',
      'uiautomator',
      'dump',
      '/dev/tty',
    ], timeout: const Duration(seconds: 30));
    return result.combinedOutput;
  }

  /// `dumpsys activity top`: the View tree of each visible task's top
  /// activity; see `ViewHierarchy.parse`.
  Future<String> dumpTopActivity(String deviceId) async {
    final result = await runTextWithTimeout([
      '-s',
      deviceId,
      'exec-out',
      'dumpsys',
      'activity',
      'top',
    ], timeout: const Duration(seconds: 10));
    return result.stdout;
  }

  /// Copies [localPath] to [devicePath]. Throws a [StateError] with adb's
  /// message when it fails.
  Future<void> pushFile(
    String deviceId,
    String localPath,
    String devicePath,
  ) async {
    final result = await runTextWithTimeout([
      '-s',
      deviceId,
      'push',
      localPath,
      devicePath,
    ], timeout: const Duration(seconds: 30));
    if (!result.isSuccess) {
      throw StateError('adb push failed: ${result.combinedOutput.trim()}');
    }
  }

  /// Starts [mainClass] from the dex jar at [jarPath] on the device as the
  /// shell user, the way `uiautomator` and scrcpy's server run. The process's
  /// stdin and stdout are the program's.
  Future<Process> startAppProcess(
    String deviceId, {
    required String jarPath,
    required String mainClass,
  }) => startProcess([
    '-s',
    deviceId,
    'shell',
    'CLASSPATH=$jarPath',
    'app_process',
    '/',
    mainClass,
  ]);

  Future<String?> readProcFile(String deviceId, String path) async {
    try {
      final result = await runText(['-s', deviceId, 'shell', 'cat', path]);
      if (!result.isSuccess) return null;
      return result.stdout;
    } catch (_) {
      return null;
    }
  }

  Future<List<InstalledAppInfo>> listRecentlyInstalledApps(
    String deviceId,
  ) async {
    try {
      final apps = await _dumpInstalledApps(deviceId);
      final thirdParty =
          apps
              .where((app) => !app.isSystemApp && app.installTime != null)
              .toList()
            ..sort((a, b) => b.installTime!.compareTo(a.installTime!));

      return thirdParty
          .take(5)
          .map(
            (app) => InstalledAppInfo(
              packageName: app.packageName,
              installTime: app.installTime,
            ),
          )
          .toList();
    } catch (error) {
      logError('Failed to list recently installed apps', error);
      return [];
    }
  }

  /// Full app inventory for the Apps feature — every installed package with
  /// version, system/enabled flags, and on-device APK path, alphabetized.
  /// System apps are excluded by default; pass [includeSystemApps] to see
  /// them too (there can be hundreds on a stock device).
  Future<List<AppInfo>> listApps(
    String deviceId, {
    bool includeSystemApps = false,
  }) async {
    try {
      final apps = await _dumpInstalledApps(deviceId);
      final filtered = includeSystemApps
          ? apps
          : apps.where((app) => !app.isSystemApp).toList();
      filtered.sort(
        (a, b) =>
            a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()),
      );
      return filtered;
    } catch (error) {
      logError('Failed to list apps for $deviceId', error);
      return [];
    }
  }

  Future<DeviceCommandResult> uninstallApp(
    String deviceId,
    String packageName,
  ) async {
    try {
      final result = await runText(['-s', deviceId, 'uninstall', packageName]);
      final output = result.combinedOutput;
      final failed =
          !result.isSuccess || output.toLowerCase().contains('failure');
      if (failed) {
        final details = describeCommandFailure(
          'Failed to uninstall $packageName.',
          result,
        );
        logError('Uninstall failed for $packageName on $deviceId', details);
        return DeviceCommandResult.failure(error: details);
      }

      logSuccess('Uninstalled $packageName from $deviceId');
      return DeviceCommandResult.success(message: 'Uninstalled $packageName.');
    } catch (error) {
      logError('Exception while uninstalling $packageName on $deviceId', error);
      return DeviceCommandResult.failure(
        error: 'Failed to uninstall $packageName: ${describeError(error)}',
      );
    }
  }

  /// Launches [packageName]'s launcher activity via the well-known `monkey`
  /// single-event trick (`-p <pkg> -c android.intent.category.LAUNCHER 1`) —
  /// works without first resolving the app's actual launch component.
  Future<DeviceCommandResult> launchApp(
    String deviceId,
    String packageName,
  ) async {
    try {
      final result = await runText([
        '-s',
        deviceId,
        'shell',
        'monkey',
        '-p',
        packageName,
        '-c',
        'android.intent.category.LAUNCHER',
        '1',
      ]);
      final output = result.combinedOutput.toLowerCase();
      final failed =
          !result.isSuccess ||
          output.contains('no activities found') ||
          output.contains('aborting');
      if (failed) {
        final details = describeCommandFailure(
          'Failed to open $packageName.',
          result,
        );
        logError('Launch failed for $packageName on $deviceId', details);
        return DeviceCommandResult.failure(error: details);
      }

      return DeviceCommandResult.success(message: 'Opened $packageName.');
    } catch (error) {
      logError('Exception while launching $packageName on $deviceId', error);
      return DeviceCommandResult.failure(
        error: 'Failed to open $packageName: ${describeError(error)}',
      );
    }
  }

  Future<DeviceCommandResult> forceStopApp(
    String deviceId,
    String packageName,
  ) async {
    try {
      final result = await runText([
        '-s',
        deviceId,
        'shell',
        'am',
        'force-stop',
        packageName,
      ]);
      if (!result.isSuccess) {
        final details = describeCommandFailure(
          'Failed to force-stop $packageName.',
          result,
        );
        logError('Force-stop failed for $packageName on $deviceId', details);
        return DeviceCommandResult.failure(error: details);
      }
      return DeviceCommandResult.success(
        message: 'Force-stopped $packageName.',
      );
    } catch (error) {
      logError(
        'Exception while force-stopping $packageName on $deviceId',
        error,
      );
      return DeviceCommandResult.failure(
        error: 'Failed to force-stop $packageName: ${describeError(error)}',
      );
    }
  }

  /// Wipes [packageName]'s data and cache via `pm clear` — irreversible, the
  /// caller must confirm with the user first.
  Future<DeviceCommandResult> clearAppData(
    String deviceId,
    String packageName,
  ) async {
    try {
      final result = await runText([
        '-s',
        deviceId,
        'shell',
        'pm',
        'clear',
        packageName,
      ]);
      final output = result.combinedOutput;
      final failed =
          !result.isSuccess || !output.toLowerCase().contains('success');
      if (failed) {
        final details = describeCommandFailure(
          'Failed to clear data for $packageName.',
          result,
        );
        logError('Clear data failed for $packageName on $deviceId', details);
        return DeviceCommandResult.failure(error: details);
      }

      return DeviceCommandResult.success(
        message: 'Cleared data for $packageName.',
      );
    } catch (error) {
      logError(
        'Exception while clearing data for $packageName on $deviceId',
        error,
      );
      return DeviceCommandResult.failure(
        error: 'Failed to clear data for $packageName: ${describeError(error)}',
      );
    }
  }

  /// Opens the OS "App info" settings screen for [packageName].
  Future<void> openAppInfoSettings(String deviceId, String packageName) async {
    await runText([
      '-s',
      deviceId,
      'shell',
      'am',
      'start',
      '-a',
      'android.settings.APPLICATION_DETAILS_SETTINGS',
      '-d',
      'package:$packageName',
    ]);
  }

  /// Resolves the on-device path to [packageName]'s base APK (preferred over
  /// any split APKs) via `pm path`, for icon extraction.
  Future<String?> getApkPath(String deviceId, String packageName) async {
    try {
      final result = await runText([
        '-s',
        deviceId,
        'shell',
        'pm',
        'path',
        packageName,
      ]);
      if (!result.isSuccess) return null;

      String? firstPath;
      for (final rawLine in result.stdout.split('\n')) {
        final line = rawLine.trim();
        if (!line.startsWith('package:')) continue;
        final path = line.substring('package:'.length).trim();
        firstPath ??= path;
        if (path.endsWith('base.apk')) return path;
      }
      return firstPath;
    } catch (error) {
      logError(
        'Failed to resolve APK path for $packageName on $deviceId',
        error,
      );
      return null;
    }
  }

  /// Parses `dumpsys package packages` into one [AppInfo] per package block —
  /// the shared source for [listApps] (full inventory) and
  /// [listRecentlyInstalledApps] (top-5 third-party by install time).
  Future<List<AppInfo>> _dumpInstalledApps(String deviceId) async {
    final pkgsResult = await runText([
      '-s',
      deviceId,
      'shell',
      'pm',
      'list',
      'packages',
      '-3',
    ]);
    final thirdParty = <String>{};
    final thirdPartyEnumerated = pkgsResult.isSuccess;
    if (thirdPartyEnumerated) {
      for (final line in pkgsResult.stdout.split('\n')) {
        final trimmed = line.trim();
        if (trimmed.startsWith('package:')) {
          thirdParty.add(trimmed.substring('package:'.length));
        }
      }
    }

    final dumpsysResult = await runText([
      '-s',
      deviceId,
      'shell',
      'dumpsys',
      'package',
      'packages',
    ]);
    if (!dumpsysResult.isSuccess) return [];

    final apps = <AppInfo>[];
    String? currentPackage;
    String? versionName;
    String? versionCode;
    DateTime? firstInstall;
    DateTime? lastUpdate;
    String? codePath;
    var sawSystemFlag = false;
    var sawEnabledLine = false;
    var sawEnabledFalse = false;

    void flush() {
      final packageName = currentPackage;
      if (packageName == null) return;
      apps.add(
        AppInfo(
          packageName: packageName,
          versionName: versionName,
          versionCode: versionCode,
          isSystemApp: thirdPartyEnumerated
              ? (sawSystemFlag || !thirdParty.contains(packageName))
              : sawSystemFlag,
          isEnabled: sawEnabledLine ? !sawEnabledFalse : true,
          apkPath: codePath,
          installTime: firstInstall,
          updateTime: lastUpdate,
        ),
      );
    }

    for (final rawLine in dumpsysResult.stdout.split('\n')) {
      final line = rawLine.trim();

      final pkgMatch = RegExp(r'^Package\s*\[([^\]]+)\]').firstMatch(line);
      if (pkgMatch != null) {
        flush();
        currentPackage = pkgMatch.group(1)!;
        versionName = null;
        versionCode = null;
        firstInstall = null;
        lastUpdate = null;
        codePath = null;
        sawSystemFlag = false;
        sawEnabledLine = false;
        sawEnabledFalse = false;
        continue;
      }
      if (currentPackage == null) continue;

      final versionNameMatch = RegExp(r'versionName=(\S+)').firstMatch(line);
      if (versionNameMatch != null) versionName = versionNameMatch.group(1);

      final versionCodeMatch = RegExp(r'versionCode=(\d+)').firstMatch(line);
      if (versionCodeMatch != null) versionCode = versionCodeMatch.group(1);

      final firstInstallMatch = RegExp(
        r'firstInstallTime=(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})',
      ).firstMatch(line);
      if (firstInstallMatch != null) {
        firstInstall = DateTime.tryParse(firstInstallMatch.group(1)!);
      }

      final lastUpdateMatch = RegExp(
        r'lastUpdateTime=(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}:\d{2})',
      ).firstMatch(line);
      if (lastUpdateMatch != null) {
        lastUpdate = DateTime.tryParse(lastUpdateMatch.group(1)!);
      }

      final codePathMatch = RegExp(r'^codePath=(.+)$').firstMatch(line);
      if (codePathMatch != null) codePath = codePathMatch.group(1)!.trim();

      if (line.startsWith('flags=') || line.startsWith('pkgFlags=')) {
        if (line.contains('SYSTEM')) sawSystemFlag = true;
      }

      if (!sawEnabledLine) {
        final enabledMatch = RegExp(r'\benabled=(\d+)').firstMatch(line);
        if (enabledMatch != null) {
          sawEnabledLine = true;
          final value = int.tryParse(enabledMatch.group(1)!) ?? 0;
          // COMPONENT_ENABLED_STATE_DISABLED = 2,
          // COMPONENT_ENABLED_STATE_DISABLED_USER = 3.
          sawEnabledFalse = value == 2 || value == 3;
        }
      }
    }
    flush();

    return apps;
  }
}

/// Splits `adb track-devices` output into its frames.
///
/// Each frame is four hex digits giving the payload length in bytes, then the
/// payload: the device lines `adb devices -l` prints, without its header, one
/// per device. An empty list is a bare `0000` with no newline at all, so
/// reading the output line by line both multiplies one change by the number
/// of devices and never sees the last device leave.
class TrackDevicesFrameDecoder {
  static const int _headerLength = 4;
  static final RegExp _header = RegExp(r'^[0-9a-fA-F]{4}$');

  final List<int> _buffer = [];

  /// Adds a chunk of output and returns the payloads of every frame it
  /// completed, in order (none while a frame is still partial). Returns null,
  /// and drops what it had buffered, when the output is not framed as
  /// expected.
  List<String>? add(List<int> chunk) {
    _buffer.addAll(chunk);
    final payloads = <String>[];
    var offset = 0;
    while (_buffer.length - offset >= _headerLength) {
      final header = String.fromCharCodes(
        _buffer.sublist(offset, offset + _headerLength),
      );
      if (!_header.hasMatch(header)) {
        _buffer.clear();
        return null;
      }
      final end = offset + _headerLength + int.parse(header, radix: 16);
      if (_buffer.length < end) break;
      payloads.add(
        utf8.decode(
          _buffer.sublist(offset + _headerLength, end),
          allowMalformed: true,
        ),
      );
      offset = end;
    }
    _buffer.removeRange(0, offset);
    return payloads;
  }
}
