import 'dart:async';

import 'package:aves/model/nextcloud/nextcloud_config.dart';
import 'package:aves/model/nextcloud/nextcloud_sync.dart';
import 'package:aves/model/nextcloud/nextcloud_tag_store.dart';
import 'package:aves/model/source/collection_source.dart';
import 'package:aves/services/nextcloud/nextcloud_login.dart';
import 'package:aves/theme/icons.dart';
import 'package:aves/widgets/settings/common/tile_leading.dart';
import 'package:aves/widgets/settings/settings_definition.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

// Fork-specific settings, with hardcoded English strings to avoid touching the localization files.
class NextcloudSection extends SettingsSection {
  @override
  String get key => 'nextcloud';

  @override
  Widget icon(BuildContext context) => SettingsTileLeading(
    icon: AIcons.tag,
    color: Theme.of(context).colorScheme.primary,
  );

  @override
  String title(BuildContext context) => 'Nextcloud';

  @override
  Future<List<SettingsTile>> tiles(BuildContext context) async => [SettingsTileNextcloud()];
}

class SettingsTileNextcloud extends SettingsTile {
  @override
  List<String> get settingKeys => const [];

  @override
  String title(BuildContext context) => 'Nextcloud tags';

  @override
  Widget build(BuildContext context) => const _NextcloudPanel();
}

class _NextcloudPanel extends StatefulWidget {
  const new();

  @override
  State<_NextcloudPanel> createState() => _NextcloudPanelState();
}

class _NextcloudPanelState extends State<_NextcloudPanel> {
  final _serverController = TextEditingController();
  final _rootController = TextEditingController();
  bool _busy = false;
  bool _cancelLogin = false;
  String? _status;

  @override
  void initState() {
    super.initState();
    _rootController.text = nextcloudConfig.remoteRoot;
    nextcloudConfig.addListener(_onConfigChanged);
  }

  @override
  void dispose() {
    _cancelLogin = true;
    nextcloudConfig.removeListener(_onConfigChanged);
    _serverController.dispose();
    _rootController.dispose();
    super.dispose();
  }

  void _onConfigChanged() {
    if (mounted) setState(() {});
  }

  void _setStatus(String? status, {bool? busy}) {
    if (!mounted) return;
    setState(() {
      _status = status;
      if (busy != null) _busy = busy;
    });
  }

  Future<void> _connect() async {
    final input = _serverController.text.trim();
    if (input.isEmpty) return;
    _cancelLogin = false;
    _setStatus('Contacting server…', busy: true);
    try {
      final session = await NextcloudLogin.start(input);
      _setStatus('Approve the login in your browser, then come back to Aves.');
      final launched = await launchUrl(session.loginUrl, mode: LaunchMode.externalApplication);
      if (!launched) {
        _setStatus('Could not open the browser. Open this link manually:\n${session.loginUrl}');
      }
      final credentials = await NextcloudLogin.poll(session, isCancelled: () => _cancelLogin);
      if (credentials == null) {
        _setStatus('Login was not completed.', busy: false);
        return;
      }
      await nextcloudConfig.setCredentials(credentials);
      _setStatus('Connected as ${credentials.loginName}.', busy: false);
    } on NextcloudLoginException catch (e) {
      _setStatus(e.message, busy: false);
    }
  }

  Future<void> _disconnect() async {
    final credentials = nextcloudConfig.credentials;
    if (credentials == null) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Disconnect from Nextcloud?'),
        content: const Text(
          'The app password will be revoked. '
          'Tags synced from Nextcloud will be removed from Aves, while the tags on the server are kept.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('Disconnect')),
        ],
      ),
    );
    if (confirmed != true) return;
    final source = context.read<CollectionSource>();
    _setStatus('Disconnecting…', busy: true);
    await NextcloudLogin.revoke(credentials);
    final entryIds = nextcloudTagStore.rows.map((r) => r.entryId).toSet();
    await nextcloudTagStore.clear();
    for (final id in entryIds) {
      source.getEntryById(id)?.invalidateTags();
    }
    source.onCatalogMetadataChanged();
    await nextcloudConfig.setCredentials(null);
    _setStatus('Disconnected.', busy: false);
  }

  Future<void> _sync() async {
    final source = context.read<CollectionSource>();
    await nextcloudConfig.setRemoteRoot(_rootController.text);
    _setStatus('Starting…', busy: true);
    try {
      final report = await NextcloudSync.run(source, onProgress: _setStatus);
      _setStatus(report.toString(), busy: false);
    } catch (e) {
      _setStatus('Sync failed: $e', busy: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final connected = nextcloudConfig.isConnected;
    final lastSync = nextcloudConfig.lastSync;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!connected) ...[
            const Text('Sign in with your Nextcloud server. No app password needs to be created manually.'),
            const SizedBox(height: 8),
            TextField(
              controller: _serverController,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(labelText: 'Server address', hintText: 'cloud.example.com'),
            ),
            const SizedBox(height: 8),
            FilledButton(
              onPressed: _busy ? null : _connect,
              child: const Text('Connect to Nextcloud'),
            ),
            if (_busy)
              TextButton(
                onPressed: () => _cancelLogin = true,
                child: const Text('Cancel'),
              ),
          ] else ...[
            Text('Connected as ${nextcloudConfig.credentials!.loginName} on ${nextcloudConfig.credentials!.server}'),
            if (lastSync != null) Text('Last sync: $lastSync'),
            const SizedBox(height: 8),
            TextField(
              controller: _rootController,
              enabled: !_busy,
              decoration: const InputDecoration(
                labelText: 'Photo upload folder on Nextcloud',
                helperText: 'Where the Nextcloud app uploads your photos (default: /InstantUpload)',
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Include hidden tags'),
              subtitle: const Text('Tags not shown in the Nextcloud UI, which may include automatic tags'),
              value: nextcloudConfig.includeHiddenTags,
              onChanged: _busy ? null : nextcloudConfig.setIncludeHiddenTags,
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Include people'),
              subtitle: const Text('Faces grouped by the Recognize app, as read-only "person:<name>" tags'),
              value: nextcloudConfig.includePeople,
              onChanged: _busy ? null : nextcloudConfig.setIncludePeople,
            ),
            if (nextcloudConfig.includePeople)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Include unnamed people'),
                subtitle: const Text('People you have not named in the Photos app, as "person:#<number>"'),
                value: nextcloudConfig.includeUnnamedPeople,
                onChanged: _busy ? null : nextcloudConfig.setIncludeUnnamedPeople,
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton(onPressed: _busy ? null : _sync, child: const Text('Sync tags now')),
                const SizedBox(width: 8),
                TextButton(onPressed: _busy ? null : _disconnect, child: const Text('Disconnect')),
              ],
            ),
          ],
          if (_status != null) ...[
            const SizedBox(height: 8),
            Text(_status!),
          ],
          if (_busy) const Padding(padding: EdgeInsets.only(top: 8), child: LinearProgressIndicator()),
        ],
      ),
    );
  }
}
