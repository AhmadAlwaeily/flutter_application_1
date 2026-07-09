// تطبيق تنبيه الإمساك - نسخة Flutter (يبني لأندرويد و iOS من نفس الكود)
//
// يعيد نفس منطق النسخة الأصلية:
// - جلب وقت الفجر من Aladhan API (جعفري method=0) لإحداثيات الكوت
// - تنبيه صوتي قبل 5 دقائق من الفجر أيام الاثنين والخميس (WEEKLY)
// - إشعار تأكيد رجب/شعبان بزرين (نعم/لا)
// - بعد التأكيد: تنبيه يومي (HIJRI) "اليوم N من الشهر"
// - حارس منع التكرار (نفس فكرة نسخة أندرويد المعدّلة، ساعتين)
//
// المتطلبات قبل التشغيل:
// 1) flutter pub get
// 2) ضع ملف صوت قصير بمسار: assets/sounds/fajr_alert.mp3
//    ولـ Android أيضاً انسخه كـ raw resource: android/app/src/main/res/raw/fajr_alert.mp3
//    ولـ iOS انسخه كملف .caf/.wav وأضفه لـ ios/Runner (Copy Bundle Resources) باسم fajr_alert.caf
// 3) أضف صلاحيات الإشعارات بـ AndroidManifest.xml و Info.plist (تفاصيل بالأسفل بالتعليقات)
//
// ⚠️ بناء IPA لـ iOS يتطلب دائماً بيئة macOS + Xcode (قيد من أبل نفسها، Flutter لا يلغيه) —
// استخدم خدمة سحابية مثل Codemagic إذا ما عندك ماك، ثم نصّب عبر AltStore/Sideloadly أو TestFlight.

import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';
import 'package:permission_handler/permission_handler.dart';

const String kBackgroundTaskName = "fajralarm_reschedule_task";
const String kNotifChannelId = "fajr_channel";
const String kNotifChannelName = "تنبيهات الفجر والإمساك";

// نفس إحداثيات وتعديل نسخة أندرويد النهائية (الكوت)
const double kLatitude = 32.5036;
const double kLongitude = 45.8469;
const int kMethod = 0; // Shia Ithna-Ashari, Leva Institute, Qum
const String kTune = "0,-13,0,0,0,0,0,0,0";

final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
    FlutterLocalNotificationsPlugin();

// ============ نقطة الدخول ============

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  tzdata.initializeTimeZones();
  tz.setLocalLocation(tz.getLocation('Asia/Baghdad'));

  await initNotifications();
  await requestPermissions();

  // تسجيل مهمة الخلفية (بديل "فتح التطبيق يعيد الجدولة" بنسخة أندرويد الأصلية)
  Workmanager().initialize(callbackDispatcher, isInDebugMode: false);
  Workmanager().registerPeriodicTask(
    "fajralarm-periodic",
    kBackgroundTaskName,
    frequency: const Duration(hours: 12),
  );

  await FajrScheduler.scheduleUpcoming();

  runApp(const FajrAlarmApp());
}

// دالة الخلفية (يجب أن تكون top-level أو static)
@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    tzdata.initializeTimeZones();
    tz.setLocalLocation(tz.getLocation('Asia/Baghdad'));
    await initNotifications();
    await FajrScheduler.scheduleUpcoming();
    return Future.value(true);
  });
}

// ============ تهيئة الإشعارات ============

Future<void> initNotifications() async {
  const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');

  final darwinInit = DarwinInitializationSettings(
    requestAlertPermission: true,
    requestBadgePermission: true,
    requestSoundPermission: true,
    notificationCategories: [
      DarwinNotificationCategory(
        'CONFIRM_MONTH',
        actions: [
          DarwinNotificationAction.plain('ANSWER_YES', 'نعم',
              options: {DarwinNotificationActionOption.foreground}),
          DarwinNotificationAction.plain('ANSWER_NO', 'لا'),
        ],
      ),
    ],
  );

  final initSettings = InitializationSettings(
    android: androidInit,
    iOS: darwinInit,
  );

  await flutterLocalNotificationsPlugin.initialize(
    initSettings,
    onDidReceiveNotificationResponse: onNotificationTap,
  );

  // قناة أندرويد بصوت مخصص (fajr_alert.mp3 يجب أن يكون بـ res/raw)
  const androidChannel = AndroidNotificationChannel(
    kNotifChannelId,
    kNotifChannelName,
    description: 'تنبيهات صوت الفجر والإمساك',
    importance: Importance.max,
    sound: RawResourceAndroidNotificationSound('fajr_alert'),
    playSound: true,
  );

  await flutterLocalNotificationsPlugin
      .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(androidChannel);
}

