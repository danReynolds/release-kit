import 'dart:convert';
import 'dart:io';

import '../../engine/process_guard.dart';
import '../../engine/reconciliation.dart';
import '../../engine/tools.dart';
import '../../engine/verdict.dart';
import '../../transforms/digest.dart';

/// Publishes a set of assets as one immutable release.
///
/// A forge cannot publish several assets at once: a release object is created,
/// then assets are uploaded to it. So rk fills a draft privately, verifies it,
/// and publishes once — an interrupted upload must never leave a permanent
/// release missing files.
///
/// The draft is a staging area, not memory: the workspace holds every artifact.
/// rk resumes only an exact uploaded subset; an ambiguous or divergent draft
/// is left untouched for the operator to inspect.
class GithubRelease {
  GithubRelease({
    required this.tools,
    required this.repository,
    required this.workingDirectory,
    this.observations,
  });

  final Tools tools;

  /// `owner/name`.
  final String repository;

  final String workingDirectory;

  /// Only initial snapshot readers share observations. Publication readers
  /// omit this map so every check observes the forge again.
  final Map<String, Future<GithubReleaseObservation>>? observations;

  /// How the release for [tag] stands.
  ///
  /// The tag is asked about by name rather than looked for in a list. A listing
  /// is paged, and a tag missing from the page rk happened to read is not a tag
  /// that does not exist — concluding absence from it would be exactly the
  /// collapse rk must never make.
  Future<Inspection> inspect(
    String tag,
    Set<String> expectedAssets, {
    required bool prerelease,
  }) async {
    return _inspect(
      tag: tag,
      expectedAssets: expectedAssets,
      expectedPrerelease: prerelease,
    );
  }

  /// Inspects the public release against its stage, including asset bytes.
  ///
  /// Before a stage exists, [inspect] can answer only inventory. Once a receipt
  /// exists, this is the stronger question: tag, asset names, and every asset
  /// digest must all match. A title or notes edited on GitHub after
  /// publishing change none of that. A download failure is unknown rather
  /// than a digest mismatch — not being able to read bytes is not evidence
  /// about them.
  Future<Inspection> inspectExact(GithubReleaseExpectation expected) =>
      _inspect(
        tag: expected.tag,
        expectedAssets: expected.assetSha256.keys.toSet(),
        expectedDigests: expected.assetSha256,
        expectedPrerelease: expected.prerelease,
      );

  /// Reads the digests of public assets consumed by another target.
  ///
  /// This proves only the direct dependency: the named release exists with
  /// its complete expected inventory, and these are the bytes its consumers
  /// download. It deliberately does not reconstruct historical source or a
  /// local stage. GitHub's digest is preferred; older responses fall back to
  /// downloading and hashing the exact public asset.
  Future<GithubAssetDigestRead> readAssetDigests({
    required String tag,
    required Set<String> expectedAssets,
    required Set<String> requestedAssets,
    required bool prerelease,
  }) async {
    if (!expectedAssets.containsAll(requestedAssets)) {
      return GithubAssetDigestRead._(
        const Inspection.unknown(
          'a requested consumer asset is not in the expected release',
        ),
        {},
      );
    }
    final observed = await _readRelease(tag);
    if (!observed.inspection.isExact) {
      return GithubAssetDigestRead._(observed.inspection, const {});
    }
    final release = observed._release!;
    final surface = _compareRelease(
      release,
      tag: tag,
      expectedAssets: expectedAssets,
      expectedPrerelease: prerelease,
    );
    if (!surface.isExact) return GithubAssetDigestRead._(surface, const {});

    final digests = <String, String>{};
    for (final name in requestedAssets.toList()..sort()) {
      final providerDigest = _publishedDigest(release, name);
      if (providerDigest != null) {
        digests[name] = providerDigest;
        continue;
      }
      final downloaded = await _downloadAssetBytes(tag, name);
      if (downloaded.bytes == null) {
        return GithubAssetDigestRead._(
          Inspection.unknown(
            downloaded.problem ?? '$name produced no readable bytes',
          ),
          const {},
        );
      }
      digests[name] = Sha256.hex(downloaded.bytes!);
    }
    return GithubAssetDigestRead._(
      Inspection.exact(
        detail: 'published asset digests read',
        evidence: {
          for (final entry in digests.entries)
            entry.key: 'sha256 ${entry.value}',
        },
      ),
      digests,
    );
  }

  Future<Inspection> _inspect({
    required String tag,
    required Set<String> expectedAssets,
    Map<String, String>? expectedDigests,
    required bool expectedPrerelease,
  }) async {
    if (expectedDigests != null) {
      for (final entry in expectedDigests.entries) {
        if (!_isSha256(entry.value)) {
          return Inspection.unknown(
            'the expected digest for ${entry.key} is not SHA-256',
          );
        }
      }
    }

    final observed = await _readRelease(tag);
    if (!observed.inspection.isExact) return observed.inspection;
    final surface = _compareRelease(
      observed._release!,
      tag: tag,
      expectedAssets: expectedAssets,
      expectedPrerelease: expectedPrerelease,
    );
    if (!surface.isExact) return surface;
    if (expectedDigests != null) {
      return _inspectAssetBytes(
        tag,
        expectedDigests,
        release: observed._release,
      );
    }
    return surface;
  }

