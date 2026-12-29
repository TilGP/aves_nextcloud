import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Nextcloud credentials and options, stored in the app-private shared preferences.
// The app password comes from the Nextcloud Login Flow v2, and is revocable from the server.
class NextcloudCredentials {
  final String server;
  final String loginName;
  final String appPassword;

  const new({
    required this.server,
    required this.loginName,
    required this.appPassword,
  });
}

class NextcloudConfig extends ChangeNotifier {
  static const _serverKey = 'nextcloud_server';
  static const _loginNameKey = 'nextcloud_login_name';
  static const _appPasswordKey = 'nextcloud_app_password';
  static const _remoteRootKey = 'nextcloud_remote_root';
  static const _includeHiddenTagsKey = 'nextcloud_include_hidden_tags';
  static const _includePeopleKey = 'nextcloud_include_people';
  static const _includeUnnamedPeopleKey = 'nextcloud_include_unnamed_people';
  static const _lastSyncKey = 'nextcloud_last_sync_millis';

  static const defaultRemoteRoot = '/InstantUpload';

  SharedPreferences? _prefs;
  NextcloudCredentials? _credentials;

  Future<void> init() async {
    final prefs = _prefs = await SharedPreferences.getInstance();
    final server = prefs.getString(_serverKey);
    final loginName = prefs.getString(_loginNameKey);
    final appPassword = prefs.getString(_appPasswordKey);
    if (server != null && loginName != null && appPassword != null) {
      _credentials = NextcloudCredentials(server: server, loginName: loginName, appPassword: appPassword);
    }
    notifyListeners();
  }

  bool get isConnected => _credentials != null;

  NextcloudCredentials? get credentials => _credentials;

  Future<void> setCredentials(NextcloudCredentials? credentials) async {
    _credentials = credentials;
    final prefs = _prefs ??= await SharedPreferences.getInstance();
    if (credentials != null) {
      await prefs.setString(_serverKey, credentials.server);
      await prefs.setString(_loginNameKey, credentials.loginName);
      await prefs.setString(_appPasswordKey, credentials.appPassword);
    } else {
      await prefs.remove(_serverKey);
      await prefs.remove(_loginNameKey);
      await prefs.remove(_appPasswordKey);
      await prefs.remove(_lastSyncKey);
    }
    notifyListeners();
  }

  // folder (relative to the user files root) where the Nextcloud app uploads photos
  String get remoteRoot => _prefs?.getString(_remoteRootKey) ?? defaultRemoteRoot;

  Future<void> setRemoteRoot(String value) async {
    var root = value.trim();
    if (!root.startsWith('/')) root = '/$root';
    while (root.length > 1 && root.endsWith('/')) {
      root = root.substring(0, root.length - 1);
    }
    await (_prefs ??= await SharedPreferences.getInstance()).setString(_remoteRootKey, root);
    notifyListeners();
  }

  // tags that are not visible in the Nextcloud UI (e.g. some automatic tags)
  bool get includeHiddenTags => _prefs?.getBool(_includeHiddenTagsKey) ?? true;

  Future<void> setIncludeHiddenTags(bool value) async {
    await (_prefs ??= await SharedPreferences.getInstance()).setBool(_includeHiddenTagsKey, value);
    notifyListeners();
  }

  // face clusters from the Recognize app, as read-only `person:<name>` tags
  bool get includePeople => _prefs?.getBool(_includePeopleKey) ?? true;

  Future<void> setIncludePeople(bool value) async {
    await (_prefs ??= await SharedPreferences.getInstance()).setBool(_includePeopleKey, value);
    notifyListeners();
  }

  // people that are not named yet in the Photos app, as `person:#<cluster id>`
  bool get includeUnnamedPeople => _prefs?.getBool(_includeUnnamedPeopleKey) ?? false;

  Future<void> setIncludeUnnamedPeople(bool value) async {
    await (_prefs ??= await SharedPreferences.getInstance()).setBool(_includeUnnamedPeopleKey, value);
    notifyListeners();
  }

  DateTime? get lastSync {
    final millis = _prefs?.getInt(_lastSyncKey);
    return millis != null ? DateTime.fromMillisecondsSinceEpoch(millis) : null;
  }

  Future<void> markSynced() async {
    await (_prefs ??= await SharedPreferences.getInstance()).setInt(_lastSyncKey, DateTime.now().millisecondsSinceEpoch);
    notifyListeners();
  }
}

final NextcloudConfig nextcloudConfig = NextcloudConfig();
