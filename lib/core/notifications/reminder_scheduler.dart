// OS notifications (Module 5): the generic reminder scheduler, reused
// for budget alerts.
//
// Security slice (blueprint section 14): notification text is masked.
// It never contains amounts, account names, card numbers or notes,
// because notifications show on the lock screen.

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

/// One reminder to deliver at [at] (device-local time).
class ScheduledReminder {
  const ScheduledReminder({
    required this.id,
    required this.at,
    required this.title,
    required this.body,
  });

  final int id;
  final DateTime at;
  final String title;
  final String body;
}

abstract class ReminderScheduler {
  Future<void> initialize();

  /// Asks the user for permission to show notifications (Android 13+).
  Future<bool> requestPermission();

  Future<bool> areEnabled();

  /// Replaces every scheduled reminder with [reminders].
  Future<void> replaceScheduled(List<ScheduledReminder> reminders);

  /// Shows a notification immediately (budget alerts, test message).
  Future<void> showNow({
    required int id,
    required String title,
    required String body,
  });
}

/// Does nothing; used by tests and wherever OS notifications are off.
class NoopReminderScheduler implements ReminderScheduler {
  const NoopReminderScheduler();

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> requestPermission() async => false;

  @override
  Future<bool> areEnabled() async => false;

  @override
  Future<void> replaceScheduled(List<ScheduledReminder> reminders) async {}

  @override
  Future<void> showNow({
    required int id,
    required String title,
    required String body,
  }) async {}
}

class PlatformReminderScheduler implements ReminderScheduler {
  PlatformReminderScheduler();

  final _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;

  static const _reminderDetails = NotificationDetails(
    android: AndroidNotificationDetails(
      'bills',
      'Bills and reminders',
      channelDescription: 'Reminders for upcoming bills and recurring items',
      importance: Importance.high,
      priority: Priority.high,
      visibility: NotificationVisibility.private,
    ),
  );

  static const _alertDetails = NotificationDetails(
    android: AndroidNotificationDetails(
      'alerts',
      'Budget alerts',
      channelDescription: 'Budget warnings at 80% and 100%',
      visibility: NotificationVisibility.private,
    ),
  );

  AndroidFlutterLocalNotificationsPlugin? get _android => _plugin
      .resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin
      >();

  @override
  Future<void> initialize() async {
    if (_ready) {
      return;
    }
    tzdata.initializeTimeZones();
    try {
      final local = await FlutterTimezone.getLocalTimezone();
      tz.setLocalLocation(tz.getLocation(local.identifier));
    } catch (_) {
      // Unknown zone name: fall back to UTC offsets computed from local
      // DateTimes (scheduling still converts from local time below).
    }
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
    );
    _ready = true;
  }

  @override
  Future<bool> requestPermission() async {
    await initialize();
    return await _android?.requestNotificationsPermission() ?? false;
  }

  @override
  Future<bool> areEnabled() async {
    await initialize();
    return await _android?.areNotificationsEnabled() ?? false;
  }

  @override
  Future<void> replaceScheduled(List<ScheduledReminder> reminders) async {
    await initialize();
    await _plugin.cancelAllPendingNotifications();
    final now = DateTime.now();
    for (final reminder in reminders) {
      if (!reminder.at.isAfter(now)) {
        continue;
      }
      try {
        await _plugin.zonedSchedule(
          id: reminder.id,
          scheduledDate: tz.TZDateTime.from(reminder.at, tz.local),
          notificationDetails: _reminderDetails,
          // Inexact: needs no exact-alarm permission; may arrive a few
          // minutes late, which is fine for bill reminders.
          androidScheduleMode: AndroidScheduleMode.inexactAllowWhileIdle,
          title: reminder.title,
          body: reminder.body,
        );
      } catch (error) {
        debugPrint('Reminder scheduling failed');
      }
    }
  }

  @override
  Future<void> showNow({
    required int id,
    required String title,
    required String body,
  }) async {
    await initialize();
    await _plugin.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: _alertDetails,
    );
  }
}