  Future<GithubReleaseObservation> _readRelease(String tag) =>
      observations?.putIfAbsent(
        '$repository/$tag',
        () => _observeRelease(tag),
      ) ??
      _observeRelease(tag);

  Future<GithubReleaseObservation> _observeRelease(String tag) async {
    final lookup = await _view(tag);
    switch (lookup) {
      case _NotFound():
        return const GithubReleaseObservation._failed(Inspection.absent());
      case _Unreadable(:final reason):
        return GithubReleaseObservation._failed(Inspection.unknown(reason));
      case _Found(:final release):
        if (release.isDraft) {
          return GithubReleaseObservation._failed(
            Inspection.absent(detail: 'a draft exists with ${release.id}'),
          );
        }
        if (release.assets == null) {
          return const GithubReleaseObservation._failed(
            Inspection.unknown(
              'the release exists but its assets could not be listed',
            ),
          );
        }
        return GithubReleaseObservation._exact(release);
    }
  }

  /// Compares what makes [release] this release: its tag, maturity and
  /// asset inventory. Its title and notes are prose its owner may edit.
  Inspection _compareRelease(
    _Release release, {
    required String tag,
    Set<String>? expectedAssets,
    required bool expectedPrerelease,
  }) {
    final differences = <String, String>{};
    if (release.tag != tag) {
      differences['tag'] = 'published ${release.tag}, expected $tag';
    }
    if (release.isPrerelease != expectedPrerelease) {
      differences['prerelease'] = expectedPrerelease
          ? 'published as stable, expected prerelease'
          : 'published as prerelease, expected stable';
    }

    if (differences.isNotEmpty) {
      return Inspection.conflict(
        'release metadata differs from what this configuration produces',
        evidence: differences,
      );
    }
    if (expectedAssets != null) {
      // A public release is an append-only coordinate in rk even though the
      // provider offers edit/delete APIs. The same inventory rule used by
      // registries therefore owns missing and extra members here too.
      return PublicReconciliation.appendOnly(
        label: 'the GitHub Release asset inventory',
        expected: expectedAssets,
        published: release.assets!,
        occupiedDetail: 'published',
      );
    }
    return const Inspection.exact(detail: 'published');
  }

  Future<Inspection> _inspectAssetBytes(
    String tag,
    Map<String, String> expectedDigests, {
    _Release? release,
  }) async {
    try {
      final names = expectedDigests.keys.toList()..sort();
      // Assets are independent immutable coordinates. Reading them serially
      // multiplied the per-command timeout by the inventory size (five alpha
      // assets could mean ten minutes). Start every missing download
      // together, then classify in sorted name order so output and conflict
      // precedence remain deterministic.
      final reads = <String, Future<({List<int>? bytes, String? problem})>>{
        for (final name in names)
          if (_publishedDigest(release, name) == null)
            name: _downloadAssetBytes(
              tag,
              name,
              assetId: release?.assetMetadata?[name]?.id,
            ),
      };
      final completed = await Future.wait([
        for (final entry in reads.entries)
          entry.value.then((value) => (name: entry.key, value: value)),
      ]);
      final downloaded = {for (final item in completed) item.name: item.value};

      final publishedDigests = <String, String>{};
      final unreadable = <String, String>{};
      for (final name in names) {
        final bytes = downloaded[name]?.bytes;
        final providerDigest = _publishedDigest(release, name);
        final problem = downloaded[name]?.problem;
        if (bytes == null && providerDigest == null) {
          unreadable[name] = problem ?? '$name produced no readable bytes';
          continue;
        }
        final actual = providerDigest ?? Sha256.hex(bytes!);
        publishedDigests[name] = actual;
      }
      // A proven immutable mismatch outranks an unreadable sibling. Unknown
      // means rk lacks a fact; it cannot erase a conflict already established.
      final compared = PublicReconciliation.appendOnly(
        label: 'the GitHub Release assets',
        expected: names.toSet(),
        published: names.toSet(),
        expectedProofs: {
          for (final entry in expectedDigests.entries)
            entry.key: 'sha256:${entry.value.toLowerCase()}',
        },
        publishedProofs: {
          for (final entry in publishedDigests.entries)
            entry.key: 'sha256:${entry.value.toLowerCase()}',
        },
        verifiedDetail: 'published metadata and asset bytes match',
      );
      if (compared.verdict == Verdict.conflict) {
        return Inspection.conflict(
          'published asset bytes differ from the staged release',
          evidence: compared.evidence,
        );
      }
      if (unreadable.isNotEmpty) {
        return Inspection.unknown(unreadable.entries.first.value);
      }
      return compared;
    } on Object catch (error) {
      return Inspection.unknown(
        'published asset bytes could not be read: $error',
      );
    }
  }

