import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:aves/model/nextcloud/nextcloud_config.dart';
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

class NextcloudException implements Exception {
  final String message;
  final int? statusCode;

  const new(this.message, {this.statusCode});

  @override
  String toString() => message;
}

class NextcloudTag {
  final int id;
  final String name;
  final bool userVisible, userAssignable;

  const new({
    required this.id,
    required this.name,
    required this.userVisible,
    required this.userAssignable,
  });
}

class NextcloudRemoteFile {
  final int fileId;

  // path relative to the user files root, e.g. `/InstantUpload/Camera/IMG_0001.jpg`
  final String path;
  final int? size;
  final int? modifiedMillis;

  const new({
    required this.fileId,
    required this.path,
    required this.size,
    required this.modifiedMillis,
  });

  String get name => path.substring(path.lastIndexOf('/') + 1);

  String get parentName {
    final segments = path.split('/');
    return segments.length >= 2 ? segments[segments.length - 2] : '';
  }
}

// a cluster of faces recognized as the same person (Recognize app)
class NextcloudPerson {
  final int clusterId;

  // null until the user names the person in the Photos app
  final String? name;

  // path segment of the cluster collection (the name when set, else the cluster ID)
  final String pathSegment;

  const new({
    required this.clusterId,
    required this.name,
    required this.pathSegment,
  });
}

// WebDAV access to Nextcloud files and system tags:
// https://docs.nextcloud.com/server/latest/developer_manual/client_apis/WebDAV/index.html
class NextcloudClient {
  static const _davNs = 'DAV:';
  static const _ocNs = 'http://owncloud.org/ns';
  static const _ncNs = 'http://nextcloud.org/ns';

  final NextcloudCredentials credentials;
  final http.Client _client;

  new(this.credentials, {http.Client? client}) : _client = client ?? http.Client();

  void close() => _client.close();

  String? _recognizeApiKey;
  bool _recognizeApiKeyFetched = false;

  Map<String, String> get _headers => {
    'User-Agent': 'Aves',
    'Authorization': 'Basic ${base64Encode(utf8.encode('${credentials.loginName}:${credentials.appPassword}'))}',
  };

  String get _userSegment => Uri.encodeComponent(credentials.loginName);

  String get _filesRoot => '/remote.php/dav/files/$_userSegment';

  Uri _uri(String path) => Uri.parse('${credentials.server}$path');

  static String _encodePath(String path) => path.split('/').map(Uri.encodeComponent).join('/');

  Future<http.Response> _send(
    String method,
    String path, {
    Map<String, String> headers = const {},
    String? body,
  }) async {
    final request = http.Request(method, _uri(path));
    request.headers.addAll(_headers);
    request.headers.addAll(headers);
    if (body != null) request.body = body;
    try {
      final streamed = await _client.send(request).timeout(const Duration(seconds: 60));
      return await http.Response.fromStream(streamed);
    } on TimeoutException {
      throw NextcloudException('Request timed out: $method $path');
    } on SocketException catch (e) {
      throw NextcloudException('Network error: ${e.message}');
    }
  }

  Never _fail(String what, http.Response response) {
    if (response.statusCode == 401) {
      throw const NextcloudException('Authentication failed (the app password may have been revoked)', statusCode: 401);
    }
    throw NextcloudException('$what failed (HTTP ${response.statusCode})', statusCode: response.statusCode);
  }

  static Iterable<XmlElement> _responses(String body) => XmlDocument.parse(body).findAllElements('response', namespaceUri: _davNs);

  static String? _prop(XmlElement response, String name, String namespace) {
    return response.findAllElements(name, namespaceUri: namespace).firstOrNull?.innerText;
  }

  // tags

  Future<List<NextcloudTag>> listTags() async {
    final response = await _send(
      'PROPFIND',
      '/remote.php/dav/systemtags/',
      headers: {'Depth': '1', 'Content-Type': 'application/xml'},
      body:
          '<?xml version="1.0"?>'
          '<d:propfind xmlns:d="$_davNs" xmlns:oc="$_ocNs"><d:prop>'
          '<oc:id/><oc:display-name/><oc:user-visible/><oc:user-assignable/>'
          '</d:prop></d:propfind>',
    );
    if (response.statusCode != 207) _fail('Listing tags', response);

    final tags = <NextcloudTag>[];
    for (final r in _responses(response.body)) {
      final id = int.tryParse(_prop(r, 'id', _ocNs) ?? '');
      final name = _prop(r, 'display-name', _ocNs);
      if (id == null || name == null || name.isEmpty) continue;
      tags.add(
        NextcloudTag(
          id: id,
          name: name,
          userVisible: _prop(r, 'user-visible', _ocNs) != 'false',
          userAssignable: _prop(r, 'user-assignable', _ocNs) != 'false',
        ),
      );
    }
    return tags;
  }

