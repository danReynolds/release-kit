part of 'status.dart';

extension StatusCommandRender on StatusCommand {
  void render(StatusSnapshot snapshot) {
    final snapshots = snapshot.units;
    final uniqueIssues = snapshot.issues;
    output.repository(
      tree.description.split('/').last,
      git: git,
      uncommitted: git.uncommitted.length,
      source: true,
    );
    if (!git.hasCommit) {
      output.line(
        'Source',
        note: 'no commit yet · commit to stage or release',
        depth: 1,
        labelWidth: 18,
        noteState: RuntimeState.attention,
      );
    }

    for (final snapshot in snapshots) {
      _renderUnit(snapshot);
    }

    for (final unit in snapshots) {
      // What the stage found, such as Pub's validation warnings, is what
      // `rk release` will list before it asks: said here first.
      if (_workRemains(unit) && unit.stage?.reusable == true) {
        deferStageWarnings(output, unit.release, unit.stage!.receipt!);
      }
    }
    output.flushWarnings();
    if (uniqueIssues.isNotEmpty) _renderIssues(uniqueIssues);

    if (uniqueIssues.isNotEmpty) {
      final count = uniqueIssues.length;
      output.blank();
      output.line(
        '$count ${count == 1 ? 'issue prevents' : 'issues prevent'} release',
        mark: Mark.blocked,
        state: RuntimeState.failure,
      );
    }

    if (snapshot.nextCommand case final command?) {
      output.blank();
      output.next(command);
    }
  }

  void _renderUnit(StatusUnitSnapshot snapshot) {
    final currentVersions = {
      for (final target in snapshot.targets) target.currentVersion,
    };
    final allCurrentsKnown =
        snapshot.targets.isNotEmpty &&
        snapshot.targets.every((target) => target.currentKnown);
    final agreedCurrent = allCurrentsKnown && currentVersions.length == 1
        ? currentVersions.single
        : null;
    final version = snapshot.unit.version.canonical;

    // The unit line carries movement and nothing else. Whether that version
    // is out there is the publication section's verdict, one line down —
    // naming a place and then the state of that place made two headers
    // argue about one fact.
    final movement = snapshot.sourceVersionAlreadyReleased
        ? '$version · version already released; current source differs'
        : agreedCurrent != null && agreedCurrent != version
        ? _versionMovement(agreedCurrent, version)
        : version;
    final resolvedTag = snapshot.unit.tag;
    final displayedTag = resolvedTag == null || resolvedTag == 'v$version'
        ? null
        : resolvedTag;
    output.unit(
      snapshot.unit.name,
      version: version,
      tag: resolvedTag,
      display: displayedTag == null ? movement : '$movement · $displayedTag',
    );
    final first = {
      for (final step in snapshot.release.requirements)
        if (snapshot.observed.releasedFirstBy(step) case final project?)
          '${project.unitName} ${project.version}',
    };
    if (first.isNotEmpty) {
      output.blank();
      output.line(
        'Releases after',
        note: first.join(', '),
        depth: 1,
        role: VisualRole.secondary,
      );
    }
    for (final step in snapshot.release.steps) {
      // Public targets are recorded once, in targets[], where the settled
      // observation lives; recording them under steps[] too made two
      // spellings of the same fact and left a caller guessing which one is
      // canonical.
      if (step is Target) continue;
      _record(step, snapshot.states[step.id]!);
    }
    for (final target in snapshot.targets) {
      output.report.target(snapshot.unit.name, target.toJson());
    }

    _renderPublication(snapshot);
    _renderStage(snapshot);
  }

