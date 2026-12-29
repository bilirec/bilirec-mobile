import 'dart:convert';

import 'package:bilirec/shared/github_api_base.dart';
import 'package:bilirec/shared/github_api_proxy_presets.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _outputDirKey = 'output_dir';
const String _localeCodeKey = 'locale_code';
const String _enableSsePushKey = 'enable_sse_push';
const String _sseTokenKey = 'sse_token';
const String _enableMetricsAlertsKey = 'enable_metrics_alerts';
const String _enableAntiSleepKey = 'enable_antisleep';
const String _enableAutoRunOnBootKey = 'enable_auto_run_on_boot';
const String _skippedUpdateVersionKey = 'skipped_update_version';
const String _lastSeenInstalledVersionKey = 'last_seen_installed_version';
const String _managedEnvironmentSettingsKey = 'managed_environment_settings';
const String _developEnvironmentSettingsKey = 'develop_environment_settings';
const String _githubApiBaseUrlKey = 'github_api_base_url';
const String _githubBaseUrlKey = 'github_base_url';
const String _externalBrowserChoiceKey = 'external_browser_choice';

const String coreRunningKey = 'core_running';

sealed class Preferences {
  static SharedPreferencesAsync get _prefs => SharedPreferencesAsync();

  static Future<void> setLocaleCode(String? code) async {
    final prefs = _prefs;
    if (code == null) {
      await prefs.remove(_localeCodeKey);
    } else {
      await prefs.setString(_localeCodeKey, code);
    }
  }

  static Future<String?> getLocaleCode() async {
    final prefs = _prefs;
    return prefs.getString(_localeCodeKey);
  }

  static Future<void> setOutputDir(String? path) async {
    final prefs = _prefs;
    if (path == null) {
      await prefs.remove(_outputDirKey);
    } else {
      await prefs.setString(_outputDirKey, path);
    }
  }

  static Future<String?> getOutputDir() async {
    final prefs = _prefs;
    return prefs.getString(_outputDirKey);
  }

  static Future<void> setEnableSsePush(bool value) async {
    final prefs = _prefs;
    await prefs.setBool(_enableSsePushKey, value);
  }

  static Future<bool> getEnableSsePush() async {
    final prefs = _prefs;
    return await prefs.getBool(_enableSsePushKey) ?? false;
  }

  /// 後端在整個行程生命週期內只認啟動當下拿到的那組 SSE token。
  /// 前景任務重啟時重用同一組，才不會出現 401。
  static Future<String?> getSseToken() async {
    final prefs = _prefs;
    final token = (await prefs.getString(_sseTokenKey))?.trim() ?? '';
    return token.isEmpty ? null : token;
  }

  static Future<void> setSseToken(String token) async {
    final prefs = _prefs;
    final trimmed = token.trim();
    if (trimmed.isEmpty) {
      await prefs.remove(_sseTokenKey);
      return;
    }
    await prefs.setString(_sseTokenKey, trimmed);
  }

  static Future<void> clearSseToken() async {
    final prefs = _prefs;
    await prefs.remove(_sseTokenKey);
  }

  static Future<void> setEnableMetricsAlerts(bool value) async {
    final prefs = _prefs;
    await prefs.setBool(_enableMetricsAlertsKey, value);
  }

  static Future<bool> getEnableMetricsAlerts() async {
    final prefs = _prefs;
    return await prefs.getBool(_enableMetricsAlertsKey) ?? true;
  }

  static Future<void> setEnableAntiSleep(bool value) async {
    final prefs = _prefs;
    await prefs.setBool(_enableAntiSleepKey, value);
  }

  static Future<bool> getEnableAntiSleep() async {
    final prefs = _prefs;
    return await prefs.getBool(_enableAntiSleepKey) ?? false;
  }

  static Future<void> setEnableAutoRunOnBoot(bool value) async {
    final prefs = _prefs;
    await prefs.setBool(_enableAutoRunOnBootKey, value);
  }

  static Future<bool> getEnableAutoRunOnBoot() async {
    final prefs = _prefs;
    return await prefs.getBool(_enableAutoRunOnBootKey) ?? false;
  }

  static Future<void> setSkippedUpdateVersion(String? version) async {
    final prefs = _prefs;
    if (version == null || version.isEmpty) {
      await prefs.remove(_skippedUpdateVersionKey);
      return;
    }
    await prefs.setString(_skippedUpdateVersionKey, version);
  }

  static Future<String?> getSkippedUpdateVersion() async {
    final prefs = _prefs;
    return prefs.getString(_skippedUpdateVersionKey);
  }