Future<void> requestPermissions() async {
  await Permission.notification.request();
  // Android 12+: صلاحية "التنبيهات الدقيقة" (Exact Alarms)
  if (await Permission.scheduleExactAlarm.isDenied) {
    await Permission.scheduleExactAlarm.request();
  }
}

// معالجة ضغط زر نعم/لا بإشعار تأكيد رجب/شعبان
@pragma('vm:entry-point')
void onNotificationTap(NotificationResponse response) async {
  final payload = response.payload;
  if (payload == null) return;

  final data = jsonDecode(payload) as Map<String, dynamic>;
  final alertType = data['alert_type'] as String?;

  if (alertType != 'ASK_RAJAB' && alertType != 'ASK_SHABAN') return;

  final answeredYes = response.actionId == 'ANSWER_YES';
  final prefs = await SharedPreferences.getInstance();

  if (answeredYes) {
    final monthName = alertType == 'ASK_RAJAB' ? 'رجب' : 'شعبان';
    final key = alertType == 'ASK_RAJAB' ? 'rajab_confirmed' : 'shaban_confirmed';
    await prefs.setBool(key, true);
    await prefs.setString('${key}_start', DateTime.now().toIso8601String());

    await FajrScheduler.scheduleHijriDailyReminder(monthName: monthName, dayNumber: 1);
  }

  // إعادة جدولة الفحص القادم دائماً (نفس منطق scheduleNextSingleAlarm)
  await FajrScheduler.scheduleUpcoming();
}

// ============ جلب وقت الفجر من Aladhan API ============

class FajrTimeFetcher {
  /// يجلب وقت الفجر (TZDateTime) ليوم معيّن، أو null عند الفشل
  static Future<tz.TZDateTime?> fetchFajr(DateTime date) async {
    final dateStr =
        "${date.day.toString().padLeft(2, '0')}-${date.month.toString().padLeft(2, '0')}-${date.year}";

    final uri = Uri.parse(
        "https://api.aladhan.com/v1/timings/$dateStr"
        "?latitude=$kLatitude&longitude=$kLongitude&method=$kMethod&tune=$kTune");

    try {
      final resp = await http.get(uri).timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) return null;

      final json = jsonDecode(resp.body) as Map<String, dynamic>;
      final timings = json['data']?['timings'] as Map<String, dynamic>?;
      final fajrRaw = timings?['Fajr'] as String?;
      if (fajrRaw == null) return null;

      final clean = fajrRaw.split(' ').first; // إزالة أي لاحقة مثل "(+03)"
      final parts = clean.split(':');
      if (parts.length != 2) return null;

      final hour = int.tryParse(parts[0]);
      final minute = int.tryParse(parts[1]);
      if (hour == null || minute == null) return null;

      final local = tz.TZDateTime(
        tz.local, date.year, date.month, date.day, hour, minute, 0,
      );
      return local;
    } catch (_) {
      return null;
    }
  }
}

// ============ المجدول الرئيسي ============

class FajrScheduler {
  static const int _weeklyNotifId = 1001;
  static const int _hijriNotifId = 1002;
  static const int _preAlertOffsetMinutes = 5;
  static const int _daysToScan = 60;
  static const int _duplicateGuardHours = 2;

  /// يفحص الأيام القادمة ويجدول أقرب تنبيه (WEEKLY أو ASK_RAJAB أو ASK_SHABAN)
  static Future<void> scheduleUpcoming() async {
    await flutterLocalNotificationsPlugin.cancel(_weeklyNotifId);
    await _scanDay(0);
  }

  static Future<void> _scanDay(int offset) async {
    if (offset >= _daysToScan) return;

    final targetDate = DateTime.now().add(Duration(days: offset));
    final weekday = targetDate.weekday; // Monday=1 ... Sunday=7

    String? alertType;

    // TODO: اربط هذا بحساب هجري حقيقي (مثلاً حزمة hijri أو HijriCalendar)
    // لتحديد هل هذا اليوم = بداية رجب أو شعبان فلكياً
    // مثال: if (isFirstDayOfHijriMonth(targetDate, 7)) alertType = "ASK_RAJAB";
    //       if (isFirstDayOfHijriMonth(targetDate, 8)) alertType = "ASK_SHABAN";

    if (alertType == null && (weekday == DateTime.monday || weekday == DateTime.thursday)) {
      alertType = "WEEKLY";
    }

    if (alertType == null) {
      await _scanDay(offset + 1);
      return;
    }

    final fajrTime = await FajrTimeFetcher.fetchFajr(targetDate);
    if (fajrTime == null) {
      // فشل الجلب لهذا اليوم -> جرّب اليوم التالي (بدل الفشل الصامت الكامل)
      await _scanDay(offset + 1);
      return;
    }

    final candidate = fajrTime.subtract(const Duration(minutes: _preAlertOffsetMinutes));
    final now = tz.TZDateTime.now(tz.local);

    if (!candidate.isAfter(now)) {
      await _scanDay(offset + 1);
      return;
    }

    if (alertType == "WEEKLY") {
      await _scheduleWeeklySound(candidate);
    } else {
      await _scheduleConfirmNotification(alertType, fajrTime, candidate);
    }
  }

