import 'dart:async';
import 'dart:convert';

import 'package:aves/model/nextcloud/nextcloud_config.dart';
import 'package:http/http.dart' as http;

class NextcloudLoginException implements Exception {
  final String message;

  const new(this.message);

  @override
  String toString() => message;
}

class NextcloudLoginSession {
  final String server;
  final Uri loginUrl;
  final Uri pollEndpoint;
  final String pollToken;

  const new({
    required this.server,
    required this.loginUrl,
    required this.pollEndpoint,
    required this.pollToken,
  });
}

// Nextcloud Login Flow v2:
// https://docs.nextcloud.com/server/latest/developer_manual/client_apis/LoginFlow/index.html#login-flow-v2
// The user approves the login in the browser, and the server generates a revocable app password for us.
class NextcloudLogin {
  static const _userAgent = 'Aves';

  static String normalizeServer(String input) {
    var server = input.trim();
    if (!server.contains('://')) {
      server = 'https://$server';
    }
    server = server.replaceFirst(RegExp(r'/index\.php.*$'), '');
    while (server.endsWith('/')) {
      server = server.substring(0, server.length - 1);
    }
    return server;
  }

  static Future<NextcloudLoginSession> start(String serverInput) async {
    final server = normalizeServer(serverInput);
    final http.Response response;
    try {
      response = await http.post(
        Uri.parse('$server/index.php/login/v2'),
        headers: {'User-Agent': _userAgent},
      ).timeout(const Duration(seconds: 20));
    } catch (e) {
      throw NextcloudLoginException('Could not reach $server: $e');
    }
    if (response.statusCode != 200) {
      throw NextcloudLoginException('Unexpected response from $server (HTTP ${response.statusCode})');
    }
    try {
      final json = jsonDecode(response.body) as Map<String, dynamic>;
      final poll = json['poll'] as Map<String, dynamic>;
      return NextcloudLoginSession(
        server: server,
        loginUrl: Uri.parse(json['login'] as String),
        pollEndpoint: Uri.parse(poll['endpoint'] as String),
        pollToken: poll['token'] as String,
      );
    } catch (e) {
      throw NextcloudLoginException('Invalid login flow response from $server');
    }
  }

  // polls until the user approves the login in the browser, `isCancelled` returns true, or the timeout elapses
  static Future<NextcloudCredentials?> poll(
    NextcloudLoginSession session, {
    required bool Function() isCancelled,
    Duration interval = const Duration(seconds: 2),
    Duration timeout = const Duration(minutes: 20),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!isCancelled() && DateTime.now().isBefore(deadline)) {
      try {
        final response = await http.post(
          session.pollEndpoint,
          headers: {'User-Agent': _userAgent},
          body: {'token': session.pollToken},
        );
        if (response.statusCode == 200) {
          final json = jsonDecode(response.body) as Map<String, dynamic>;
          return NextcloudCredentials(
            server: normalizeServer(json['server'] as String? ?? session.server),
            loginName: json['loginName'] as String,
            appPassword: json['appPassword'] as String,
          );
        }
        // 404 means the login is still pending
      } catch (_) {
        // transient network error, keep polling
      }
      await Future<void>.delayed(interval);
    }
    return null;
  }

  // revoke the app password on the server
  static Future<void> revoke(NextcloudCredentials credentials) async {
    try {
      await http.delete(
        Uri.parse('${credentials.server}/ocs/v2.php/core/apppassword'),
        headers: {
          'User-Agent': _userAgent,
          'OCS-APIRequest': 'true',
          'Authorization': 'Basic ${base64Encode(utf8.encode('${credentials.loginName}:${credentials.appPassword}'))}',
        },
      ).timeout(const Duration(seconds: 15));
    } catch (_) {
      // best effort, the user can still revoke it from the server security settings
    }
  }
}
