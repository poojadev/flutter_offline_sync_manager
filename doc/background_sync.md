# Background Sync

This document explains background sync capabilities, platform differences, and limitations.

## Overview

Background sync allows the sync engine to run when the app is not in the foreground. This is **best-effort** and **OS-controlled** - the operating system decides when and if to execute background work.

## Platform Differences

### Android

Uses **WorkManager** for background execution.

**Characteristics:**
- Minimum interval: 15 minutes (Android requirement)
- Respects battery and network constraints
- Can be delayed by Doze mode
- Works even if app is force-stopped (after restart)

**Constraints:**
- Requires network (if configured)
- Can require charging (if configured)
- Battery not low (if configured)
- Minimum 15-minute intervals

### iOS

Uses **background fetch** for background execution.

**Characteristics:**
- OS-controlled frequency (not guaranteed)
- Based on user behavior patterns
- May not execute if user doesn't use app frequently
- Time-limited execution (~30 seconds)

**Constraints:**
- Best-effort (no guarantees)
- OS decides when to run
- Limited execution time
- May not run if battery is low

## Best-Effort Guarantee

**Important:** Background sync is **best-effort**. This means:

- ✅ **May** run in the background
- ❌ **Not guaranteed** to run
- ❌ **Not guaranteed** frequency
- ❌ **Not guaranteed** execution time

**Recommendation:** Don't rely solely on background sync. Use it as a supplement to foreground sync.

## Configuration

### Android setup

WorkManager runs the job in a new Dart isolate, which cannot see your app's
objects or closures. You give it a **top-level** function that builds
everything it needs:

```dart
// main.dart, at the top level (not inside a class or a closure)
@pragma('vm:entry-point')
void offlineSyncDispatcher() {
  OfflineSyncWorker.handle(() async {
    final store = SqliteSyncStore(databaseFactory: databaseFactory);
    await store.initialize();
    return OfflineSyncManager(
      store: store,
      adapter: RestSyncAdapter(config: myRestConfig),
    );
  });
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final syncManager = OfflineSyncManager(store: store, adapter: adapter);

  // While the app is running, background jobs hand their work to this
  // manager instead of opening the queue from a second isolate.
  final handle = OfflineSyncWorker.attachForeground(syncManager);

  final background = BackgroundSyncManager(
    androidDispatcher: offlineSyncDispatcher,
    backgroundConfig: BackgroundSyncConfig.enabled(
      minInterval: const Duration(minutes: 30),
    ),
  );
  await background.enable(); // safe to call on every start

  runApp(MyApp(syncManager: syncManager));
}
```

Build the same store (same database path or Hive box) and the same adapter in
the dispatcher as in `main`. Anything the adapter needs, such as an auth
token, must be read from storage there; it cannot be passed in.

**Sync as soon as the network is back, even after the app is closed:**

```dart
await syncManager.enqueue(...);
if (!await connectivity.isOnline()) {
  await background.requestSyncWhenOnline();
}
```

Repeated calls while one request is pending are ignored.

**What the job returns to WorkManager**

| Outcome | Result | WorkManager does |
| --- | --- | --- |
| Sync ran (even if some tasks failed) | `true` | Waits for the next period; failed tasks keep their own backoff |
| Offline, paused or circuit breaker open | `false` | Retries with exponential backoff from 30 s |
| Store or adapter could not be built | `false` | Retries |
| Still running after 9 minutes | `false` | Retries; unconfirmed tasks stay pending (at-least-once) |

If the app schedules its own WorkManager tasks, pass `onOtherTask` to
`OfflineSyncWorker.handle`, because an app can register only one dispatcher.

**Which store to use with background sync.** SQLite is safer: it locks the
database file, so two isolates can open it. Hive is not built for
multi-isolate access. The foreground handoff covers the usual case (app open
while the job fires), but if you use Hive, keep the app's box closed while
the app is in the background.

### iOS setup

iOS background fetch calls back into the running app, so closures work:

```dart
final background = BackgroundSyncManager(
  androidDispatcher: offlineSyncDispatcher,
  adapterFactory: () async => MySyncAdapter(),
  storeFactory: () async => HiveSyncStore(),
  backgroundConfig: BackgroundSyncConfig.enabled(),
);
await background.enable();
```

iOS only runs this while the app is suspended in memory, not after it has
been terminated.

### Configuration Options

- `enabled`: Enable/disable background sync
- `minInterval`: Minimum time between syncs (15 min for Android)
- `requiresNetwork`: Only sync when online
- `requiresCharging`: Only sync when charging (Android)
- `allowLowBattery`: Allow sync when battery is low

## How It Works

### Android (WorkManager)

1. `enable()` registers periodic work with WorkManager (updated in place on later calls)
2. WorkManager schedules it based on the constraints (network, charging, battery)
3. When the job runs, Android starts your `offlineSyncDispatcher` in a new isolate
4. `OfflineSyncWorker` first asks a running app to sync (foreground handoff)
5. If no app answers, it calls your factory, runs one `sync()` and disposes the manager
6. The result tells WorkManager whether to retry

### iOS (Background Fetch)

1. App registers for background fetch
2. iOS decides when to trigger fetch
3. When triggered, calls background sync service
4. Service has ~30 seconds to complete
5. Service initializes and syncs
6. Service signals completion to iOS

## Limitations

### Android Limitations

- **15-minute minimum**: Cannot sync more frequently
- **Doze mode**: May delay execution
- **Battery optimization**: Users can disable
- **Force-stop**: Work stops until app is opened again

### iOS Limitations

- **No frequency guarantee**: OS decides when to run
- **Time limit**: ~30 seconds execution time
- **User behavior**: May not run if app isn't used
- **Battery**: May not run if battery is low

## Best Practices

### 1. Don't Rely on Background Sync

Use foreground sync as primary:
```dart
// Primary: Sync on app resume
syncManager.enableAutoSync();

// Supplement: Background sync
backgroundManager.enable();
```

### 2. Handle Time Limits (iOS)

Keep background work fast:
- Sync small batches
- Don't do heavy processing
- Exit quickly if time expires

### 3. Test Background Behavior

Test on real devices:
- Test with app in background
- Test with app killed
- Test with low battery
- Test with no network

### 4. Monitor Background Execution

Use debug inspector to monitor:
```dart
debugController.events.listen((event) {
  if (event.type == SyncEventType.backgroundSyncTriggered) {
    print('Background sync triggered');
  }
});
```

## Troubleshooting

### Background Sync Not Running

**Android:**
- Check battery optimization settings
- Verify WorkManager is registered
- Check network connectivity
- Wait at least 15 minutes

**iOS:**
- Background fetch may not run if app isn't used
- Check background refresh settings
- iOS learns user patterns over time

### Background Sync Too Infrequent

- This is expected (OS-controlled)
- Use foreground sync for immediate sync
- Background sync is supplement, not primary

### Background Sync Failing

- Check adapter implementation
- Check that the dispatcher builds the same store (path, box name) as `main`
- Check that the dispatcher is top-level and has `@pragma('vm:entry-point')`;
  without the pragma, release builds strip it and the job crashes
- Check error handling in background service
- Review logs (if available)

## Alternatives

If background sync doesn't meet your needs:

1. **Foreground sync**: Sync when app is active
2. **Push notifications**: Trigger sync via push
3. **Foreground service**: Keep app active (not recommended)
4. **Periodic foreground checks**: Check on app resume

## Summary

Background sync is a **useful supplement** but not a **reliable primary** sync mechanism. Use it to:
- Catch up on missed syncs
- Reduce foreground sync load
- Improve user experience (seamless sync)

But always have foreground sync as your primary mechanism.

