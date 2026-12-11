import 'dart:io';
import 'package:path_provider/path_provider.dart';
import '../store/sync_store.dart';
import '../adapter/sync_adapter.dart';
import '../core/sync_config.dart';
import '../network/connectivity_service.dart';
import '../retry/retry_policy.dart';
import '../conflict/conflict_detector.dart';
import 'background_sync_config.dart';
import 'background_sync_controller.dart';
import 'background_sync_service.dart';
import 'android/android_background_sync.dart';
import 'offline_sync_worker.dart';
import 'ios/ios_background_sync.dart';

/// Manages background sync registration and execution.
///
/// This class bridges the gap between OfflineSyncManager and
/// platform-specific background sync implementations.
///
/// It handles:
/// - Platform detection (Android vs iOS)
/// - Background sync registration/unregistration
/// - Providing sync callback to platform implementations
///
/// On Android, WorkManager runs sync in a new isolate, so it cannot call
/// closures from this object. Pass [androidDispatcher], a top-level
/// `@pragma('vm:entry-point')` function that calls [OfflineSyncWorker.handle].
/// On iOS, background fetch runs the [adapterFactory] / [storeFactory]
/// closures while the app is suspended in memory.
class BackgroundSyncManager {
  final Future<SyncAdapter> Function()? _adapterFactory;
  final Function? _androidDispatcher;
  final Future<SyncStore> Function()? _storeFactory;
  final SyncConfig? _config;
  final Future<ConnectivityService?> Function()? _connectivityServiceFactory;
  final RetryPolicy? _retryPolicy;
  final ConflictDetector? _conflictDetector;
  final BackgroundSyncConfig _backgroundConfig;
  BackgroundSyncController? _controller;
  bool _isRegistered = false;

  /// Creates a [BackgroundSyncManager].
  ///
  /// [androidDispatcher] - Top-level entry point for Android WorkManager
  /// (required for Android background sync)
  /// [adapterFactory] - Factory that creates the SyncAdapter (used on iOS)
  /// [storeFactory] - Optional factory function that creates SyncStore (defaults to HiveSyncStore)
  /// [backgroundConfig] - Background sync configuration
  /// [config] - Optional sync configuration
  /// [connectivityServiceFactory] - Optional factory for ConnectivityService
  /// [retryPolicy] - Optional retry policy
  /// [conflictDetector] - Optional conflict detector
  BackgroundSyncManager({
    Function? androidDispatcher,
    Future<SyncAdapter> Function()? adapterFactory,
    Future<SyncStore> Function()? storeFactory,
    required BackgroundSyncConfig backgroundConfig,
    SyncConfig? config,
    Future<ConnectivityService?> Function()? connectivityServiceFactory,
    RetryPolicy? retryPolicy,
    ConflictDetector? conflictDetector,
  })  : _androidDispatcher = androidDispatcher,
        _adapterFactory = adapterFactory,
        _storeFactory = storeFactory,
        _backgroundConfig = backgroundConfig,
        _config = config,
        _connectivityServiceFactory = connectivityServiceFactory,
        _retryPolicy = retryPolicy,
        _conflictDetector = conflictDetector {
    _controller = _createController();
  }

  /// Creates the appropriate platform-specific controller.
  BackgroundSyncController? _createController() {
    if (!_backgroundConfig.enabled) {
      return null;
    }

    if (Platform.isAndroid) {
      return AndroidBackgroundSyncController(
        config: _backgroundConfig,
        dispatcher: _androidDispatcher,
      );
    }

    final adapterFactory = _adapterFactory;
    if (adapterFactory == null) {
      return null;
    }

    // iOS background fetch calls back into this isolate.
    Future<bool> syncCallback() async {
      // Get Hive path for background isolate
      String? hivePath;
      try {
        final dir = await getApplicationDocumentsDirectory();
        hivePath = dir.path;
      } catch (e) {
        // Fallback to default if path cannot be determined
        hivePath = null;
      }

      return await BackgroundSyncService.executeBackgroundSync(
        adapterFactory: adapterFactory,
        storeFactory: _storeFactory,
        config: _config,
        connectivityServiceFactory: _connectivityServiceFactory,
        retryPolicy: _retryPolicy,
        conflictDetector: _conflictDetector,
        hivePath: hivePath,
      );
    }

    if (Platform.isIOS) {
      return IOSBackgroundSyncController(
        config: _backgroundConfig,
        syncCallback: syncCallback,
      );
    }

    // Unsupported platform
    return null;
  }

  /// Enables and registers background sync.
  Future<void> enable() async {
    if (_isRegistered) {
      return;
    }

    _controller ??= _createController();

    if (_controller != null) {
      await _controller!.register();
      _isRegistered = true;
    }
  }

  /// Disables and unregisters background sync.
  Future<void> disable() async {
    if (!_isRegistered) {
      return;
    }

    if (_controller != null) {
      await _controller!.unregister();
      _isRegistered = false;
    }
  }

  /// Asks the OS to run one sync as soon as its constraints hold (for
  /// example, once the device is back online), even if the app is closed by
  /// then. Call it when work is queued while offline or when the app goes to
  /// the background with pending tasks.
  ///
  /// Android only for now; returns false elsewhere or when disabled.
  Future<bool> requestSyncWhenOnline({Duration delay = Duration.zero}) async {
    final controller = _controller ??= _createController();
    if (controller is AndroidBackgroundSyncController) {
      return controller.requestOneOffSync(delay: delay);
    }
    return false;
  }

  /// Checks if background sync is currently registered.
  Future<bool> isEnabled() async {
    if (_controller == null) {
      return false;
    }
    return await _controller!.isRegistered();
  }
}
