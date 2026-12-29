import 'package:aves/model/nextcloud/nextcloud_config.dart';
import 'package:aves/services/nextcloud/nextcloud_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const _credentials = NextcloudCredentials(server: 'https://cloud.example', loginName: 'til', appPassword: 'secret');

String _multistatus(List<String> responses) =>
    '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">${responses.join()}</d:multistatus>';

String _collection(String href, {String extra = ''}) =>
    '<d:response><d:href>$href</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype>$extra</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>';

void main() {
  test('lists named and unnamed people', () async {
    final client = NextcloudClient(
      _credentials,
      client: MockClient((request) async {
        expect(request.method, 'PROPFIND');
        expect(request.url.path, '/remote.php/dav/recognize/til/faces/');
        return http.Response(
          _multistatus([
            _collection('/remote.php/dav/recognize/til/faces/'),
            _collection('/remote.php/dav/recognize/til/faces/7/', extra: '<nc:face-cluster-id>7</nc:face-cluster-id>'),
            _collection('/remote.php/dav/recognize/til/faces/Anna%20Smith/', extra: '<nc:face-cluster-id>12</nc:face-cluster-id>'),
          ]),
          207,
        );
      }),
    );
    final people = await client.listPeople();
    expect(people.map((p) => (p.clusterId, p.name)), [(7, null), (12, 'Anna Smith')]);
    expect(people.last.pathSegment, 'Anna%20Smith');
  });

  test('falls back to the API key found on the Photos page', () async {
    // base64 of the JSON string "the-key"
    const state = 'InRoZS1rZXki';
    final seenKeys = <String?>[];
    final client = NextcloudClient(
      _credentials,
      client: MockClient((request) async {
        if (request.url.path == '/index.php/apps/photos/') {
          return http.Response('<input type="hidden" id="initial-state-photos-recognizeApiKey" value="$state">', 200);
        }
        final key = request.headers['X-Recognize-Api-Key'];
        seenKeys.add(key);
        if (key == null) {
          return http.Response('<s:message>You must provide a valid X-Recognize-Api-Key</s:message>', 403);
        }
        return http.Response(_multistatus([_collection('/remote.php/dav/recognize/til/faces/')]), 207);
      }),
    );
    expect(await client.listPeople(), isEmpty);
    expect(seenKeys, [null, 'the-key']);
  });

  test('lists the files of a person under the root folder', () async {
    final client = NextcloudClient(
      _credentials,
      client: MockClient((request) async {
        expect(request.url.path, '/remote.php/dav/recognize/til/faces/Anna%20Smith/');
        return http.Response(
          _multistatus([
            _collection('/remote.php/dav/recognize/til/faces/Anna%20Smith/'),
            '<d:response><d:href>/remote.php/dav/recognize/til/faces/Anna%20Smith/5-a.jpg</d:href><d:propstat><d:prop>'
                '<d:getcontentlength>100</d:getcontentlength><oc:fileid>42</oc:fileid>'
                '<nc:realpath>/til/files/InstantUpload/Camera/a.jpg</nc:realpath></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
            '<d:response><d:href>/remote.php/dav/recognize/til/faces/Anna%20Smith/6-b.jpg</d:href><d:propstat><d:prop>'
                '<d:getcontentlength>200</d:getcontentlength><oc:fileid>43</oc:fileid>'
                '<nc:realpath>/til/files/Other/b.jpg</nc:realpath></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>',
          ]),
          207,
        );
      }),
    );
    const person = NextcloudPerson(clusterId: 12, name: 'Anna Smith', pathSegment: 'Anna%20Smith');
    final files = await client.filesOfPerson(person, root: '/InstantUpload');
    expect(files.map((f) => (f.fileId, f.path, f.size)), [(42, '/InstantUpload/Camera/a.jpg', 100)]);
  });
}