  static String? _publishedDigest(_Release? release, String name) {
    final raw = release?.assetMetadata?[name]?.digest;
    return raw == null
        ? null
        : RegExp(
            r'^sha256:([0-9a-fA-F]{64})$',
          ).firstMatch(raw)?.group(1)?.toLowerCase();
  }

  /// Proves the bytes on one exact private release response.
  ///
  /// GitHub computes the SHA-256 after an upload reaches the `uploaded` state.
  /// Reading that digest from [_viewById] binds the proof to the draft that rk
  /// will PATCH; a tag lookup could select another same-tag draft or release.
  Inspection _inspectDraftAssets(
    _Release draft,
    Map<String, String> expectedDigests,
    Map<String, int> expectedSizes,
  ) {
    final metadata = draft.assetMetadata;
    if (metadata == null) {
      return const Inspection.unknown(
        'the private draft asset metadata could not be read',
      );
    }

    final ids = <String>{};
    final mismatches = <String, String>{};
    for (final name in expectedDigests.keys.toList()..sort()) {
      final asset = metadata[name];
      if (asset == null ||
          asset.id == null ||
          asset.state == null ||
          asset.size == null ||
          asset.digest == null) {
        return Inspection.unknown(
          'the private draft metadata for $name is incomplete',
        );
      }
      if (!ids.add(asset.id!)) {
        return const Inspection.unknown(
          'the private draft returned one asset id for several names',
        );
      }
      if (asset.state != 'uploaded') {
        mismatches[name] = 'state ${asset.state}, expected uploaded';
        continue;
      }
      final serverDigest = RegExp(
        r'^sha256:([0-9a-fA-F]{64})$',
      ).firstMatch(asset.digest!)?.group(1)?.toLowerCase();
      if (serverDigest == null) {
        return Inspection.unknown(
          'the private draft digest for $name is not SHA-256',
        );
      }
      final expectedDigest = expectedDigests[name]!.toLowerCase();
      final expectedSize = expectedSizes[name]!;
      if (asset.size != expectedSize || serverDigest != expectedDigest) {
        mismatches[name] =
            'size ${asset.size}, sha256 $serverDigest; expected '
            'size $expectedSize, sha256 $expectedDigest';
      }
    }
    if (mismatches.isNotEmpty) {
      return Inspection.conflict(
        'private draft asset bytes differ from the staged release',
        evidence: mismatches,
      );
    }
    return Inspection.exact(
      detail: 'private draft metadata and asset digests match',
      evidence: {
        for (final name in expectedDigests.keys)
          name: 'sha256 ${expectedDigests[name]!.toLowerCase()}',
      },
    );
  }

  static final _globMeta = RegExp(r'[*?\[\]\\]');

  Future<({List<int>? bytes, String? problem})> _downloadAssetBytes(
    String tag,
    String name, {
    String? assetId,
  }) async {
    if (_globMeta.hasMatch(name)) {
      if (assetId == null) {
        return (
          bytes: null,
          problem:
              '$name contains glob metacharacters and has no asset id for '
              'exact download',
        );
      }
      final downloaded = await tools.run('gh', [
        'api',
        '-H',
        'Accept: application/octet-stream',
        'repos/$repository/releases/assets/$assetId',
      ], workingDirectory: workingDirectory);
      if (!downloaded.ok) {
        return (
          bytes: null,
          problem: '$name could not be downloaded: ${downloaded.summary}',
        );
      }
      return (bytes: downloaded.bytes, problem: null);
    }
    final Directory scratch;
    try {
      scratch = await Directory.systemTemp.createTemp('rk-gh-inspect-');
    } on Object catch (error) {
      return (
        bytes: null,
        problem: 'published asset bytes could not be read: $error',
      );
    }
    ProcessGuard.trackScratch(scratch);
    try {
      // The output filename is ours rather than the asset name. Apart from
      // avoiding path traversal, this makes existence an unambiguous receipt
      // for this one command in an otherwise empty directory.
      final outputPath = '${scratch.path}/asset';
      final downloaded = await tools.run('gh', [
        'release',
        'download',
        tag,
        '--repo',
        repository,
        '--pattern',
        name,
        '--output',
        outputPath,
      ], workingDirectory: workingDirectory);
      if (!downloaded.ok) {
        return (
          bytes: null,
          problem: '$name could not be downloaded: ${downloaded.summary}',
        );
      }
      final file = File(outputPath);
      if (!await file.exists()) {
        return (
          bytes: null,
          problem: 'GitHub reported downloading $name but produced no bytes',
        );
      }
      return (bytes: await file.readAsBytes(), problem: null);
    } on Object catch (error) {
      return (
        bytes: null,
        problem: 'published asset bytes could not be read: $error',
      );
    } finally {
      ProcessGuard.untrackScratch(scratch);
      try {
        await scratch.delete(recursive: true);
      } on Object {
        // Scratch cleanup cannot change what the forge answered.
      }
    }
  }

