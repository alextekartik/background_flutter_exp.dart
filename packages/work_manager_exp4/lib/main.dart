import 'dart:io';
import 'dart:isolate';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tekartik_app_flutter_mutex/mutex.dart';
import 'package:work_manager_exp4/src/client.dart';
import 'package:work_manager_exp4/src/globals.dart';
import 'package:work_manager_exp4/src/import.dart';
import 'package:work_manager_exp4/src/push_messaging_service.dart';
import 'package:work_manager_exp4/src/ui.dart';
import 'package:work_manager_exp_common/tracker_db.dart';
import 'package:work_manager_exp_common/tracker_service.dart';
import 'package:workmanager/workmanager.dart';

late TrackerService service;

const periodicTaskName = 'periodicTask';
const runOnceTaskName = 'runOnceTask';

var _id = 0;
var flip = FlutterLocalNotificationsPlugin();
void requestNotificationPermissions() {
  flip
      .resolvePlatformSpecificImplementation<
        IOSFlutterLocalNotificationsPlugin
      >()
      ?.requestPermissions(alert: true, badge: true, sound: true);
  flip
      .resolvePlatformSpecificImplementation<
        MacOSFlutterLocalNotificationsPlugin
      >()
      ?.requestPermissions(alert: true, badge: true, sound: true);
}

/// Main service entry.
///
/// The service runs for at about 3mn if not interrupted.
///
/// It:
/// - performs in loops
///   - http fetch
///   - sqflite transaction
/// Interval between two reads of the main request in [serviceBgRun].
const mainRequestPollInterval = Duration(milliseconds: 500);

/// Runs [service] work once in the background, stopping early when the main
/// isolate requests it (`mainRequestKeyName` shared data of [mutex], the
/// [mutexName] mutex by default).
Future<void> serviceBgRun(
  TrackerService service,
  String tag, {
  Mutex? mutex,
}) async {
  //var client = TrackerServiceClient();
  var mainMutex = mutex ?? Mutex(mutexName);
  var done = false;

  // Handle cancel when main request it
  () async {
    while (!done) {
      if (await mainMutex.getData<Object?>(mainRequestKeyName) == true) {
        service.isKilled = true;
      }
      await Future<void>.delayed(mainRequestPollInterval);
    }
  }().unawait();

  print('Workmanager starting serviceRun $tag');
  try {
    await service.workOnce(tag: tag);
  } finally {
    // stop polling the cancel request
    done = true;
  }

  print('Workmanager ending serviceRun $tag');
}

void callbackDispatcher() {
  print('Workmanager callbackDispatcher()');
  Workmanager().executeTask((task, inputData) async {
    _id++;
    print('Workmanager task $task ${Isolate.current.debugName} $_id');
    var success = false;
    try {
      var service = await getTrackerService();

      switch (task) {
        case Workmanager.iOSBackgroundTask:
          stderr.writeln('The iOS background fetch was triggered');
          await serviceBgRun(service, 'ios');
          break;
        case periodicTaskName:
          stderr.writeln('The Android periodic triggered');
          await serviceBgRun(service, 'back');
          break;
        case runOnceTaskName:
          stderr.writeln('The Android manually triggered');
          await serviceBgRun(service, 'trig');
          break;
      }
      success = true;
    } catch (e, st) {
      print(e);
      print(st);
    }
    return success;
  });
}

void initializeWorkmanager() {
  Workmanager().initialize(
    callbackDispatcher, // The top level function, aka callbackDispatcher
  );
}

const mutexName = 'appMutex';
const mainRequestKeyName = 'mainRequest';
Future<void> main() async {
  // needed if you intend to initialize in the `main` function
  WidgetsFlutterBinding.ensureInitialized();
  _id++;
  var mutex = Mutex(mutexName);

  await mutex.setData(mainRequestKeyName, false);
  WidgetsFlutterBinding.ensureInitialized();
  if (!kIsWeb && (Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
    sqfliteFfiInit();
  }
  service = await getTrackerService();
  initTrackerBuilders();
  initializeWorkmanager();

  /// Firebase
  await Firebase.initializeApp();
  // Periodic task registration, android only
  if (Platform.isAndroid) {
    try {
      await Workmanager().registerPeriodicTask('100', periodicTaskName);
    } catch (e) {
      print('Error #e');
    }
  }

  /// While running do every 10mn
  ///
  /// Until the app is killed somehow...
  () async {
    while (true) {
      try {
        await service.workOnce(tag: tagFront);
      } catch (_) {}

      await sleep(10 * 60 * 1000);
    }
  }().unawait();

  gPushMessagingService = PushMessagingService();
  await initLocalNotifications();
  () async {
    try {
      await gPushMessagingService.init();
    } catch (e) {
      debugPrint('push amessaging init failed $e');
    }
  }().unawait();
  runApp(const MyApp());
}

/// Initializes the local notifications ([gFlutterLocalNotificationsPlugin]):
/// a notification tapped while the app runs goes to [onNotificationResponse].
Future<void> initLocalNotifications() async {
  const initializationSettingsAndroid = AndroidInitializationSettings(
    'ic_notification',
  );
  const initializationSettingsIOS = DarwinInitializationSettings();
  const initializationSettings = InitializationSettings(
    android: initializationSettingsAndroid,
    iOS: initializationSettingsIOS,
  );
  final notificationAppLaunchDetails = !kIsWeb && Platform.isLinux
      ? null
      : await gFlutterLocalNotificationsPlugin
            .getNotificationAppLaunchDetails();
  var payload = notificationAppLaunchDetails?.notificationResponse?.payload;
  if (payload != null) {
    gSelectNotificationSubject.add(payload);
  }
  // A tap while the app runs (main isolate). A background callback would
  // need a top-level `@pragma('vm:entry-point')` function, run in another
  // isolate where these subjects are not the UI ones.
  await gFlutterLocalNotificationsPlugin.initialize(
    settings: initializationSettings,
    onDidReceiveNotificationResponse: onNotificationResponse,
  );
}

/// A tapped notification: its payload goes to [gSelectNotificationSubject]
/// and, decoded, to [gAppNotificationSubject].
void onNotificationResponse(NotificationResponse? response) {
  var payload = response?.payload;
  if (payload != null) {
    gSelectNotificationSubject.add(payload);
  } else {
    debugPrint('notification payload null');
  }
  debugPrint('notification payload: $payload');
  Model data;
  try {
    data = asModel(jsonDecode(payload!) as Map);
  } catch (_) {
    data = newModel();
  }
  gAppNotificationSubject.add(data);
}
