part of 'client.dart';

/// Draft-first private publication transaction for [GithubRelease].
extension GithubReleasePublish on GithubRelease {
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

        final createdId = GithubRelease._releaseIdIn(created.stdout);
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
}