  /// Creates a private draft, fills and validates it, then publishes it.
  ///
  /// GitHub has no atomic multi-asset public create. A single
  /// `gh release create <assets...>` still creates the public release before
  /// every upload is known complete. The only safe transaction boundary is a
  /// draft: asset failures leave private debris, while the final PATCH is the
  /// sole act that can make the already-complete inventory public.
  Future<PublishOutcome> publish({
    required String tag,
    required String title,
    required String notesPath,
    required List<GithubReleaseAssetUpload> assets,
    required bool prerelease,
    void Function(GithubPublishEvent event, int current, int total)? onProgress,
  }) async {
    var draftEffect = DraftEffect.none;
    PublishOutcome failed(String problem, {String? transcript}) =>
        PublishOutcome.failed(
          problem,
          draftEffect: draftEffect,
          transcript: transcript,
        );

    final url = 'https://github.com/$repository/releases/tag/$tag';
    // The stage was checked against its receipt just before this act, so
    // its files are read here, not checked again.
    final String notes;
    try {
      notes = File(notesPath).readAsStringSync();
    } on Object catch (error) {
      return failed('the staged release notes could not be read: $error');
    }
    final ordered = [...assets]
      ..sort((left, right) => left.publicName.compareTo(right.publicName));
    final names = [for (final asset in ordered) asset.publicName];
    final assetSha256 = {
      for (final asset in ordered) asset.publicName: asset.sha256,
    };
    final assetSizes = {
      for (final asset in ordered) asset.publicName: asset.size,
    };

    onProgress?.call(GithubPublishEvent.drafting, 0, ordered.length);
    final (drafts: existing, :listed) = await _drafts(tag);
    if (existing == null) {
      return failed(
        listed.ok
            ? "GitHub's release list could not be read"
            : 'GitHub could not be read: ${listed.summary}',
        // A list that did not parse is the whole release history; gh's
        // failure is what is worth keeping.
        transcript: listed.ok ? null : listed.transcript,
      );
    }
    if (existing.length > 1) {
      return failed(
        '${existing.length} private drafts already use $tag; rk will not '
        'choose, replace, or delete one',
      );
    }

    final Directory scratch;
    try {
      scratch = await Directory.systemTemp.createTemp('rk-gh-publish-');
    } on Object catch (error) {
      return failed('the private draft could not be prepared: $error');
    }
    ProcessGuard.trackScratch(scratch);
    try {
      String draftId;
      late List<GithubReleaseAssetUpload> missing;
      if (existing case [final candidate]) {
        final observed = await _viewById(candidate.id);
        if (observed is! _Found) {
          return failed(
            'private draft ${candidate.id} could not be read for recovery: '
            '${observed.why}',
          );
        }
        final reconciliation = _inspectDraftSubset(
          observed.release,
          tag: tag,
          title: title,
          body: notes,
          expected: ordered,
          prerelease: prerelease,
        );
        if (!reconciliation.inspection.isExact) {
          return failed(
            'private draft ${candidate.id} is not an exact resumable subset: '
            '${reconciliation.inspection.detail ?? reconciliation.inspection.verdict.name}. '
            '${_startOver(candidate.id)}',
          );
        }
        // An interrupted upload leaves GitHub's documented `starter` asset on
        // the private draft. Because the draft metadata and every finished
        // asset already match our frozen release, deleting only those
        // incomplete starter assets lets re-running self-heal without
        // re-uploading finished archives.
        for (final starter in reconciliation.starterAssets) {
          draftEffect = DraftEffect.uncertain;
          final deleted = await tools.run('gh', [
            'api',
            '-X',
            'DELETE',
            'repos/$repository/releases/assets/${starter.id}',
          ], workingDirectory: workingDirectory);
          if (!deleted.ok) {
            return failed(
              'incomplete asset ${starter.asset.publicName} on private draft '
              '${candidate.id} could not be removed for retry: '
              '${deleted.summary}. ${_startOver(candidate.id)}',
              transcript: deleted.transcript,
            );
          }
          draftEffect = DraftEffect.changed;
        }
        draftId = candidate.id;
        missing = reconciliation.missing;
      } else {
        final createInput = File('${scratch.path}/create.json');
        await createInput.writeAsString(
          jsonEncode({
            'tag_name': tag,
            'name': title,
            'body': notes,
            'draft': true,
            'prerelease': prerelease,
          }),
        );
        draftEffect = DraftEffect.uncertain;
        final created = await tools.run('gh', [
          'api',
          '-X',
          'POST',
          'repos/$repository/releases',
          '--input',
          createInput.path,
        ], workingDirectory: workingDirectory);

        final createdId = _releaseIdIn(created.stdout);
        if (createdId == null) {
          final (drafts: afterCreate, listed: _) = await _drafts(tag);
          if (afterCreate == null || afterCreate.length != 1) {
            if (afterCreate?.isEmpty == true) draftEffect = DraftEffect.none;
            return failed(
              'the private draft could not be identified after create: '
              '${created.summary}',
              transcript: created.transcript,
            );
          }
          draftId = afterCreate.single.id;
        } else {
          draftId = createdId;
        }
        draftEffect = DraftEffect.changed;
        missing = ordered;
      }

      for (final (index, asset) in missing.indexed) {
        onProgress?.call(
          GithubPublishEvent.uploading,
          index + 1,
          missing.length,
        );
        final name = asset.publicName;
        draftEffect = DraftEffect.uncertain;
        final uploaded = await tools.run('gh', [
          'api',
          '-X',
          'POST',
          '-H',
          'Content-Type: application/octet-stream',
          '--input',
          asset.stagedPath,
          // An absolute upload endpoint keeps github.com as gh's auth
          // authority. Selecting uploads.github.com with --hostname instead
          // asks gh for a separate host login and builds an Enterprise-style
          // /api/v3 URL, neither of which is the GitHub upload API.
          'https://uploads.github.com/repos/$repository/releases/'
              '$draftId/assets?name='
              '${Uri.encodeQueryComponent(name)}',
        ], workingDirectory: workingDirectory);
        if (!uploaded.ok) {
          final observed = await _viewById(draftId);
          if (observed is _Found && !observed.release.isDraft) {
            draftEffect = DraftEffect.changed;
            return PublishOutcome.lostTrack(
              'release $draftId became public before rk authorized '
              'publication',
              url: url,
              draftEffect: draftEffect,
              transcript: uploaded.transcript,
            );
          }
          final named =
              observed is _Found &&
              observed.release.isDraft &&
              observed.release.assets?.contains(name) == true;
          if (!named) {
            if (observed is! _Unreadable) {
              draftEffect = DraftEffect.changed;
            }
            return failed(
              'uploading $name to private draft $draftId did not complete: '
              '${uploaded.summary}',
              transcript: uploaded.transcript,
            );
          }
          // A name in the draft inventory proves neither that the upload
          // finished nor that it landed the staged bytes. Reconcile only from
          // GitHub's digest on this exact private draft id.
          draftEffect = DraftEffect.changed;
          final reconciliation = _inspectDraftSubset(
            observed.release,
            tag: tag,
            title: title,
            body: notes,
            expected: ordered,
            prerelease: prerelease,
          );
          if (!reconciliation.inspection.isExact ||
              reconciliation.missing.any(
                (missing) => missing.publicName == name,
              )) {
            final interruptedStarter = reconciliation.starterAssets.any(
              (starter) => starter.asset.publicName == name,
            );
            return failed(
              interruptedStarter
                  ? 'uploading $name to private draft $draftId did not finish '
                        '(left incomplete on the draft); re-run to replace '
                        'only this upload and continue'
                  : 'uploading $name to private draft $draftId could not be '
                        'reconciled by bytes: '
                        '${reconciliation.inspection.detail ?? reconciliation.inspection.verdict.name}. '
                        '${_startOver(draftId)}',
              transcript: uploaded.transcript,
            );
          }
        }
        draftEffect = DraftEffect.changed;
      }

      // This is the publication gate. The draft must still be private and must
      // already carry the complete inventory and staged bytes. Its title and
      // notes are the ones this run created or resumed. Post-act inspection
      // repeats the byte check against public reality; it is confirmation,
      // not the first point at which bad bytes are found.
      final beforePublish = await _viewById(draftId);
      if (beforePublish is! _Found) {
        return failed(
          'private draft $draftId could not be read before publication: '
          '${beforePublish.why}',
        );
      }
      final draft = beforePublish.release;
      if (!draft.isDraft) {
        return PublishOutcome.lostTrack(
          'release $draftId became public before rk authorized publication',
          url: url,
          draftEffect: draftEffect,
        );
      }
      final surface = _compareRelease(
        draft,
        tag: tag,
        expectedAssets: names.toSet(),
        expectedPrerelease: prerelease,
      );
      if (!surface.isExact) {
        return failed(
          'private draft $draftId is incomplete: '
          '${surface.detail ?? surface.verdict.name}',
        );
      }
      final draftBytes = _inspectDraftAssets(draft, assetSha256, assetSizes);
      if (!draftBytes.isExact) {
        return failed(
          'private draft $draftId does not contain the staged bytes: '
          '${draftBytes.detail ?? draftBytes.verdict.name}',
        );
      }

      onProgress?.call(
        GithubPublishEvent.publishing,
        ordered.length,
        ordered.length,
      );
      final publishInput = File('${scratch.path}/publish.json');
      await publishInput.writeAsString(
        jsonEncode({'draft': false, 'prerelease': prerelease}),
      );
      final published = await tools.run('gh', [
        'api',
        '-X',
        'PATCH',
        'repos/$repository/releases/$draftId',
        '--input',
        publishInput.path,
      ], workingDirectory: workingDirectory);

      // The shared read-back decides what a failed response did.
      if (published.ok) {
        return PublishOutcome.published(url, draftEffect: draftEffect);
      }
      return PublishOutcome.lostTrack(
        'publishing the complete draft did not return successfully: '
        '${published.summary}',
        url: url,
        draftEffect: DraftEffect.uncertain,
        transcript: published.transcript,
      );
    } on Object catch (error) {
      return failed('the private release draft failed: $error');
    } finally {
      ProcessGuard.untrackScratch(scratch);
      try {
        await scratch.delete(recursive: true);
      } on Object {
        // Public truth does not depend on scratch cleanup.
      }
    }
  }

