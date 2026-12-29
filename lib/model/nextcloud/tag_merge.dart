class TagMergeResult {
  // tags to keep locally, and as the new synced base state
  final Set<String> merged;

  // changes to push to the cloud
  final Set<String> toAdd, toRemove;

  const new({
    required this.merged,
    required this.toAdd,
    required this.toRemove,
  });
}

// Three-way merge of tag sets, where the cloud wins on conflicts:
// for each tag, if its cloud state differs from the last synced state (`base`), the cloud state is kept
// (discarding any local change), otherwise a local change is pushed to the cloud.
// `canPush` tells whether a local change can be pushed for a given tag (e.g. not for non-assignable cloud tags).
TagMergeResult mergeTags({
  required Set<String> local,
  required Set<String> cloud,
  required Set<String> base,
  bool Function(String tag)? canPush,
}) {
  final merged = <String>{};
  final toAdd = <String>{};
  final toRemove = <String>{};

  for (final tag in {...local, ...cloud, ...base}) {
    final inLocal = local.contains(tag);
    final inCloud = cloud.contains(tag);
    final inBase = base.contains(tag);

    final cloudChanged = inCloud != inBase;
    final localChanged = inLocal != inBase;

    final bool keep;
    if (cloudChanged) {
      keep = inCloud;
    } else if (localChanged && (canPush?.call(tag) ?? true)) {
      keep = inLocal;
      (inLocal ? toAdd : toRemove).add(tag);
    } else {
      keep = inCloud;
    }
    if (keep) merged.add(tag);
  }

  return TagMergeResult(merged: merged, toAdd: toAdd, toRemove: toRemove);
}
