import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bilirec/foreground/network_lock_service.dart';
import 'package:bilirec/l10n/app_localizations.dart';
import 'package:bilirec/shared/backend_base_uri.dart';
import 'package:bilirec/shared/debugger.dart';
import 'package:bilirec/shared/device_uptime.dart';
import 'package:bilirec/shared/preferences.dart';
import 'package:bilirec/shared/unexpected_stop_preferences.dart';
import 'package:flutter/material.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path_provider/path_provider.dart';

import 'bilirec_service.dart';
import 'bilirec_sse_handler.dart';
import 'resource_monitor.dart';

final FlutterLocalNotificationsPlugin _localNotifications =
    FlutterLocalNotificationsPlugin();

class BilirecTaskHandler extends TaskHandler {
  late final ResourceMonitor _monitor;
  late final BilirecSseHandler _sseHandler;
  late final NetworkLockService _networkLockService;
  late final AppLocalizations _l10n;

  bool _nativeStarted = false;
  bool _backendWasAlive = false;
  bool _sseEnabled = false;
  bool _destroyed = false;
  bool _antiSleepEnabled = false;
  bool _networkLockRequested = false;
  String? _sseToken;
  bool _metricsAlertsEnabled = true;
  Map<String, String> _managedEnvironmentSettings = const {};
  Map<String, String> _developEnvironmentSettings = const {};

  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) async {
    WidgetsFlutterBinding.ensureInitialized();
    _destroyed = false;

    final appSupport = await getApplicationSupportDirectory();
    final basePath = appSupport.path;
    String? outputDir;
    try {
      final saved = await Preferences.getOutputDir() ?? '';
      outputDir = saved.isNotEmpty ? saved : null;
      _sseEnabled = await Preferences.getEnableSsePush();
      _sseToken = _sseEnabled ? await loadOrCreateSseToken() : null;
      _metricsAlertsEnabled = await Preferences.getEnableMetricsAlerts();
      _antiSleepEnabled = await Preferences.getEnableAntiSleep();
      _managedEnvironmentSettings =
          await Preferences.getManagedEnvironmentSettings();
      _developEnvironmentSettings =
          await Preferences.getDevelopEnvironmentSettings();
      await UnexpectedStopPreferences.setStoppedByUser(false);
    } catch (_) {}

    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await _localNotifications.initialize(
      const InitializationSettings(android: androidInit),
    );

    _l10n = await _initLocalizations();
    _monitor = ResourceMonitor();
    _sseHandler = BilirecSseHandler(
      notifications: _localNotifications,
      canRun: () => !_destroyed && _nativeStarted && _sseEnabled,
      l10n: _l10n,
    );

    if (_antiSleepEnabled) {
      _networkLockService = NetworkLockService();
      debugLog('激進防休眠模式已啓用，將在錄製時動態啓停網路鎖定服務');
    }

    final startEnv = <String, String>{..._managedEnvironmentSettings};
    if (outputDir != null && outputDir.isNotEmpty) {
      startEnv['OUTPUT_DIR'] = outputDir;
    }
    if (_sseToken != null && _sseToken!.isNotEmpty) {
      startEnv['NOTIFY_SSE_TOKEN'] = _sseToken!;
    }
    // libbilirec 的 Android 預設把告警打開；空字串會被跳過，所以一定要傳明確的 true/false。
    startEnv['NOTIFY_METRICS_ALERTS'] = _metricsAlertsEnabled ? 'true' : 'false';
    // GitHub API proxy is App-only (APK update checks). Do not inject GITHUB_API_URL
    // into libbilirec; Android core uses CHECK_UPDATE=false at startup.
    // Developer environment settings should have higher priority than managed settings.
    startEnv.addAll(_developEnvironmentSettings);

    final result = await BilirecService.start(
      StartConfig(
        basePath: basePath,
        env: startEnv.isEmpty ? null : startEnv,
      ),
    );

    _nativeStarted = result == 0;
    _backendWasAlive = _nativeStarted;

    if (_nativeStarted && _sseEnabled && _sseToken != null) {
      unawaited(_sseHandler.start(_sseToken!));
    }

    FlutterForegroundTask.sendDataToMain({
      'type': 'service_started',
      'ok': _nativeStarted,
      'result': result,
    });
    await FlutterForegroundTask.saveData(
        key: coreRunningKey, value: _nativeStarted);
    if (_nativeStarted) {
      await UnexpectedStopPreferences.markServiceStarted(
        bootId: await readBootId(),
      );
    }
  }

  @override
  void onRepeatEvent(DateTime timestamp) async {
    if (_nativeStarted) {
      final alive = await _pingBackend();
      if (!alive && _backendWasAlive) {
        _backendWasAlive = false;
        FlutterForegroundTask.sendDataToMain({
          'type': 'backend_dead',
          'stoppedByUser': await UnexpectedStopPreferences.getStoppedByUser(),
        });
        await FlutterForegroundTask.saveData(key: coreRunningKey, value: false);
      } else if (alive && !_backendWasAlive) {
        _backendWasAlive = true;
      }
    }
    await _recordHeartbeat();

    final (cpu, ram) = _monitor.getUsage();
    debugLog(
        '資源使用 - CPU: ${cpu.toStringAsFixed(1)}%, RAM: ${ram.toStringAsFixed(1)}MB');
    final isRecordingNow = await _isRecording();

    var title = _l10n.tr('notificationTitleRunning');
    if (_antiSleepEnabled) {
      final currentStatus = await _networkLockService.getStatus();
      final isNativeLockActive = _isNetworkLockActive(currentStatus);
      await _syncNetworkLockWithRecording(
        isRecording: isRecordingNow,
        isNativeLockActive: isNativeLockActive,
      );

      final status = await _networkLockService.getStatus();
      debugLog(
          'lock status: requested=$_networkLockRequested, wifi=${status?.isWifiLocked}, cellular=${status?.isCellularLocked}');
      if (status?.isWifiLocked == true) {
        title = '$title ⚡🛜';
      } else if (status?.isCellularLocked == true) {
        title = '$title ⚡🌐';
      }
    }
    final text = _l10n.tr('notificationTextRunning');
    final recordingLabel = _l10n.tr('recording');
    final isRecording = isRecordingNow ? '$recordingLabel • ' : '';
    await FlutterForegroundTask.updateService(
      notificationTitle: title,
      notificationText:
          '$text\n[ $isRecording${_formatMonitorData(cpu, ram)} ]',
    );
  }

  Future<void> _syncNetworkLockWithRecording({
    required bool isRecording,
    required bool isNativeLockActive,
  }) async {
    if (isRecording && !_networkLockRequested) {
      final started = await _networkLockService.start();
      _networkLockRequested = started;
      debugLog('recording=true，請求啓用網路鎖定服務: $started');
      return;
    }

    // If recording is stopped, release lock even when local requested state drifts.
    if (!isRecording && (_networkLockRequested || isNativeLockActive)) {
      final stopped = await _networkLockService.stop();
      _networkLockRequested = false;
      debugLog('recording=false，請求停用網路鎖定服務: $stopped');
    }
  }

  bool _isNetworkLockActive(NetworkLockStatus? status) {
    return status?.isWifiLocked == true || status?.isCellularLocked == true;
  }

  // 建議的顯示格式轉換邏輯
  String _formatMonitorData(double cpu, double ram) {
    // 1. CPU 超過 50% 時標示為高負載，否則正常
    String cpuDisplay = cpu > 50
        ? "CPU: 🔥${cpu.toStringAsFixed(1)}%"
        : "CPU: ${cpu.toStringAsFixed(1)}%";

    // 2. RAM 簡單顯示 MB，若過大（例如超過 1000MB）可考慮自動轉換為 GB
    String ramDisplay = ram > 1000
        ? "${(ram / 1024).toStringAsFixed(1)}GB"
        : "${ram.toStringAsFixed(1)}MB";

    return "$cpuDisplay • RAM: $ramDisplay";
  }

  Future<bool> _isRecording() async {
    final client = HttpClient();
    try {
      final baseUri = await backendBaseUri();
      final req = await client
          .getUrl(baseUri.replace(path: '/record/list'))
          .timeout(const Duration(seconds: 3));
      final res = await req.close().timeout(const Duration(seconds: 3));
      final body = await res.transform(utf8.decoder).join();
      final list = jsonDecode(body);
      return list is List && list.isNotEmpty;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> _pingBackend() async {
    final client = HttpClient();
    try {
      final req = await client
          .getUrl(await backendBaseUri())
          .timeout(const Duration(seconds: 3));
      final res = await req.close().timeout(const Duration(seconds: 3));
      await res.drain<void>();
      return res.statusCode < 500;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _recordHeartbeat() async {
    try {
      await UnexpectedStopPreferences.recordBootId(await readBootId());
    } catch (_) {}
  }

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    final opId = DateTime.now().microsecondsSinceEpoch;
    final sw = Stopwatch()..start();
    debugLog('[STOP/TASK][$opId] onDestroy enter (isTimeout=$isTimeout)');
    _destroyed = true;
    debugLog('[STOP/TASK][$opId] before _sseHandler.stop()');
    await _sseHandler.stop();
    debugLog(
        '[STOP/TASK][$opId] after _sseHandler.stop() (${sw.elapsedMilliseconds}ms)');
    if (_nativeStarted) {
      debugLog('[STOP/TASK][$opId] before BilirecService.stop()');
      final stopResult = await BilirecService.stop();
      _nativeStarted = false;
      debugLog(
          '[STOP/TASK][$opId] after BilirecService.stop() (${sw.elapsedMilliseconds}ms) result=$stopResult');
      // 後端已確實停止，這組 token 再也不會被認可；下次完整啟動重新產生。
      // stop 失敗時保留，避免新 isolate 換 token 而舊後端仍在跑。
      if (stopResult == 0) {
        await Preferences.clearSseToken();
      }
    }
    if (_antiSleepEnabled) {
      debugLog('[STOP/TASK][$opId] before _networkLockService.stop()');
      final stopped = await _networkLockService.stop();
      _networkLockRequested = false;
      debugLog(
          '[STOP/TASK][$opId] after _networkLockService.stop() (${sw.elapsedMilliseconds}ms) result=$stopped');
    }
    debugLog(
        '[STOP/TASK][$opId] before UnexpectedStopPreferences.getStoppedByUser()');
    final stoppedByUser = await UnexpectedStopPreferences.getStoppedByUser();
    debugLog(
        '[STOP/TASK][$opId] after UnexpectedStopPreferences.getStoppedByUser() (${sw.elapsedMilliseconds}ms) value=$stoppedByUser');
    debugLog('[STOP/TASK][$opId] before sendDataToMain(service_stopped)');
    FlutterForegroundTask.sendDataToMain({
      'type': 'service_stopped',
      'stoppedByUser': stoppedByUser,
    });
    debugLog(
        '[STOP/TASK][$opId] after sendDataToMain(service_stopped) (${sw.elapsedMilliseconds}ms)');
    debugLog('[STOP/TASK][$opId] before saveData(core_running=false)');
    await FlutterForegroundTask.saveData(key: coreRunningKey, value: false);
    debugLog('[STOP/TASK][$opId] onDestroy exit (${sw.elapsedMilliseconds}ms)');
  }

  @override
  void onReceiveData(Object data) {}

  Future<AppLocalizations> _initLocalizations() async {
    final locale = await Preferences.getLocaleCode();
    final code = AppLocaleConfig.codeForLocale(
      WidgetsBinding.instance.platformDispatcher.locale,
    );
    return AppLocalizations(AppLocaleConfig.localeForCode(locale ?? code));
  }

  @override
  void onNotificationButtonPressed(String id) async {
    // Handle critical notification actions in task isolate so they still work
    // after the UI process is swiped away.
    if (id == 'stop') {
      final opId = DateTime.now().microsecondsSinceEpoch;
      final sw = Stopwatch()..start();
      debugLog('[STOP/NOTI][$opId] stop button pressed');
      debugLog('[STOP/NOTI][$opId] before markStoppedByUser()');
      await UnexpectedStopPreferences.markStoppedByUser();
      debugLog(
          '[STOP/NOTI][$opId] after markStoppedByUser() (${sw.elapsedMilliseconds}ms)');
      debugLog('[STOP/NOTI][$opId] before FlutterForegroundTask.stopService()');
      await FlutterForegroundTask.stopService();
      debugLog(
          '[STOP/NOTI][$opId] after FlutterForegroundTask.stopService() (${sw.elapsedMilliseconds}ms)');
    }
  }

  @override
  void onNotificationPressed() => FlutterForegroundTask.launchApp('/');
}