  /// Where each target stands publicly.
  ///
  /// The state is the heading, because the words already say which world
  /// they describe: published is public, staged is here. A row then only
  /// has to identify the thing it is about, and only carries a mark when it
  /// disagrees with the others.
  void _renderPublication(StatusUnitSnapshot snapshot) {
    if (snapshot.targets.isEmpty) return;
    final currents = {for (final t in snapshot.targets) t.currentVersion};
    final headerStatedMovement =
        snapshot.targets.every((t) => t.currentKnown) && currents.length == 1;
    final verdicts = snapshot.targets.map((t) => t.inspection.verdict).toSet();
    final agreed = verdicts.length == 1 ? verdicts.single : null;
    final linkedTargets = {
      for (final issue in snapshot.issues)
        if (issue.target != null) issue.target,
    };

    output.blank();
    output.line(
      switch (agreed) {
        Verdict.exact => 'Published',
        Verdict.absent => 'Not published',
        Verdict.conflict => 'Does not match',
        Verdict.unknown => 'Could not be read',
        null => 'Public targets',
      },
      depth: 1,
      state: RuntimeState.agreed(verdicts.map(RuntimeState.of)),
      strong: true,
    );

    for (final target in snapshot.targets) {
      final state = target.inspection;
      final linked = linkedTargets.contains(target.expectation.id);
      final visualState = linked
          ? RuntimeState.failure
          : RuntimeState.of(state.verdict);
      final speaks =
          state.verdict == Verdict.conflict ||
          state.verdict == Verdict.unknown ||
          state.evidence['comparison'] == 'unavailable' ||
          (snapshot.sourceVersionAlreadyReleased &&
              target.expectation.target == PublishTarget.gitTag);
      output.line(
        target.kindLabel,
        mark: linked
            ? Mark.blocked
            : agreed != null
            ? Mark.none
            : Mark.of(state.verdict),
        note: [
          target.identity,
          if (!headerStatedMovement &&
              target.currentKnown &&
              target.currentVersion != null &&
              target.currentVersion != target.expectation.targetVersion)
            _versionMovement(
              target.currentVersion!,
              target.expectation.targetVersion,
            ),
          if (agreed == null || speaks || linked)
            state.verdict == Verdict.unknown
                ? 'could not be read'
                : _condition(state),
        ].join(' · '),
        depth: 2,
        labelWidth: 30,
        state: visualState,
        noteRole: VisualRole.secondary,
        noteState: speaks ? visualState : RuntimeState.neutral,
      );
    }
  }

  /// What this repository has ready to publish.
  ///
  /// Public-target rows disappear once their destinations are exact. Binary
  /// stays visible as a selected local output until its exact stage exists.
  void _renderStage(StatusUnitSnapshot snapshot) {
    if (snapshot.sourceVersionAlreadyReleased) return;
    final staged = snapshot.stage?.reusable == true;
    final localProject =
        (staged &&
                snapshot.targets.isEmpty &&
                snapshot.unit.binaryProject != null) ||
            _localBinaryWorkRemains(
              release: snapshot.release,
              targets: snapshot.targets,
              stage: snapshot.stage,
            )
        ? snapshot.unit.binaryProject
        : null;
    final localBlocked = localProject != null && !staged
        ? _blocked(snapshot.unit)
        : const <String, String>{};
    final localStatus = localProject == null
        ? null
        : staged
        ? ArtifactStatus.staged
        : localBlocked.isEmpty
        ? ArtifactStatus.notStaged
        : ArtifactStatus.invalid;
    final rows = <(TargetObservation, String, ArtifactStatus)>[
      for (final target in snapshot.targets)
        if (!target.inspection.isExact)
          if (target.expectation.target == PublishTarget.pubDev)
            (
              target,
              '${target.identity} package archive',
              staged ? ArtifactStatus.staged : ArtifactStatus.notStaged,
            )
          else if (target.artifacts.isNotEmpty)
            (
              target,
              target.stagedSummary,
              target.artifacts
                  .map((artifact) => artifact.status)
                  .reduce((a, b) => a == b ? a : ArtifactStatus.invalid),
            ),
    ];
    if (rows.isEmpty && localStatus == null) return;

    final statuses = {
      if (localStatus != null) localStatus,
      for (final row in rows) row.$3,
    };
    final agreed = statuses.length == 1 ? statuses.single : null;

    output.blank();
    output.line(
      agreed?.heading ?? 'Stage',
      depth: 1,
      state: RuntimeState.agreed(statuses.map((status) => status.state)),
      strong: true,
    );

    if (localStatus != null) {
      output.line(
        'Local binaries',
        mark: agreed != null ? Mark.none : localStatus.mark,
        note: agreed != null ? null : localStatus.word,
        depth: 2,
        state: localStatus.state,
        noteRole: VisualRole.secondary,
        noteState: localStatus.state,
      );
      // Each archive, in the order of the platforms it is for.
      for (final archive in snapshot.release.assets) {
        final problem = localBlocked[archive.madeBy.platform];
        final state = staged
            ? ArtifactStatus.staged
            : problem == null
            ? ArtifactStatus.notStaged
            : ArtifactStatus.invalid;
        output.line(
          archive.name!,
          mark: state.mark,
          note: staged ? 'staged' : problem,
          depth: 3,
          labelWidth: 44,
          role: VisualRole.secondary,
          state: state.state,
          noteRole: VisualRole.secondary,
          noteState: state.state,
        );
      }
      // Where they are, once they are: a directory this repository holds.
      if (staged && snapshot.observed.stage != null) {
        output.line(
          'in ${snapshot.observed.stage!.relativePath}/'
          '${ReleaseAssets.producerRoot(localProject!)}/archives',
          depth: 3,
          role: VisualRole.secondary,
        );
      }
    }

    for (final (target, summary, status) in rows) {
      final invalid = target.artifacts
          .where((a) => a.status == ArtifactStatus.invalid)
          .toList();
      output.line(
        target.kindLabel,
        mark: agreed != null ? Mark.none : status.mark,
        // The word survives whatever the heading says: the plan requires
        // that marks and colour are never the only signal.
        note: agreed != null ? summary : '$summary · ${status.word}',
        depth: 2,
        labelWidth: 30,
        state: status.state,
        noteRole: VisualRole.secondary,
        noteState: status.state,
      );
      // A broken artifact is named, always: which one and why are the only
      // questions it raises, and a count answers neither.
      for (final artifact in invalid) {
        output.line(
          artifact.name,
          mark: Mark.blocked,
          note: artifact.problem,
          depth: 3,
          labelWidth: 36,
          state: RuntimeState.failure,
          noteState: RuntimeState.failure,
        );
      }
    }
  }