  // تنبيه صوتي مباشر (WEEKLY)
  static Future<void> _scheduleWeeklySound(tz.TZDateTime date) async {
    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        kNotifChannelId,
        kNotifChannelName,
        importance: Importance.max,
        priority: Priority.high,
        sound: const RawResourceAndroidNotificationSound('fajr_alert'),
        playSound: true,
        ongoing: false,
      ),
      iOS: const DarwinNotificationDetails(
        sound: 'fajr_alert.caf',
        presentSound: true,
      ),
    );

    await flutterLocalNotificationsPlugin.zonedSchedule(
      _weeklyNotifId,
      'تنبيه الفجر',
      'حان وقت الإمساك',
      date,
      details,
      androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
      uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
      payload: jsonEncode({'alert_type': 'WEEKLY'}),
    );
  }

  // إشعار تأكيد رجب/شعبان (بدون صوت، بزرين نعم/لا)
  static Future<void> _scheduleConfirmNotification(
      String alertType, tz.TZDateTime fajrDate, tz.TZDateTime date) async {
    final monthName = alertType == 'ASK_RAJAB' ? 'رجب' : 'شعبان';

    final details = NotificationDetails(
      android: const AndroidNotificationDetails(
        kNotifChannelId,
        kNotifChannelName,
        importance: Importance.max,
        priority: Priority.high,
        playSound: false,
        actions: [
          AndroidNotificationAction('ANSWER_YES', 'نعم'),
          AndroidNotificationAction('ANSWER_NO', 'لا'),
        ],
      ),
      iOS: const DarwinNotificationDetails(
        categoryIdentifier: 'CONFIRM_MONTH',
        presentSound: false,
      ),
    );

    await flutterLocalNotificationsPlugin.zonedSchedule(
      _weeklyNotifId,
      'تأكيد بداية شهر $monthName',
      'هل دخل شهر $monthName؟',
      date,
      details,
      androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
      uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
      payload: jsonEncode({
        'alert_type': alertType,
        'candidate_millis': fajrDate.millisecondsSinceEpoch,
      }),
    );
  }

  // تنبيه HIJRI يومي بعد التأكيد + حارس منع التكرار (ساعتين، نفس نسخة أندرويد)
  static Future<void> scheduleHijriDailyReminder(
      {required String monthName, required int dayNumber}) async {
    final prefs = await SharedPreferences.getInstance();
    final lastPlayedMs = prefs.getInt('last_hijri_play_time') ?? 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    if (nowMs - lastPlayedMs < Duration(hours: _duplicateGuardHours).inMilliseconds) {
      return; // نفس فكرة حارس التكرار بنسخة أندرويد
    }

    final fajrTime = await FajrTimeFetcher.fetchFajr(DateTime.now());
    if (fajrTime == null) return;

    final candidate = fajrTime.subtract(const Duration(minutes: _preAlertOffsetMinutes));
    final now = tz.TZDateTime.now(tz.local);
    if (!candidate.isAfter(now)) return;

    final details = NotificationDetails(
      android: const AndroidNotificationDetails(
        kNotifChannelId,
        kNotifChannelName,
        importance: Importance.max,
        priority: Priority.high,
        sound: RawResourceAndroidNotificationSound('fajr_alert'),
        playSound: true,
      ),
      iOS: const DarwinNotificationDetails(
        sound: 'fajr_alert.caf',
        presentSound: true,
      ),
    );

    await flutterLocalNotificationsPlugin.zonedSchedule(
      _hijriNotifId,
      'تنبيه الإمساك',
      'اليوم $dayNumber من شهر $monthName',
      candidate,
      details,
      androidScheduleMode: AndroidScheduleMode.exactAllowWhileIdle,
      uiLocalNotificationDateInterpretation: UILocalNotificationDateInterpretation.absoluteTime,
      payload: jsonEncode({'alert_type': 'HIJRI'}),
    );

    await prefs.setInt('last_hijri_play_time', nowMs);
  }
}

// ============ واجهة بسيطة ============

class FajrAlarmApp extends StatelessWidget {
  const FajrAlarmApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'تنبيه الإمساك',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.teal),
      home: const HomeScreen(),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  String _status = 'جاهز';

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('تطبيق تنبيه الإمساك')),
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(_status, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 20),
            ElevatedButton(
              onPressed: () async {
                await FajrScheduler.scheduleUpcoming();
                setState(() => _status = 'تمت إعادة الجدولة');
              },
              child: const Text('إعادة الجدولة الآن'),
            ),
          ],
        ),
      ),
    );
  }
}