import 'dart:async';

import 'package:flutter/widgets.dart';

import '../services/live_data_sync.dart';

/// Mix into list screens so they re-fetch once on resume (and optionally once
/// after open). Pass [interval] only if a screen truly needs periodic polling.
mixin LiveRefreshMixin<T extends StatefulWidget> on State<T> {
  Timer? _liveRefreshTimer;
  AppLifecycleListener? _liveRefreshLifecycle;
  bool _liveRefreshBusy = false;
  bool _liveRefreshStopped = false;

  /// Call from initState after the first load is scheduled.
  /// Default: resume-only (no timer). Saved lists are not re-polled forever.
  void startLiveRefresh(
    Future<void> Function() refresh, {
    Duration? interval,
    bool immediate = false,
  }) {
    _liveRefreshLifecycle = AppLifecycleListener(
      onResume: () => unawaited(_runLiveRefresh(refresh)),
    );
    _liveRefreshTimer?.cancel();
    _liveRefreshTimer = null;
    if (interval != null) {
      _liveRefreshTimer = Timer.periodic(
        interval,
        (_) => unawaited(_runLiveRefresh(refresh)),
      );
    }
    if (immediate) {
      // Never refresh synchronously from initState — notifyListeners during
      // build crashes Provider / Tooltip tickers.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_liveRefreshStopped && mounted) {
          unawaited(_runLiveRefresh(refresh));
        }
      });
    }
  }

  Future<void> _runLiveRefresh(Future<void> Function() refresh) async {
    if (_liveRefreshStopped || !mounted || _liveRefreshBusy) return;
    // Invoice edit pauses global sync — skip list polls underneath so Save /
    // line hydrate are not starved by payment-book / cheque / invoice lists.
    if (LiveDataSync.isPaused) return;
    _liveRefreshBusy = true;
    try {
      await refresh();
    } catch (_) {
      // Fetch may finish after the page is popped.
    } finally {
      _liveRefreshBusy = false;
    }
  }

  /// Call from dispose before super.dispose().
  void stopLiveRefresh() {
    _liveRefreshStopped = true;
    _liveRefreshTimer?.cancel();
    _liveRefreshTimer = null;
    _liveRefreshLifecycle?.dispose();
    _liveRefreshLifecycle = null;
  }
}
