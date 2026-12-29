import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:bilirec/l10n/app_localizations.dart';
import 'package:bilirec/shared/backend_base_uri.dart';
import 'package:bilirec/shared/debugger.dart';
import 'package:bilirec/shared/preferences.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

const String sseEventChannelId = 'bilirec_sse_event';

AndroidNotificationChannel sseEventChannel(AppLocalizations l10n) {
  return AndroidNotificationChannel(
    sseEventChannelId,
    l10n.tr('sseChannelName'),
    description: l10n.tr('sseChannelDescription'),
    importance: Importance.high,
  );
}

// Android identifies a notification by (tag, id). The id stays fixed so the
// tag replaces the previous notification for the same room and event type.
// Keep the tag: without it every room collapses onto this one id.
// Do not schedule anything with this id. cancel() also clears the
// AlarmManager pending intent registered under the id.
const int _sseNotificationId = 4000;

/// 後端在行程存活期間只認啟動時拿到的那組 token（已在跑時再呼叫 native
/// Start() 不會套用新值）。所以前景任務重啟要重用同一組，否則每 3 秒 401。
Future<String> loadOrCreateSseToken() async {
  final existing = await Preferences.getSseToken();
  if (existing != null) return existing;
  final token = _generateSseToken();
  await Preferences.setSseToken(token);
  return token;
}

/// token 不符時重試沒有意義，只會每 3 秒打一次 401。
bool shouldReconnectAfterSseStatus(int statusCode) => statusCode != 401;

String _generateSseToken() {
  final random = Random.secure();
  final bytes = Uint8List.fromList(
    List<int>.generate(24, (_) => random.nextInt(256)),
  );
  return base64UrlEncode(bytes).replaceAll('=', '');
}

class BilirecSseEvent {
  const BilirecSseEvent({
    required this.type,
    required this.roomId,
    required this.streamer,
    required this.roomTitle,
    required this.message,
    required this.timestamp,
    this.alertValue = 0,
  });

  final String type;
  final int roomId;
  final String streamer;
  final String roomTitle;
  final String message;
  final int timestamp;

  /// Metrics alert magnitude. The unit follows [type]: seconds for
  /// metrics_timeline_gap and metrics_enqueue_wait, event count for
  /// metrics_slow_io.
  final double alertValue;

  factory BilirecSseEvent.fromJson(Map<String, dynamic> map) {
    return BilirecSseEvent(
      type: map['type']?.toString() ?? 'live_detected',
      roomId: _toInt(map['room_id']),
      streamer: map['streamer_name']?.toString() ?? '',
      roomTitle: map['room_title']?.toString() ?? '',
      message: map['message']?.toString() ?? '',
      timestamp: _toInt(map['timestamp']),
      alertValue: _toDouble(map['alert_value']),
    );
  }

  static int _toInt(dynamic value) {
    if (value is int) return value;
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  static double _toDouble(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }
}

class BilirecSseHandler {
  BilirecSseHandler({
    required this.notifications,
    required this.canRun,
    required this.l10n,
  });

  final FlutterLocalNotificationsPlugin notifications;
  final bool Function() canRun;
  final AppLocalizations l10n;

  bool _notificationsReady = false;
  String? _token;
  final Set<String> _activeNotificationTags = <String>{};
  HttpClient? _client;
  StreamSubscription<String>? _lineSubscription;
  Timer? _reconnectTimer;
  final StringBuffer _dataBuffer = StringBuffer();

  Future<void> start(String token) async {
    _token = token;
    await notifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(sseEventChannel(l10n));
    await _ensureNotificationReady();
    await _connect();
  }

  Future<void> stop() async {
    _token = null;
    await _closeConnection();
    await _cancelActiveNotifications();
  }

  Future<void> _closeConnection() async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _lineSubscription?.cancel();
    _lineSubscription = null;
    _client?.close(force: true);
    _client = null;
    _dataBuffer.clear();
  }

  Future<void> _cancelActiveNotifications() async {
    if (_activeNotificationTags.isEmpty) return;
    final tags = _activeNotificationTags.toList();
    _activeNotificationTags.clear();
    for (final tag in tags) {
      await notifications.cancel(_sseNotificationId, tag: tag);
    }
  }

  Future<void> _ensureNotificationReady() async {
    if (_notificationsReady) return;
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await notifications.initialize(
      const InitializationSettings(android: androidInit),
    );
    await notifications
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(sseEventChannel(l10n));
    _notificationsReady = true;
  }

  Future<void> _connect() async {
    if (!canRun() || _token == null) return;

    await _closeConnection();

    final client = HttpClient();
    _client = client;

    try {
      final baseUri = await backendBaseUri();
      final uri = baseUri.replace(
        path: '/notify/sse',
        queryParameters: {'token': _token!},
      );
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 8));
      req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');

      final res = await req.close().timeout(const Duration(seconds: 8));
      if (res.statusCode < 200 || res.statusCode >= 300) {
        // 401 代表 token 對不上，重試只會一直打同一個錯。
        debugLog('SSE 連線被拒絕，狀態碼: ${res.statusCode}');
        await res.drain<void>();
        if (shouldReconnectAfterSseStatus(res.statusCode)) {
          _scheduleReconnect();
        }
        return;
      }