  ({
    Inspection inspection,
    List<GithubReleaseAssetUpload> missing,
    List<({GithubReleaseAssetUpload asset, String id})> starterAssets,
  })
  _inspectDraftSubset(
    _Release draft, {
    required String tag,
    required String title,
    required String body,
    required List<GithubReleaseAssetUpload> expected,
    required bool prerelease,
  }) {
    if (!draft.isDraft) {
      return (
        inspection: const Inspection.conflict(
          'the candidate release is not private',
        ),
        missing: const [],
        starterAssets: const [],
      );
    }
    if (!draft.titleReadable || !draft.bodyReadable || draft.assets == null) {
      return (
        inspection: const Inspection.unknown(
          'the private draft metadata or inventory is unreadable',
        ),
        missing: const [],
        starterAssets: const [],
      );
    }
    final differences = <String, String>{};
    if (draft.tag != tag) {
      differences['tag'] = 'published ${draft.tag}, expected $tag';
    }
    if (draft.title != title) {
      differences['title'] = 'private draft title differs';
    }
    if (draft.body != body) differences['body'] = 'private draft body differs';
    if (draft.isPrerelease != prerelease) {
      differences['prerelease'] = prerelease
          ? 'private draft is stable, expected prerelease'
          : 'private draft is a prerelease, expected stable';
    }
    final expectedNames = expected.map((asset) => asset.publicName).toSet();
    final extra = draft.assets!.difference(expectedNames);
    for (final name in extra) {
      differences[name] = 'not in the frozen release inventory';
    }
    final missing = <GithubReleaseAssetUpload>[];
    final starterAssets = <({GithubReleaseAssetUpload asset, String id})>[];
    final presentUploaded = <GithubReleaseAssetUpload>[];
    final metadata = draft.assetMetadata;
    for (final asset in expected) {
      if (!draft.assets!.contains(asset.publicName)) {
        missing.add(asset);
        continue;
      }
      final info = metadata?[asset.publicName];
      if (info != null && info.state == 'starter' && info.id != null) {
        starterAssets.add((asset: asset, id: info.id!));
        missing.add(asset);
      } else {
        presentUploaded.add(asset);
      }
    }
    if (differences.isNotEmpty) {
      return (
        inspection: Inspection.conflict(
          'private draft differs from the frozen release',
          evidence: differences,
        ),
        missing: missing,
        starterAssets: const [],
      );
    }
    final bytes = _inspectDraftAssets(
      draft,
      {for (final asset in presentUploaded) asset.publicName: asset.sha256},
      {for (final asset in presentUploaded) asset.publicName: asset.size},
    );
    return (
      inspection: bytes,
      missing: missing,
      starterAssets: bytes.isExact ? starterAssets : const [],
    );
  }