  void _renderIssues(List<StatusIssue> issues) {
    output.blank();
    output.heading('Issues');
    final severalUnits = resolution.units.length > 1;
    for (final issue in issues) {
      output.report.problem(
        issue.diagnostic,
        unit: issue.unit,
        target: issue.target,
      );
      final diagnostic = issue.diagnostic;
      final where = diagnostic.source == null ? '' : '${diagnostic.source}  ';
      final unit = severalUnits && issue.unit != null ? '${issue.unit} · ' : '';
      output.line(
        '$unit$where${diagnostic.message}',
        mark: Mark.blocked,
        depth: 1,
        state: RuntimeState.failure,
      );
      for (final entry in issue.evidence.entries) {
        output.line(
          '${entry.key}: ${entry.value}',
          depth: 2,
          role: VisualRole.secondary,
        );
      }
      output.say(
        'Fix: ${diagnostic.remedy ?? 'correct this condition, then run rk status again'}',
        depth: 2,
      );
    }
  }

  void _record(Step step, Inspection state) {
    output.report.step(
      step,
      verdict: state.verdict,
      detail: state.detail,
      evidence: state.evidence,
    );
  }
}

String _condition(Inspection state) => switch (state.verdict) {
  Verdict.exact => state.detail ?? 'published exactly',
  Verdict.absent when state.evidence.containsKey('version') =>
    'needs update${_detailSuffix(state.detail)}',
  Verdict.absent => 'not published${_detailSuffix(state.detail)}',
  Verdict.conflict => 'does not match${_detailSuffix(state.detail)}',
  Verdict.unknown => 'could not be read${_detailSuffix(state.detail)}',
};

String _detailSuffix(String? detail) =>
    detail == null || detail.isEmpty ? '' : ': $detail';

/// [current] becoming [target]. › is for becoming, everywhere inline: the
/// gutter's → is reserved for "your next move".
String _versionMovement(String current, String target) {
  final parsedCurrent = Version.tryParse(current);
  final parsedTarget = Version.tryParse(target);
  if (parsedCurrent != null &&
      parsedTarget != null &&
      parsedCurrent > parsedTarget) {
    return '$target · behind $current';
  }
  return '$current › $target';
}