      _lineSubscription =
          res.transform(utf8.decoder).transform(const LineSplitter()).listen(
        _onLine,
        onError: (e) {
          debugLog('SSE 連線錯誤: $e');
          _scheduleReconnect();
        },
        onDone: _scheduleReconnect,
        cancelOnError: true,
      );
    } catch (e) {
      debugLog('SSE 連線錯誤: $e');
      _scheduleReconnect();
    }
  }

  void _onLine(String line) {
    if (line.isEmpty) {
      final payload = _dataBuffer.toString().trim();
      _dataBuffer.clear();
      if (payload.isNotEmpty) {
        _handlePayload(payload);
      }
      return;
    }

    if (line.startsWith('data:')) {
      final data = line.substring(5).trimLeft();
      debugLog('接收 SSE 資料: $data');
      if (_dataBuffer.isNotEmpty) {
        _dataBuffer.write('\n');
      }
      _dataBuffer.write(data);
    }
  }

  void _scheduleReconnect() {
    if (!canRun() || _token == null) return;
    debugLog('SSE 連線中斷，3 秒後嘗試重新連線');
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(
      const Duration(seconds: 3),
      () => unawaited(_connect()),
    );
  }

  Future<void> _handlePayload(String payload) async {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is! Map<String, dynamic>) return;
      final event = BilirecSseEvent.fromJson(decoded);
      await _showNotification(event);
    } catch (_) {
      // Ignore malformed SSE payloads and keep stream alive.
    }
  }

  Future<void> _showNotification(BilirecSseEvent event) async {
    await _ensureNotificationReady();

    final titleKey = switch (event.type) {
      'live_auto_record_started' => 'sseTitleAutoRecord',
      'live_auto_record_retry_started' => 'sseTitleAutoRecord',
      'live_auto_record_failed' => 'sseTitleAutoRecordFailed',
      'live_ended' => 'sseTitleLiveEnded',
      'live_record_stopped' => 'sseTitleRecordStopped',
      'live_detected' => 'sseTitleLive',
      'metrics_timeline_gap' => 'sseTitleMetricsTimelineGap',
      'metrics_slow_io' => 'sseTitleMetricsSlowIO',
      'metrics_enqueue_wait' => 'sseTitleMetricsEnqueue',
      _ => 'sseUnknownEvent',
    };

    final title = l10n.tr(titleKey, params: {
      'streamer': event.streamer.isNotEmpty
          ? event.streamer
          : l10n.tr('sseDefaultStreamer'),
    });

    final body = _buildBody(event);
    final tag = event.roomId > 0
        ? 'room-${event.roomId}-${event.type}'
        : 'bilirec-${event.type}';

    // Record the tag before show so stop() can cancel a post still in flight.
    // onlyAlertOnce stays at its default (false): an update alerts again.
    _activeNotificationTags.add(tag);
    if (_token == null) return;

    await notifications.show(
      _sseNotificationId,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          sseEventChannelId,
          l10n.tr('sseChannelName'),
          channelDescription: l10n.tr('sseChannelDescription'),
          importance: Importance.high,
          priority: Priority.high,
          tag: tag,
        ),
      ),
    );

    if (_token == null) {
      await notifications.cancel(_sseNotificationId, tag: tag);
      return;
    }

    debugLog('顯示通知: $title - $body (tag: $tag)');
  }

  String _buildBody(BilirecSseEvent event) {
    if (_metricsBodyKey(event.type) != null) {
      // Prefer localized text so a zh-TW UI never shows the server's zh-CN message.
      final text = _buildMetricsBody(event);
      if (text != null && text.isNotEmpty) return _truncate(text, 200);
      if (event.message.trim().isNotEmpty) {
        return _truncate(_singleLine(event.message.trim()), 200);
      }
    }

    final noTitleTypes = {'live_ended', 'live_record_stopped'};
    if (!noTitleTypes.contains(event.type) &&
        event.roomTitle.trim().isNotEmpty) {
      return _truncate(_singleLine(event.roomTitle.trim()), 60);
    }

    if (event.timestamp > 0) {
      final time =
          DateTime.fromMillisecondsSinceEpoch(event.timestamp * 1000).toLocal();
      final hour = time.hour.toString().padLeft(2, '0');
      final minute = time.minute.toString().padLeft(2, '0');
      return l10n.tr('sseAtTime', params: {'time': '$hour:$minute'});
    }

    if (event.message.trim().isNotEmpty) {
      return _truncate(_singleLine(event.message.trim()), 80);
    }

    return l10n.tr('sseBodyDefault');
  }

  static String? _metricsBodyKey(String type) => switch (type) {
    'metrics_timeline_gap' => 'sseBodyMetricsTimelineGap',
    'metrics_slow_io' => 'sseBodyMetricsSlowIO',
    'metrics_enqueue_wait' => 'sseBodyMetricsEnqueue',
    _ => null,
  };

  String? _buildMetricsBody(BilirecSseEvent event) {
    final key = _metricsBodyKey(event.type);
    if (key == null || event.alertValue <= 0) return null;
    return switch (event.type) {
      'metrics_timeline_gap' => l10n.tr(key, params: {
          'amount': _formatGapAmount(event.alertValue),
        }),
      'metrics_slow_io' => l10n.tr(key, params: {
          'count': event.alertValue.round().toString(),
        }),
      'metrics_enqueue_wait' => l10n.tr(key, params: {
          'seconds': event.alertValue.toStringAsFixed(1),
        }),
      _ => null,
    };
  }

  /// Mirrors the server's rounding so zh-TW and zh-CN read the same.
  String _formatGapAmount(double seconds) {
    if (seconds < 90) return '${seconds.round()} 秒';
    final minutes = seconds / 60;
    final unit = l10n.tr('durationMinuteUnit');
    if (minutes < 10) return '${minutes.toStringAsFixed(1)} $unit';
    return '${minutes.round()} $unit';
  }

  String _singleLine(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim();

  String _truncate(String text, int maxLen) {
    if (text.length <= maxLen) return text;
    return '${text.substring(0, maxLen - 1)}...';
  }
}