  Future<_Lookup> _viewById(String id) async {
    final ToolResult result;
    try {
      result = await tools.run('gh', [
        'api',
        'repos/$repository/releases/$id',
      ], workingDirectory: workingDirectory);
    } on Object catch (error) {
      return _Unreadable('GitHub could not read release $id: $error');
    }
    if (!result.ok) {
      return _Unreadable(
        'GitHub could not read release $id: ${result.summary}',
      );
    }
    return _decodeRelease(result.stdout);
  }

  /// Asks the forge about one tag.
  ///
  /// Three answers, kept apart because they mean different things to a
  /// caller: it is not there, it is there, or rk could not find out. Read
  /// through `gh api`, whose error line carries the HTTP status — a code,
  /// where the porcelain (`gh release view`) says the same "release not
  /// found" prose for a missing release and for one it hit mid-flight, and
  /// rewords it between versions. Anything that is not a 404 is unreadable
  /// rather than absent.
  ///
  /// A 404 alone is still not absence: GitHub answers 404 for a repository
  /// the token cannot see, deliberately. Absence is concluded only once the
  /// repository has answered for itself.
  Future<_Lookup> _view(String tag) async {
    final ToolResult result;
    try {
      result = await tools.run('gh', [
        'api',
        'repos/$repository/releases/tags/${Uri.encodeComponent(tag)}',
      ], workingDirectory: workingDirectory);
    } on Object catch (error) {
      return _Unreadable('GitHub could not be read: $error');
    }

    if (!result.ok) {
      if (result.summary.contains('(HTTP 404)')) {
        return await _repositoryIsReadable()
            ? const _NotFound()
            : _Unreadable(
                'the repository $repository could not be read, so rk cannot '
                'tell whether $tag is released',
              );
      }
      return _Unreadable('GitHub could not be read: ${result.summary}');
    }

    return _decodeRelease(result.stdout);
  }

