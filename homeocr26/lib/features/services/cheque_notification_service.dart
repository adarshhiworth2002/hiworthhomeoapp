import 'dart:async';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:permission_handler/permission_handler.dart';

/// Shows an in-app + system notification with message sound for cheque clearance.
class ChequeNotificationService {
  ChequeNotificationService._();

  static final FlutterLocalNotificationsPlugin _plugin =
      FlutterLocalNotificationsPlugin();
  static final AudioPlayer _player = AudioPlayer();
  static bool _initialized = false;

  /// Ids already announced this login session (so we only alert on *new* ones).
  static final Set<int> _notifiedIds = <int>{};
  static int _notificationSeq = 260721;

  static Future<void> init() async {
    if (_initialized) return;
    try {
      const android = AndroidInitializationSettings('@mipmap/ic_launcher');
      const ios = DarwinInitializationSettings();
      await _plugin.initialize(
        settings: const InitializationSettings(android: android, iOS: ios),
      );
      _initialized = true;
    } catch (e, s) {
      if (kDebugMode) debugPrint('Cheque notification init: $e\n$s');
    }
  }

  /// Notify for cheques the user has not been alerted about yet.
  ///
  /// - First open after login: alerts for all current today-cheques.
  /// - While staying in the app: alerts only when new cheque ids appear.
  static Future<void> notifyIfNeeded({
    required BuildContext context,
    required int count,
    required VoidCallback onOpen,
    Set<int> chequeIds = const {},
  }) async {
    if (!context.mounted || count <= 0) return;

    final newIds = chequeIds.isEmpty
        ? <int>{}
        : chequeIds.difference(_notifiedIds);
    final isFirstAlert = _notifiedIds.isEmpty;

    // Nothing new since last alert.
    if (!isFirstAlert && newIds.isEmpty) return;

    final alertCount = isFirstAlert
        ? count
        : (newIds.isNotEmpty ? newIds.length : count);
    if (alertCount <= 0) return;

    if (chequeIds.isNotEmpty) {
      _notifiedIds.addAll(chequeIds);
    } else {
      // No ids available — treat this count as already announced.
      _notifiedIds.add(-count);
    }

    _showInAppBanner(
      context,
      count: alertCount,
      isNewWhileOpen: !isFirstAlert,
      onOpen: onOpen,
    );
    unawaited(() async {
      await init();
      await _requestPermission();
      await _playSound();
      await _showSystemNotification(
        alertCount,
        isNewWhileOpen: !isFirstAlert,
      );
    }());
  }

  static void resetSession() {
    _notifiedIds.clear();
  }

  static Future<void> _requestPermission() async {
    try {
      final status = await Permission.notification.status;
      if (!status.isGranted) {
        await Permission.notification.request();
      }
    } catch (e, s) {
      if (kDebugMode) debugPrint('Notification permission: $e\n$s');
    }
  }

  static Future<void> _playSound() async {
    try {
      await _player.stop();
      await _player.play(AssetSource('sounds/message.wav'));
    } catch (e, s) {
      if (kDebugMode) debugPrint('Message sound: $e\n$s');
    }
  }

  static Future<void> _showSystemNotification(
    int count, {
    required bool isNewWhileOpen,
  }) async {
    try {
      const android = AndroidNotificationDetails(
        'cheque_clearance',
        'Cheque Clearance',
        channelDescription: 'Today paid cheque clearance alerts',
        importance: Importance.high,
        priority: Priority.high,
        playSound: true,
      );
      const details = NotificationDetails(
        android: android,
        iOS: DarwinNotificationDetails(presentSound: true),
      );
      final title = isNewWhileOpen
          ? 'New Cheque Clearance'
          : 'Today Cheque Clearance';
      final body = isNewWhileOpen
          ? (count == 1
              ? '1 new cheque added for today'
              : '$count new cheques added for today')
          : (count == 1
              ? '1 cheque cleared today'
              : '$count cheques cleared today');
      _notificationSeq += 1;
      await _plugin.show(
        id: _notificationSeq,
        title: title,
        body: body,
        notificationDetails: details,
      );
    } catch (e, s) {
      if (kDebugMode) debugPrint('System notification: $e\n$s');
    }
  }

  static void _showInAppBanner(
    BuildContext context, {
    required int count,
    required bool isNewWhileOpen,
    required VoidCallback onOpen,
  }) {
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentMaterialBanner();
    final text = isNewWhileOpen
        ? (count == 1
            ? '1 new cheque for today — tap to view'
            : '$count new cheques for today — tap to view')
        : (count == 1
            ? '1 cheque cleared today — tap to view'
            : '$count cheques cleared today — tap to view');
    messenger.showMaterialBanner(
      MaterialBanner(
        backgroundColor: const Color(0xFF2A2A2A),
        content: Text(
          text,
          style: const TextStyle(color: Colors.white, fontSize: 15),
        ),
        leading: const Icon(
          Icons.account_balance_outlined,
          color: Color(0xFF00BCF8),
        ),
        actions: [
          TextButton(
            onPressed: () {
              messenger.hideCurrentMaterialBanner();
              onOpen();
            },
            child: const Text(
              'Open',
              style: TextStyle(color: Color(0xFF00BCF8)),
            ),
          ),
          TextButton(
            onPressed: messenger.hideCurrentMaterialBanner,
            child: const Text('Dismiss', style: TextStyle(color: Colors.white70)),
          ),
        ],
      ),
    );

    Future<void>.delayed(const Duration(seconds: 8), () {
      messenger.hideCurrentMaterialBanner();
    });
  }
}
