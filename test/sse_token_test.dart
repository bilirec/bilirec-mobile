import 'package:bilirec/foreground/bilirec_sse_handler.dart';
import 'package:bilirec/shared/preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

import 'test_support/in_memory_shared_preferences_async_platform.dart';

void main() {
  final fakeAsyncPrefs = InMemorySharedPreferencesAsyncPlatform();
  final originalAsyncPlatform = SharedPreferencesAsyncPlatform.instance;

  setUpAll(() {
    SharedPreferencesAsyncPlatform.instance = fakeAsyncPrefs;
  });

  tearDownAll(() {
    SharedPreferencesAsyncPlatform.instance = originalAsyncPlatform;
  });

  setUp(fakeAsyncPrefs.reset);

  group('loadOrCreateSseToken', () {
    test('沒有已保存 token 時產生一組並寫入', () async {
      expect(await Preferences.getSseToken(), isNull);

      final token = await loadOrCreateSseToken();

      expect(token, isNotEmpty);
      expect(await Preferences.getSseToken(), token);
    });

    test('已有 token 時重用同一組，不再產生新的', () async {
      await Preferences.setSseToken('existing-token');

      expect(await loadOrCreateSseToken(), 'existing-token');
      expect(await loadOrCreateSseToken(), 'existing-token');
    });

    test('清除後再呼叫會產生不同的一組', () async {
      final first = await loadOrCreateSseToken();
      await Preferences.clearSseToken();

      final second = await loadOrCreateSseToken();

      expect(await Preferences.getSseToken(), second);
      expect(second, isNot(first));
    });

    test('空字串視為沒有 token', () async {
      await Preferences.setSseToken('   ');

      expect(await Preferences.getSseToken(), isNull);
    });
  });

  group('shouldReconnectAfterSseStatus', () {
    test('401 不重連', () {
      expect(shouldReconnectAfterSseStatus(401), isFalse);
    });

    test('其他非 2xx 仍重連', () {
      expect(shouldReconnectAfterSseStatus(403), isTrue);
      expect(shouldReconnectAfterSseStatus(500), isTrue);
      expect(shouldReconnectAfterSseStatus(503), isTrue);
    });
  });
}