  _Lookup _decodeRelease(String response) {
    try {
      final decoded = jsonDecode(response);
      if (decoded is! Map) {
        return const _Unreadable('GitHub answered something unreadable');
      }
      if (decoded['tag_name'] is! String ||
          decoded['draft'] is! bool ||
          decoded['prerelease'] is! bool ||
          decoded['id'] is! int) {
        return const _Unreadable(
          'GitHub answered without a readable release identity',
        );
      }
      final assets = decoded['assets'];
      if (assets is! List) {
        return const _Unreadable(
          'GitHub answered without a readable asset inventory',
        );
      }
      final assetNames = <String>{};
      final assetMetadata = <String, _ReleaseAsset>{};
      for (final asset in assets) {
        if (asset is! Map || asset['name'] is! String) {
          return const _Unreadable(
            'GitHub returned a malformed asset inventory',
          );
        }
        final name = asset['name'] as String;
        if (!assetNames.add(name)) {
          return const _Unreadable(
            'GitHub returned duplicate names in its asset inventory',
          );
        }
        assetMetadata[name] = _ReleaseAsset(
          id: asset['id'] is int ? '${asset['id']}' : null,
          state: asset['state'] is String ? asset['state'] as String : null,
          size: asset['size'] is int ? asset['size'] as int : null,
          digest: asset['digest'] is String ? asset['digest'] as String : null,
        );
      }
      final hasTitle = decoded.containsKey('name');
      final hasBody = decoded.containsKey('body');
      if ((hasTitle && decoded['name'] != null && decoded['name'] is! String) ||
          (hasBody && decoded['body'] != null && decoded['body'] is! String)) {
        return const _Unreadable('GitHub returned malformed release metadata');
      }
      return _Found(
        _Release(
          tag: decoded['tag_name'] as String,
          isDraft: decoded['draft'] as bool,
          isPrerelease: decoded['prerelease'] as bool,
          id: '${decoded['id']}',
          assets: assetNames,
          assetMetadata: assetMetadata,
          title: hasTitle ? decoded['name'] as String? : null,
          body: hasBody ? decoded['body'] as String? : null,
          titleReadable: hasTitle,
          bodyReadable: hasBody,
        ),
      );
    } on Object catch (error) {
      return _Unreadable('GitHub answered something unreadable: $error');
    }
  }

  /// Whether the forge will tell rk about the repository at all.
  Future<bool> _repositoryIsReadable() async {
    try {
      final result = await tools.run('gh', [
        'repo',
        'view',
        repository,
        '--json',
        'name',
      ], workingDirectory: workingDirectory);
      return result.ok;
    } on Object {
      return false;
    }
  }

  /// How to recover from private draft [id] that rk will not resume: an
  /// upload cut off can leave an asset GitHub never finished, and rk does not
  /// delete what it cannot account for. Nothing in a draft is public.
  String _startOver(String id) =>
      'The draft is private: delete it with gh api -X DELETE '
      'repos/$repository/releases/$id, then re-run to upload every asset '
      'again';

  /// Drafts carrying [tag], which a lookup by tag alone would not surface —
  /// the tags endpoint returns only published releases.
  ///
  /// `--paginate` walks every page. The porcelain version of this took
  /// `--limit 100`, a silent cap: draft number 101 survived the sweep and
  /// blocked the create it existed to unblock.
  ///
  /// [listed] is gh's answer, which says why when [drafts] is null.
  Future<({List<_Release>? drafts, ToolResult listed})> _drafts(
    String tag,
  ) async {
    final listed = await tools.run('gh', [
      'api',
      '--paginate',
      '--slurp',
      'repos/$repository/releases',
    ], workingDirectory: workingDirectory);
    return (
      drafts: listed.ok ? _draftsIn(listed.stdout, tag) : null,
      listed: listed,
    );
  }

  static List<_Release>? _draftsIn(String response, String tag) {
    try {
      // --slurp wraps the pages as one array of arrays, so the whole answer
      // decodes as a list of pages — no splicing of page boundaries, which
      // would corrupt on a body that happens to contain the boundary text.
      final decoded = jsonDecode(response);
      if (decoded is! List) return null;
      final drafts = <_Release>[];
      for (final page in decoded) {
        if (page is! List) return null;
        for (final entry in page) {
          // A malformed entry can be the same-tag draft rk is trying to sweep.
          // Ignoring it would turn "could not read" into "none exists" and
          // create another ambiguous draft.
          if (entry is! Map ||
              entry['tag_name'] is! String ||
              entry['draft'] is! bool ||
              entry['prerelease'] is! bool ||
              entry['id'] == null) {
            return null;
          }
          if (entry['tag_name'] == tag && entry['draft'] == true) {
            drafts.add(
              _Release(
                tag: tag,
                isDraft: true,
                isPrerelease: entry['prerelease'] as bool,
                id: '${entry['id']}',
                assets: null,
                assetMetadata: null,
              ),
            );
          }
        }
      }
      return drafts;
    } on Object {
      return null;
    }
  }

  static String? _releaseIdIn(String response) {
    try {
      final decoded = jsonDecode(response);
      final id = decoded is Map ? decoded['id'] : null;
      return id == null ? null : '$id';
    } on Object {
      return null;
    }
  }
}

enum GithubPublishEvent { drafting, uploading, publishing }