  static Future<void> setLastSeenInstalledVersion(String? version) async {
    final prefs = _prefs;
    if (version == null || version.isEmpty) {
      await prefs.remove(_lastSeenInstalledVersionKey);
      return;
    }
    await prefs.setString(_lastSeenInstalledVersionKey, version);
  }

  static Future<String?> getLastSeenInstalledVersion() async {
    final prefs = _prefs;
    return prefs.getString(_lastSeenInstalledVersionKey);
  }

  static Future<void> setManagedEnvironmentSettings(
      Map<String, String>? settings) async {
    final prefs = _prefs;
    if (settings == null || settings.isEmpty) {
      await prefs.remove(_managedEnvironmentSettingsKey);
      return;
    }
    await prefs.setString(_managedEnvironmentSettingsKey, jsonEncode(settings));
  }

  static Future<Map<String, String>> getManagedEnvironmentSettings() async {
    final prefs = _prefs;
    final raw = await prefs.getString(_managedEnvironmentSettingsKey);
    if (raw == null || raw.isEmpty) {
      return <String, String>{};
    }

    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return <String, String>{};
      }
      return decoded.map<String, String>((key, value) {
        return MapEntry(key.toString(), value?.toString() ?? '');
      });
    } catch (_) {
      return <String, String>{};
    }
  }

  static Future<void> setDevelopEnvironmentSettings(
      Map<String, String>? settings) async {
    final prefs = _prefs;
    if (settings == null || settings.isEmpty) {
      await prefs.remove(_developEnvironmentSettingsKey);
      return;
    }
    await prefs.setString(_developEnvironmentSettingsKey, jsonEncode(settings));
  }

  static Future<void> setGitHubApiBaseUrl(String? value) async {
    final prefs = _prefs;
    final trimmed = value?.trim() ?? '';
    if (trimmed.isEmpty) {
      await prefs.remove(_githubApiBaseUrlKey);
      return;
    }
    await prefs.setString(_githubApiBaseUrlKey, trimmed);
  }

  static Future<String?> getGitHubApiBaseUrl() async {
    final prefs = _prefs;
    return prefs.getString(_githubApiBaseUrlKey);
  }

  static Future<void> setGitHubBaseUrl(String? value) async {
    final prefs = _prefs;
    final trimmed = value?.trim() ?? '';
    if (trimmed.isEmpty) {
      await prefs.remove(_githubBaseUrlKey);
      return;
    }
    await prefs.setString(
      _githubBaseUrlKey,
      normalizeGitHubBaseUrl(trimmed),
    );
  }

  static Future<String?> getGitHubBaseUrl() async {
    final prefs = _prefs;
    return prefs.getString(_githubBaseUrlKey);
  }

  static Future<GitHubProxySettings> getGitHubProxySettings() async {
    final api = await getGitHubApiBaseUrl() ?? '';
    final github = await getGitHubBaseUrl() ?? '';
    return GitHubProxySettings(
      apiBaseUrl: normalizeGitHubApiBaseUrl(api),
      githubBaseUrl: normalizeGitHubBaseUrl(github),
    );
  }

  static Future<void> setGitHubProxySettings(GitHubProxySettings settings) async {
    await setGitHubApiBaseUrl(
      settings.apiBaseUrl.isEmpty ? null : settings.apiBaseUrl,
    );
    await setGitHubBaseUrl(
      settings.githubBaseUrl.isEmpty ? null : settings.githubBaseUrl,
    );
  }

  static Future<void> setExternalBrowserChoice(String value) async {
    final prefs = _prefs;
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      await prefs.remove(_externalBrowserChoiceKey);
      return;
    }
    await prefs.setString(_externalBrowserChoiceKey, trimmed);
  }

  static Future<String?> getExternalBrowserChoice() async {
    final prefs = _prefs;
    return prefs.getString(_externalBrowserChoiceKey);
  }

  static Future<void> clearExternalBrowserChoice() async {
    final prefs = _prefs;
    await prefs.remove(_externalBrowserChoiceKey);
  }

  static Future<bool> hasExternalBrowserChoice() async {
    final choice = await getExternalBrowserChoice();
    return choice != null && choice.isNotEmpty;
  }

  static Future<Map<String, String>> getDevelopEnvironmentSettings() async {
    final prefs = _prefs;
    final raw = await prefs.getString(_developEnvironmentSettingsKey);
    if (raw == null || raw.isEmpty) {
      return <String, String>{};
    }

    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) {
        return <String, String>{};
      }
      return decoded.map<String, String>((key, value) {
        return MapEntry(key.toString(), value?.toString() ?? '');
      });
    } catch (_) {
      return <String, String>{};
    }
  }
}
