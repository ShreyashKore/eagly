import 'dart:io';

import 'package:eagly/constants/app_constants.dart';
import 'package:eagly/services/app_update_service.dart';
import 'package:eagly/services/eagly_info_service.dart';
import 'package:flutter/material.dart';
import 'package:updat/updat.dart';

import 'components/update_pill.dart';
import '../../presentation/components/confirm_dialog.dart';
import '../../presentation/components/snack_bars.dart';

/// A quiet header pill that surfaces app updates. It wraps [UpdatWidget] — which
/// checks the latest GitHub release once on mount — with a compact chip that
/// matches the muted header styling.
///
/// Only *actionable* states render anything: available, downloading, and
/// ready-to-install. Checking / up-to-date / dismissed / error all collapse to
/// nothing, so the header never nags on a normal or offline launch.
class const AppUpdateChip({super.key}) extends StatefulWidget {
  @override
  State<AppUpdateChip> createState() => _AppUpdateChipState();
}

class _AppUpdateChipState extends State<AppUpdateChip> {
  /// Set before the confirm dialog opens, so a second tap cannot start another
  /// install attempt while one is in flight.
  bool _installing = false;

  @override
  Widget build(BuildContext context) {
    if (!AppUpdateService.isSupported) return const SizedBox.shrink();

    return UpdatWidget(
      appName: AppConstants.appName,
      currentVersion: EaglyInfoService.versionName,
      getLatestVersion: AppUpdateService.getLatestVersion,
      getBinaryUrl: AppUpdateService.getBinaryUrl,
      getDownloadFileLocation: AppUpdateService.getDownloadFileLocation,
      getChangelog: AppUpdateService.getChangelog,
      // `updat` defaults this to true and launches the installer from
      // `startUpdate()` the moment the download finishes, which opens the DMG
      // while Eagly is still running. [AppUpdateService.quitAndInstall] is the
      // only thing that installs, once the user confirms the Restart pill and
      // Eagly quits, so keep every automatic path off.
      openOnDownload: false,
      updateChipBuilder: _buildChip,
    );
  }

  Widget _buildChip({
    required BuildContext context,
    required String? latestVersion,
    required String appVersion,
    required UpdatStatus status,
    required void Function() checkForUpdate,
    required void Function() openDialog,
    required void Function() startUpdate,
    required Future<void> Function() launchInstaller,
    required void Function() dismissUpdate,
  }) {
    switch (status) {
      case UpdatStatus.available:
      case UpdatStatus.availableWithChangelog:
        return UpdatePill(
          icon: Icons.system_update_alt_rounded,
          label: 'Update',
          tooltip: latestVersion == null
              ? 'A new version is available'
              : 'Update available — v$latestVersion',
          onTap: openDialog,
        );
      case UpdatStatus.downloading:
        return const UpdatePill(
          busy: true,
          label: 'Updating…',
          tooltip: 'Downloading the update…',
        );
      case UpdatStatus.readyToInstall:
        return UpdatePill(
          icon: Icons.check_circle_rounded,
          label: 'Restart',
          tooltip: Platform.isMacOS
              ? 'Quit Eagly and install the update'
              : 'Quit Eagly and open the downloaded installer',
          onTap: latestVersion == null
              ? null
              : () => _confirmQuitAndInstall(
                  context,
                  latestVersion,
                  checkForUpdate,
                ),
        );
      case UpdatStatus.error:
      case UpdatStatus.checking:
      case UpdatStatus.upToDate:
      case UpdatStatus.idle:
      case UpdatStatus.dismissed:
        return const SizedBox.shrink();
    }
  }

  Future<void> _confirmQuitAndInstall(
    BuildContext context,
    String latestVersion,
    VoidCallback checkForUpdate,
  ) async {
    if (_installing) return;
    _installing = true;

    final shouldInstall = await showConfirmDialog(
      context,
      title: 'Quit Eagly to install update?',
      message: Platform.isMacOS
          ? 'Eagly will quit, install v$latestVersion and reopen. '
                'Save any unfinished work first.'
          : 'Eagly will quit, then open the downloaded v$latestVersion installer. '
                'Save any unfinished work before continuing.',
      confirmLabel: 'Quit and install',
    );
    if (!shouldInstall || !context.mounted) {
      _installing = false;
      return;
    }

    try {
      await AppUpdateService.quitAndInstall(latestVersion);
      // On success Eagly exits. The guard stays set so nothing starts a second
      // attempt while it quits.
    } on UpdateDownloadDamagedException {
      _installing = false;
      // A release published since the download would leave the memoised size
      // and digest stale: fetch fresh metadata so the new download is checked
      // against what is actually published.
      AppUpdateService.resetReleaseCache();
      if (!context.mounted) return;
      // `checkForUpdate` calls `setState` in `updat`, so the widget must still
      // be mounted. Re-checking puts the pill back to "Update".
      checkForUpdate();
      showMessageSnackBar(context, updateDownloadDamagedMessage);
    } on Object catch (error) {
      _installing = false;
      if (!context.mounted) return;
      showMessageSnackBar(context, 'Could not start the installer: $error');
    }
  }
}