class _Release {
  _Release({
    required this.tag,
    required this.isDraft,
    required this.isPrerelease,
    required this.id,
    required this.assets,
    required this.assetMetadata,
    this.title,
    this.body,
    this.titleReadable = false,
    this.bodyReadable = false,
  });

  final String tag;
  final bool isDraft;
  final bool isPrerelease;
  final String id;

  final String? title;
  final String? body;
  final bool titleReadable;
  final bool bodyReadable;

  /// Asset names, or null when rk could not read them.
  final Set<String>? assets;

  /// Server-computed facts for the assets in this exact release-id response.
  final Map<String, _ReleaseAsset>? assetMetadata;
}

class _ReleaseAsset {
  const _ReleaseAsset({
    required this.id,
    required this.state,
    required this.size,
    required this.digest,
  });

  final String? id;
  final String? state;
  final int? size;
  final String? digest;
}

/// One exact staged file and the independent filename GitHub presents.
class GithubReleaseAssetUpload {
  const GithubReleaseAssetUpload({
    required this.publicName,
    required this.stagedPath,
    required this.size,
    required this.sha256,
  });

  final String publicName;
  final String stagedPath;
  final int size;
  final String sha256;
}

/// The immutable GitHub Release identity recorded by a completed stage.
class GithubReleaseExpectation {
  GithubReleaseExpectation({
    required this.tag,
    required this.prerelease,
    required Map<String, String> assetSha256,
  }) : assetSha256 = Map.unmodifiable(assetSha256);

  final String tag;
  final bool prerelease;

  /// Exact public asset name to lowercase or uppercase SHA-256.
  final Map<String, String> assetSha256;
}

/// Public GitHub asset digests exposed only after release inventory checks.
class GithubAssetDigestRead {
  GithubAssetDigestRead._(this.inspection, Map<String, String> digests)
    : digests = Map.unmodifiable(digests);

  final Inspection inspection;
  final Map<String, String> digests;
}

/// The public facts needed to verify a release after its local stage is gone.
class GithubReleaseObservation {
  const GithubReleaseObservation._(this.inspection, this._release);

  const GithubReleaseObservation._failed(Inspection inspection)
    : this._(inspection, null);

  GithubReleaseObservation._exact(_Release release)
    : this._(const Inspection.exact(detail: 'published'), release);

  final Inspection inspection;
  final _Release? _release;
}

bool _isSha256(String value) => RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(value);

/// What asking the forge about one tag produced.
sealed class _Lookup {
  const _Lookup();

  /// Why this is not the release asked for, said after "could not be
  /// read".
  String get why => switch (this) {
    _Unreadable(:final reason) => reason,
    _NotFound() => 'GitHub has no such release',
    _Found() => 'GitHub answered with it',
  };
}

class _NotFound extends _Lookup {
  const _NotFound();
}

class _Found extends _Lookup {
  const _Found(this.release);
  final _Release release;
}

class _Unreadable extends _Lookup {
  const _Unreadable(this.reason);
  final String reason;
}

/// How an act at the forge ended.
///
/// Three outcomes rather than two: an act that succeeded but could not be
/// confirmed is neither. Reporting it as failure sends an operator to fix
/// something that may be finished, and reporting it as success claims knowledge
/// rk does not have.
class PublishOutcome {
  const PublishOutcome._(
    this.url,
    this.problem,
    this.confirmed, {
    this.draftEffect = DraftEffect.none,
    this.transcript,
  });

  const PublishOutcome.published(
    String url, {
    DraftEffect draftEffect = DraftEffect.none,
  }) : this._(url, null, true, draftEffect: draftEffect);

  /// No public release was confirmed. [draftEffect] records the separate
  /// private transaction, which can have changed even though publication did
  /// not happen.
  const PublishOutcome.failed(
    String problem, {
    DraftEffect draftEffect = DraftEffect.none,
    String? transcript,
  }) : this._(
         null,
         problem,
         false,
         draftEffect: draftEffect,
         transcript: transcript,
       );

  /// Something may exist that rk could not read back, so the next run must
  /// inspect rather than assume.
  const PublishOutcome.lostTrack(
    String problem, {
    String? url,
    DraftEffect draftEffect = DraftEffect.none,
    String? transcript,
  }) : this._(
         url,
         problem,
         false,
         draftEffect: draftEffect,
         transcript: transcript,
       );

  final String? url;
  final String? problem;

  /// Whether rk read back what it did.
  final bool confirmed;

  /// What this attempt did to GitHub's private draft surface.
  final DraftEffect draftEffect;

  /// What gh said when gh is what failed — the rest of the account behind
  /// [problem]'s one line.
  final String? transcript;

  bool get ok => confirmed;

  /// A public release may exist that rk could not verify.
  bool get mayHaveActed => !confirmed && url != null;
}

/// The private half of GitHub's draft-first release transaction.
enum DraftEffect {
  /// No private mutation began.
  none,

  /// The current attempt made and observed a private change.
  changed,

  /// A private mutation was attempted and its result could not be determined.
  uncertain,
}
