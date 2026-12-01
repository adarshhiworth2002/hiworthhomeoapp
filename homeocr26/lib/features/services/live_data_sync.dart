import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// Syncs home/list data when the app returns to the foreground.
/// Does not poll on a timer — saved website data is fetched on open / resume.
class LiveDataSync {
  LiveDataSync._();

  /// Legacy default used by older call sites; periodic polling is disabled.
  static const Duration pollInterval = Duration(seconds: 3);

  static AppLifecycleListener? _lifecycle;
  static bool _running = false;
  static bool _syncing = false;
  static int _pauseDepth = 0;
  static Future<void> Function()? _onSync;

  static bool get isRunning => _running;

  /// Nested-safe pause (e.g. while editing / saving an invoice).
  static void pause() => _pauseDepth++;

  static void resume() {
    if (_pauseDepth > 0) _pauseDepth--;
  }

  static bool get isPaused => _pauseDepth > 0;

  /// Start resume-only sync (no continuous polling). Safe to call multiple times.
  static void start({required Future<void> Function() onSync}) {
    _onSync = onSync;
    if (_running) return;
    _running = true;

    _lifecycle = AppLifecycleListener(
      onResume: () {
        unawaited(syncNow());
      },
    );

    // One warm sync after home opens — not repeated every few seconds.
    unawaited(Future<void>.delayed(const Duration(milliseconds: 400), syncNow));
  }

  static void stop() {
    _running = false;
    _onSync = null;
    _lifecycle?.dispose();
    _lifecycle = null;
  }

  static Future<void> syncNow() async {
    final sync = _onSync;
    if (sync == null || _syncing || _pauseDepth > 0) return;
    _syncing = true;
    try {
      await sync();
    } catch (e, s) {
      if (kDebugMode) debugPrint('LiveDataSync: $e\n$s');
    } finally {
      _syncing = false;
    }
  }
}