  // returns the new tag ID, or null if a tag with this name already exists
  Future<int?> createTag(String name) async {
    final response = await _send(
      'POST',
      '/remote.php/dav/systemtags',
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'name': name, 'userVisible': true, 'userAssignable': true, 'canAssign': true}),
    );
    if (response.statusCode == 409) return null;
    if (response.statusCode != 201) _fail('Creating tag "$name"', response);
    final location = response.headers['content-location'] ?? response.headers['location'];
    final id = int.tryParse(location?.split('/').where((v) => v.isNotEmpty).lastOrNull ?? '');
    if (id == null) throw NextcloudException('Created tag "$name" but could not read its ID');
    return id;
  }

  Future<void> assignTag(int fileId, int tagId) async {
    final response = await _send('PUT', '/remote.php/dav/systemtags-relations/files/$fileId/$tagId');
    // 409: already assigned
    if (response.statusCode != 201 && response.statusCode != 409 && response.statusCode != 204) _fail('Assigning tag', response);
  }

  Future<void> unassignTag(int fileId, int tagId) async {
    final response = await _send('DELETE', '/remote.php/dav/systemtags-relations/files/$fileId/$tagId');
    // 404: already unassigned
    if (response.statusCode != 204 && response.statusCode != 404 && response.statusCode != 200) _fail('Unassigning tag', response);
  }

  // people (Recognize app face clusters)
  // https://github.com/nextcloud/recognize (`lib/Dav/Faces`)
  //
  // Recognize requires an `X-Recognize-Api-Key` header, that the Photos app gets from its page.
  // We first try without it (it is optional if `require_api_key` is disabled on the server),
  // and fall back to reading the key from the Photos page.

  Future<http.Response> _sendRecognize(String method, String path, {Map<String, String> headers = const {}, String? body}) async {
    Future<http.Response> attempt() => _send(
      method,
      path,
      headers: {'X-Recognize-Api-Key': ?_recognizeApiKey, ...headers},
      body: body,
    );

    var response = await attempt();
    if (response.statusCode == 403 && response.body.contains('Recognize-Api-Key') && !_recognizeApiKeyFetched) {
      _recognizeApiKeyFetched = true;
      _recognizeApiKey = await _fetchRecognizeApiKey();
      response = await attempt();
    }
    return response;
  }

  Future<String> _fetchRecognizeApiKey() async {
    const hint = 'Could not get the Recognize API key from the Photos app. '
        'As a workaround, an admin can run: occ config:app:set recognize require_api_key --value=false';
    final response = await _send('GET', '/index.php/apps/photos/');
    if (response.statusCode != 200) {
      throw const NextcloudException(hint);
    }
    final input = RegExp('<input[^>]*initial-state-photos-recognizeApiKey[^>]*>').firstMatch(response.body)?.group(0);
    final value = input != null ? RegExp('value="([^"]*)"').firstMatch(input)?.group(1) : null;
    if (value == null || value.isEmpty) {
      throw const NextcloudException(hint);
    }
    try {
      // initial state values are base64-encoded JSON
      return jsonDecode(utf8.decode(base64Decode(value))) as String;
    } catch (_) {
      throw const NextcloudException(hint);
    }
  }

  String get _facesRoot => '/remote.php/dav/recognize/$_userSegment/faces/';

  Future<List<NextcloudPerson>> listPeople() async {
    final response = await _sendRecognize(
      'PROPFIND',
      _facesRoot,
      headers: {'Depth': '1', 'Content-Type': 'application/xml'},
      body:
          '<?xml version="1.0"?>'
          '<d:propfind xmlns:d="$_davNs" xmlns:nc="$_ncNs"><d:prop>'
          '<d:resourcetype/><nc:face-cluster-id/>'
          '</d:prop></d:propfind>',
    );
    if (response.statusCode == 404) return [];
    if (response.statusCode != 207) _fail('Listing people', response);

    final people = <NextcloudPerson>[];
    for (final r in _responses(response.body)) {
      if (!_isCollection(r)) continue;
      final href = r.findAllElements('href', namespaceUri: _davNs).firstOrNull?.innerText;
      if (href == null) continue;
      final segment = href.split('/').where((v) => v.isNotEmpty).lastOrNull;
      if (segment == null || segment == 'faces') continue; // the collection itself
      final decoded = Uri.decodeComponent(segment);
      final id = int.tryParse(_prop(r, 'face-cluster-id', _ncNs) ?? '') ?? int.tryParse(decoded);
      if (id == null) continue;
      // clusters are named by their numeric ID until the user sets a title (numeric titles are forbidden)
      final isNamed = int.tryParse(decoded) == null;
      people.add(NextcloudPerson(clusterId: id, name: isNamed ? decoded : null, pathSegment: segment));
    }
    return people;
  }

  // files where the person appears, under the given root folder
  Future<List<NextcloudRemoteFile>> filesOfPerson(NextcloudPerson person, {required String root}) async {
    final response = await _sendRecognize(
      'PROPFIND',
      '$_facesRoot${person.pathSegment}/',
      headers: {'Depth': '1', 'Content-Type': 'application/xml'},
      body:
          '<?xml version="1.0"?>'
          '<d:propfind xmlns:d="$_davNs" xmlns:oc="$_ocNs" xmlns:nc="$_ncNs"><d:prop>'
          '<d:resourcetype/><d:getcontentlength/><d:getlastmodified/><oc:fileid/><nc:realpath/>'
          '</d:prop></d:propfind>',
    );
    if (response.statusCode != 207) _fail('Listing photos of a person', response);

    final rootPrefix = root == '/' ? '/' : '$root/';
    final files = <int, NextcloudRemoteFile>{};
    for (final r in _responses(response.body)) {
      if (_isCollection(r)) continue;
      // e.g. `/<user id>/files/InstantUpload/Camera/IMG_0001.jpg`
      final realPath = _prop(r, 'realpath', _ncNs);
      final match = realPath != null ? RegExp('^/[^/]+/files(/.*)\$').firstMatch(realPath) : null;
      if (match == null) continue;
      final path = match.group(1)!;
      if (!path.startsWith(rootPrefix)) continue;
      final file = _toFile(r, path);
      if (file != null) files[file.fileId] = file;
    }
    return files.values.toList();
  }

  // files

  static const _fileProps = '<d:getcontentlength/><d:getlastmodified/><d:resourcetype/><oc:fileid/>';

  // files with the given tag, under the given root folder
  Future<List<NextcloudRemoteFile>> filesWithTag(int tagId, {required String root}) async {
    final response = await _send(
      'REPORT',
      '$_filesRoot/',
      headers: {'Content-Type': 'application/xml'},
      body:
          '<?xml version="1.0"?>'
          '<oc:filter-files xmlns:d="$_davNs" xmlns:oc="$_ocNs">'
          '<d:prop>$_fileProps</d:prop>'
          '<oc:filter-rules><oc:systemtag>$tagId</oc:systemtag></oc:filter-rules>'
          '</oc:filter-files>',
    );
    if (response.statusCode != 207) _fail('Listing files with tag', response);

    final rootPrefix = root == '/' ? '/' : '$root/';
    return _parseFiles(response.body).where((f) => f.path.startsWith(rootPrefix)).toList();
  }

  // all files under the given root folder
  // (`Depth: infinity` is disabled by default on Nextcloud, so we walk the tree)
  Future<List<NextcloudRemoteFile>> crawl(String root) async {
    final files = <NextcloudRemoteFile>[];
    final todo = Queue<String>()..add(root);
    while (todo.isNotEmpty) {
      final dir = todo.removeFirst();
      final response = await _send(
        'PROPFIND',
        '$_filesRoot${_encodePath(dir)}',
        headers: {'Depth': '1', 'Content-Type': 'application/xml'},
        body:
            '<?xml version="1.0"?>'
            '<d:propfind xmlns:d="$_davNs" xmlns:oc="$_ocNs"><d:prop>$_fileProps</d:prop></d:propfind>',
      );
      if (response.statusCode == 404) {
        if (dir == root) throw NextcloudException('Remote folder "$root" does not exist', statusCode: 404);
        continue;
      }
      if (response.statusCode != 207) _fail('Listing folder "$dir"', response);

      for (final r in _responses(response.body)) {
        final path = _relativePath(r);
        if (path == null) continue;
        final trimmed = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
        if (trimmed == dir) continue; // the folder itself
        if (_isCollection(r)) {
          todo.add(trimmed);
        } else {
          final file = _toFile(r, trimmed);
          if (file != null) files.add(file);
        }
      }
    }
    return files;
  }

  static bool _isCollection(XmlElement response) => response.findAllElements('collection', namespaceUri: _davNs).isNotEmpty;

  static String? _relativePath(XmlElement response) {
    final href = response.findAllElements('href', namespaceUri: _davNs).firstOrNull?.innerText;
    if (href == null) return null;
    const marker = '/remote.php/dav/files/';
    final index = href.indexOf(marker);
    if (index < 0) return null;
    // skip the user segment
    final afterMarker = href.substring(index + marker.length);
    final slash = afterMarker.indexOf('/');
    if (slash < 0) return '/';
    return Uri.decodeComponent(afterMarker.substring(slash));
  }

  static NextcloudRemoteFile? _toFile(XmlElement response, String path) {
    final fileId = int.tryParse(_prop(response, 'fileid', _ocNs) ?? '');
    if (fileId == null) return null;
    int? modified;
    final lastModified = _prop(response, 'getlastmodified', _davNs);
    if (lastModified != null) {
      try {
        modified = HttpDate.parse(lastModified).millisecondsSinceEpoch;
      } catch (_) {}
    }
    return NextcloudRemoteFile(
      fileId: fileId,
      path: path,
      size: int.tryParse(_prop(response, 'getcontentlength', _davNs) ?? ''),
      modifiedMillis: modified,
    );
  }

  static List<NextcloudRemoteFile> _parseFiles(String body) {
    final files = <NextcloudRemoteFile>[];
    for (final r in _responses(body)) {
      if (_isCollection(r)) continue;
      final path = _relativePath(r);
      if (path == null) continue;
      final file = _toFile(r, path);
      if (file != null) files.add(file);
    }
    return files;
  }
}
