import '../builds/capability.dart';
import '../engine/changelog.dart';
import '../engine/assets.dart';
import '../engine/diagnostic.dart';
import '../engine/git.dart';
import '../engine/inspect.dart';
import '../engine/publish_target.dart';
import '../engine/receipt.dart';
import '../engine/resolve.dart';
import '../engine/source_tree.dart';
import '../engine/stage.dart';
import '../engine/unit_release.dart';
import '../engine/unit_snapshot.dart';
import '../engine/verdict.dart';
import '../engine/version.dart';
import '../output/output.dart';
import '../targets/target_module.dart';
import 'release_progress.dart';

part 'status_models.dart';
part 'status_render.dart';

/// A read-only snapshot of the configured release targets.
///
/// Status never proves that local work *can* be performed by performing it.
/// It reads public destinations and the exact stage receipt, then reports the
/// facts it has. `rk stage` is the command that does producer work.
class StatusCommand {
  StatusCommand({
    required this.resolution,
    required this.tree,
    required this.git,
    required this.inspector,
    required this.output,
    this.stageFor,
    HostCapabilities? capabilities,
  }) : capabilities = capabilities ?? HostCapabilities.inspect();

  final Resolution resolution;
  final SourceTree tree;

  /// The repository: the commit a stage is built from, and what it says
  /// about the worktree around it.
  final GitState git;
  final Inspector inspector;
  final Output output;
  final HostCapabilities capabilities;

  /// Each unit's stage at this commit; null reads none.
  final Stage Function(ResolvedUnit unit)? stageFor;

  Future<int> run({String? only}) async {
    final units = only == null
        ? resolution.units
        : resolution.units.where((unit) => unit.name == only).toList();

    if (units.isEmpty) {
      output.problem(
        Diagnostic(
          code: 'RK-CLI-003',
          message: 'no unit named "$only"',
          remedy:
              'this repository releases: '
              '${resolution.units.map((unit) => unit.name).join(', ')}',
        ),
      );
      return ExitCodes.usage;
    }

    final snapshot = await collect(
      only: only,
      checking: output.board('Release targets', elapsed: false),
    );
    render(snapshot);
    return ExitCodes.ok;
  }

  /// Read once for the text and JSON reports. Progress uses the same publication
  /// interpretation as the completed snapshot, including release blockers.
  /// [checking] shows each read as it answers, and is gone once they all
  /// have: the report says the rest.
  Future<StatusSnapshot> collect({String? only, Board? checking}) async {
    // Units are shown in the order a repository release takes them,
    // dependencies first. A circle has no order, and refuses the release.
    final ordering = Diagnostics();
    final ordered = resolution.dependencyPlan.units(ordering);
    final units = only == null
        ? ordered
        : ordered.where((u) => u.name == only).toList();
    if (units.isEmpty) throw ArgumentError('No release unit named $only');
    final repositoryProblems = Diagnostics();
    _checkRepositoryState(repositoryProblems, units);

    // Every public read is started before rendering. Future.wait preserves
    // this order even when providers answer in another one.
    final List<StatusUnitSnapshot> snapshots;
    try {
      snapshots = await Future.wait([
        for (final unit in units)
          _gather(unit, checking, group: units.length > 1 ? unit.name : null),
      ]);
    } finally {
      checking?.discard();
    }

    final workRemains = snapshots.any(_workRemains);
    final issues = <StatusIssue>[
      for (final diagnostic in ordering.found)
        if (diagnostic.code == 'RK-DEP-004')
          StatusIssue(diagnostic: diagnostic),
      for (final snapshot in snapshots) ...snapshot.issues,
      if (workRemains)
        for (final diagnostic in repositoryProblems.found)
          StatusIssue(diagnostic: diagnostic),
    ];
    final uniqueIssues = _deduplicate(issues);
    String? nextCommand;
    final unfinished = snapshots.where(_workRemains).toList();
    bool readyToRelease(StatusUnitSnapshot snapshot) =>
        _isLocalOnlyOutput(snapshot) ||
        snapshot.stage?.reusable == true ||
        snapshot.observed.recoversWithoutStage;
    if (uniqueIssues.isEmpty && unfinished.isNotEmpty) {
      // A repository release takes every unit, in dependency order — and is
      // the only one that takes a unit with the sibling it releases after:
      // that unit alone would wait for the sibling to be on pub.dev. Staging
      // it alone works, taking the sibling from this source.
      final verb = unfinished.every(readyToRelease) ? 'release' : 'stage';
      final repositoryWide =
          unfinished.length > 1 ||
          (verb == 'release' &&
              unfinished.single.observed.releasesAfterSibling);
      nextCommand = repositoryWide
          ? 'rk $verb'
          : 'rk $verb ${unfinished.single.unit.name}';
    } else if (uniqueIssues.isNotEmpty &&
        uniqueIssues.every((issue) => issue.diagnostic.code == 'RK-MONO-004')) {
      // In a multi-unit repository where some units are already released (with
      // post-release edits) and other units are clean and unreleased, still
      // point the operator to the ready unreleased unit(s).
      final readyUnits = [
        for (final snapshot in unfinished)
          if (!snapshot.sourceVersionAlreadyReleased && snapshot.issues.isEmpty)
            snapshot,
      ];
      if (readyUnits.length == 1) {
        final target = readyUnits.single;
        final verb = readyToRelease(target) ? 'release' : 'stage';
        if (verb == 'stage' || !target.observed.releasesAfterSibling) {
          nextCommand = 'rk $verb ${target.unit.name}';
        }
      }
    }
    return StatusSnapshot(
      units: snapshots,
      issues: uniqueIssues,
      nextCommand: nextCommand,
    );
  }

  Future<StatusUnitSnapshot> _gather(
    ResolvedUnit unit,
    Board? checking, {
    required String? group,
  }) async {
    final observed = UnitSnapshot.start(
      unit,
      resolution: resolution,
      inspector: inspector,
      repository: git.originUrl,
      hasCommit: git.hasCommit,
      stageFor: stageFor,
    );
    final stageResult = _stageResult(observed);
    final diagnostics = Diagnostics();
    observed.releaseProblems.forEach(diagnostics.report);

    for (final project in unit.projects) {
      Changelog.check(
        changelog: project.changelog,
        manifestDirectory: project.pubspec.directory,
        packageName: project.name,
        version: project.version,
        diagnostics: diagnostics,
      );
    }

    final expectations = observed.targets;
    final artifactProblems = _artifactProductionProblems(observed.release);
    for (final expectation in expectations) {
      checking
          ?.add(expectation.id, expectation.label, group: group)
          .begin(Activities.checking);
    }

    // Each row settles as its own reads answer, in whatever order they do;
    // the report keeps the configured order.
    var targets = await Future.wait([
      for (final expectation in expectations)
        () async {
          final read = await observed.targetReads[expectation.id]!;
          final target = _publicationObservation(
            _observeTarget(
              expectation,
              read.state,
              read.history,
              stageResult.check,
              artifactProblems,
            ),
          );
          if (checking?[expectation.id] case final row?) {
            switch (target.inspection.verdict) {
              case Verdict.exact:
                row.complete('checked', mark: Mark.satisfied);
              case Verdict.absent:
                row.complete('checked', mark: Mark.none);
              case Verdict.conflict:
                row.fail(note: 'differs');
              case Verdict.unknown:
                row.complete(
                  'unread',
                  mark: Mark.none,
                  tone: RuntimeState.attention,
                );
            }
          }
          return target;
        }(),
    ]);
    await observed.settle();
    final releasedSource = _releasedSourceMismatch(targets);

    final states = <String, Inspection>{
      ...observed.states,
      for (final target in targets) target.expectation.id: target.inspection,
    };

    final tagGuardProblems = [
      for (final diagnostic in observed.tagProblems)
        if (!(releasedSource != null && diagnostic.code == 'RK-GIT-005'))
          diagnostic,
    ];
    for (final diagnostic in tagGuardProblems) {
      diagnostics.report(diagnostic);
    }

    // The same answer `rk release` gives: a partial release needs its exact
    // stage unless what it has left can finish from public inputs.
    final partialReleaseWithoutStage = observed.needsLostStage(
      recovering: true,
    );
    if (partialReleaseWithoutStage) {
      targets = [
        for (final target in targets)
          TargetObservation(
            expectation: target.expectation,
            inspection: target.inspection,
            currentVersion: target.currentVersion,
            currentKnown: target.currentKnown,
            currentDetail: target.currentDetail,
            historyProblems: target.historyProblems,
            artifacts: [
              for (final artifact in target.artifacts)
                artifact.status == ArtifactStatus.invalid
                    ? artifact
                    : ArtifactObservation(
                        name: artifact.name,
                        status: ArtifactStatus.invalid,
                        problem:
                            'the exact stage is required to finish the '
                            'partial public release',
                      ),
            ],
          ),
      ];
    }
    final localOutputPending = _localBinaryWorkRemains(
      release: observed.release,
      targets: targets,
      stage: stageResult.check,
    );
    final issues = <StatusIssue>[
      for (final diagnostic in diagnostics.found)
        StatusIssue(
          unit: unit.name,
          target: tagGuardProblems.contains(diagnostic)
              ? targets
                    .where(
                      (target) =>
                          target.expectation.target == PublishTarget.gitTag,
                    )
                    .firstOrNull
                    ?.expectation
                    .id
              : null,
          diagnostic: diagnostic,
        ),
      if (releasedSource != null)
        StatusIssue(
          unit: unit.name,
          diagnostic: inspector.targets
              .moduleFor(releasedSource.target.expectation.target)
              .explain(
                unit,
                releasedSource.target.expectation,
                releasedSource.target.inspection,
              ),
          evidence: {
            'released source': releasedSource.releasedCommit,
            'current source': releasedSource.currentCommit,
            if (releasedSource.changedPaths.isNotEmpty)
              'changed files': releasedSource.changedPaths.length <= 5
                  ? releasedSource.changedPaths.join(', ')
                  : '${releasedSource.changedPaths.take(5).join(', ')} '
                        '…and ${releasedSource.changedPaths.length - 5} more',
          },
        ),
      for (final target in targets)
        for (final diagnostic in target.historyProblems)
          StatusIssue(
            unit: unit.name,
            target: target.expectation.id,
            diagnostic: diagnostic,
          ),
      for (final target in targets)
        if ((target.inspection.verdict == Verdict.conflict ||
                target.inspection.verdict == Verdict.unknown) &&
            !(target.inspection.verdict == Verdict.conflict &&
                target.historyProblems.isNotEmpty))
          _targetIssue(unit, target),
      // As in `rk release`: a lane whose history was read and cannot say
      // its version is an issue; a lane that keeps no history is not.
      for (final target in targets)
        if (!target.currentKnown &&
            observed.histories[target.expectation.id] != null &&
            target.inspection.verdict != Verdict.unknown &&
            target.inspection.verdict != Verdict.conflict)
          _currentVersionIssue(unit, target),
      for (final step in observed.release.requirements)
        if (Inspector.blocks(step, states[step.id]!) &&
            observed.releasedFirstBy(step) == null)
          _prerequisiteIssue(unit, step, states[step.id]!),
      if (stageResult.issue != null &&
          !partialReleaseWithoutStage &&
          (targets.any((target) => !target.inspection.isExact) ||
              localOutputPending))
        stageResult.issue!,
      if (partialReleaseWithoutStage)
        StatusIssue(unit: unit.name, diagnostic: observed.lostStageProblem),
      if (artifactProblems.isNotEmpty &&
          !partialReleaseWithoutStage &&
          stageResult.check?.reusable != true &&
          (targets.any((target) => !target.inspection.isExact) ||
              localOutputPending))
        _hostIssue(unit),
    ];

    return StatusUnitSnapshot(
      observed: observed,
      states: states,
      targets: targets,
      stageState: stageResult.state,
      issues: issues,
      sourceVersionAlreadyReleased: releasedSource != null,
    );
  }

  ({
    TargetObservation target,
    String releasedCommit,
    String currentCommit,
    List<String> changedPaths,
  })?
  _releasedSourceMismatch(Iterable<TargetObservation> targets) {
    final tag = targets
        .where(
          (target) =>
              target.expectation.target == PublishTarget.gitTag &&
              target.inspection.isExact &&
              target.inspection.sourceMismatch != null,
        )
        .firstOrNull;
    if (tag == null) return null;
    final mismatch = tag.inspection.sourceMismatch;
    if (mismatch == null) return null;
    return (
      target: tag,
      releasedCommit: mismatch.releasedCommit,
      currentCommit: mismatch.currentCommit,
      changedPaths: mismatch.changedPaths,
    );
  }

  TargetObservation _publicationObservation(TargetObservation target) {
    final mismatch = target.inspection.sourceMismatch;
    if (target.expectation.target != PublishTarget.gitTag ||
        target.inspection.verdict != Verdict.conflict ||
        mismatch == null) {
      return target;
    }
    // A valid earlier release is published even when this checkout has moved
    // on. Interpret that before emitting progress; keep its source evidence
    // so the completed report can still flag the change.
    return TargetObservation(
      expectation: target.expectation,
      inspection: Inspection(
        Verdict.exact,
        detail: 'released from ${_shortObjectId(mismatch.releasedCommit)}',
        evidence: target.inspection.evidence,
        sourceMismatch: mismatch,
      ),
      currentVersion: target.currentVersion,
      currentKnown: target.currentKnown,
      currentDetail: target.currentDetail,
      historyProblems: target.historyProblems,
      artifacts: target.artifacts,
    );
  }

  /// The stage as status shows it: what it is, and the issue it raises
  /// when it is there and cannot be used.
  _StageResult _stageResult(UnitSnapshot observed) {
    final unit = observed.unit;
    if (observed.stageReadProblem case final problem?) {
      return _StageResult(
        state: observed.stageState,
        issue: StatusIssue(
          unit: unit.name,
          diagnostic: problem,
          evidence: {'Cause': '${observed.stageError}'},
        ),
      );
    }
    final check = observed.stageCheck;
    if (check == null) return _StageResult(state: observed.stageState);
    final message = check.state.problem;
    return _StageResult(
      check: check,
      state: observed.stageState,
      issue: message == null
          ? null
          : StatusIssue(
              unit: unit.name,
              diagnostic: Diagnostic(
                code: 'RK-STAGE-002',
                message: message,
                remedy: check.state == StageState.broken
                    ? 're-run rk stage ${unit.name}. rk keeps '
                          'validated completed lanes when it can and replaces '
                          'only incomplete work'
                    : 'rebuild it explicitly: '
                          'rk stage ${unit.name}',
              ),
              evidence: check.problems,
            ),
    );
  }

  TargetObservation _observeTarget(
    Target expectation,
    Inspection inspection,
    TargetHistory? history,
    StageCheck? stage,
    Map<String, String> artifactProblems,
  ) {
    // A direct read of the candidate coordinate answers whether this release
    // exists. It does not answer whether a newer release exists. For registry,
    // tag, and forge lanes, only the provider's history/listing can answer the
    // separate "what version is this lane at?" question. Homebrew's exact
    // formula read already carries the authenticated current version.
    final currentHistory =
        history ??
        TargetHistory.versioned(inspection: inspection, target: expectation);
    final currentInspection = currentHistory.inspection;
    // A lane read as empty is known to be at no version; any other read
    // that names none could not say.
    final current = currentHistory.version != null
        ? (value: currentHistory.version!.canonical, known: true)
        : (value: null, known: currentInspection.verdict == Verdict.absent);

    // A definitive conflict in the target's public history is also a
    // conflict for this candidate. Keep an unavailable history read separate:
    // the exact candidate inspection remains useful evidence in that case.
    final effectiveInspection = history?.inspection.verdict == Verdict.conflict
        ? history!.inspection
        : inspection;
    return TargetObservation(
      expectation: expectation,
      inspection: effectiveInspection,
      currentVersion: current.value,
      currentKnown: current.known,
      currentDetail: currentInspection.detail,
      historyProblems: currentHistory.problems,
      artifacts: [
        for (final file in [
          ...expectation.files,
        ]..sort((a, b) => (a.name ?? '').compareTo(b.name ?? '')))
          if (file.name case final name?)
            _observeArtifact(file, name, stage, artifactProblems[name]),
      ],
    );
  }

  /// What [stage] holds of [file], which a target publishes as [name].
  ArtifactObservation _observeArtifact(
    Artifact file,
    String name,
    StageCheck? stage,
    String? productionProblem,
  ) {
    if (stage == null || stage.receipt?.complete != true) {
      if (productionProblem != null) {
        return ArtifactObservation(
          name: name,
          status: ArtifactStatus.invalid,
          problem: productionProblem,
        );
      }
      return ArtifactObservation(name: name, status: ArtifactStatus.notStaged);
    }

    if (!stage.reusable) {
      return ArtifactObservation(
        name: name,
        status: ArtifactStatus.invalid,
        problem:
            stage.problems[file.path] ??
            'stage does not validate: ${stage.lines.join('; ')}',
      );
    }
    return ArtifactObservation(name: name, status: ArtifactStatus.staged);
  }

  /// The platforms [unit] ships that this host cannot produce, with why.
  Map<String, String> _blocked(ResolvedUnit unit) => {
    for (final project in unit.projects)
      for (final platform in project.binaryPlatforms)
        if (capabilities.resolve(platform) case final capability
            when !capability.canProduce)
          platform: capability.reason ?? 'this host cannot produce $platform',
  };

  /// Why each of [release]'s files this host would have to make cannot be
  /// made, by public name: the archives of the platforms it cannot build,
  /// and the manifest that waits for every one.
  Map<String, String> _artifactProductionProblems(UnitRelease release) {
    final blocked = _blocked(release.unit);
    if (blocked.isEmpty) return const {};
    final summary = blocked.entries
        .map((entry) => '${entry.key}: ${entry.value}')
        .join('; ');
    return Map.unmodifiable({
      for (final asset in release.assets)
        if (blocked[asset.madeBy.platform] case final reason?)
          asset.name!:
              '${asset.madeBy.platform} cannot be produced here: $reason',
      ReleaseAssets.manifest:
          'cannot be finalized until every release artifact exists: $summary',
    });
  }

  StatusIssue _hostIssue(ResolvedUnit unit) {
    final byReason = <String, List<String>>{};
    for (final project in unit.projects) {
      for (final platform in project.binaryPlatforms) {
        final capability = capabilities.resolve(platform);
        if (capability.canProduce) continue;
        byReason
            .putIfAbsent(
              capability.reason ?? 'it needs a different host',
              () => [],
            )
            .add(platform);
      }
    }
    final facts = byReason.entries
        .map((entry) => '${entry.value.join(', ')} — ${entry.key}')
        .join('\n');
    return StatusIssue(
      unit: unit.name,
      diagnostic: Diagnostic(
        code: 'RK-HOST-001',
        message:
            '${unit.name}: this machine cannot produce every platform '
            'it ships',
        remedy: 'stage this unit on a host that can produce:\n$facts',
      ),
    );
  }

  StatusIssue _targetIssue(ResolvedUnit unit, TargetObservation target) {
    final state = target.inspection;
    final label = target.expectation.label;
    final diagnostic = state.verdict == Verdict.conflict
        ? inspector.targets
              .moduleFor(target.expectation.target)
              .explain(unit, target.expectation, state)
        : Diagnostic(
            code: 'RK-REL-001',
            message: '$label: ${_condition(state)}',
            remedy:
                'restore read access to $label, then run '
                'rk status ${unit.name} again',
          );
    return StatusIssue(
      unit: unit.name,
      target: target.expectation.id,
      diagnostic: diagnostic,
      evidence: state.evidence,
    );
  }

  StatusIssue _currentVersionIssue(
    ResolvedUnit unit,
    TargetObservation target,
  ) => StatusIssue(
    unit: unit.name,
    target: target.expectation.id,
    diagnostic: Diagnostic(
      code: 'RK-REL-001',
      message:
          '${target.expectation.label}: the current public version '
          'could not be established',
      remedy:
          'restore read access to ${target.expectation.label}, then '
          'run rk status ${unit.name} again',
    ),
    evidence: {
      if (target.currentDetail != null)
        'current version': target.currentDetail!,
    },
  );

  StatusIssue _prerequisiteIssue(
    ResolvedUnit unit,
    Step step,
    Inspection state,
  ) {
    return StatusIssue(
      unit: unit.name,
      diagnostic: Diagnostic(
        code: 'RK-REL-001',
        message: '${step.summary}: ${_condition(state)}',
        remedy: state.isAbsent
            ? 'publish it first, then run rk status ${unit.name} again'
            : 'restore read access to the prerequisite, then run '
                  'rk status ${unit.name} again',
      ),
      evidence: state.evidence,
    );
  }

  static String _shortObjectId(String value) =>
      value.length > 7 ? value.substring(0, 7) : value;

  static List<StatusIssue> _deduplicate(Iterable<StatusIssue> issues) {
    final seen = <String>{};
    return [
      for (final issue in issues)
        if (seen.add(issue.deduplicationKey)) issue,
    ];
  }

  /// What stops staging here, shown once work remains: the source must be a
  /// clean commit, and a tag needs that commit on origin.
  void _checkRepositoryState(
    Diagnostics problems,
    Iterable<ResolvedUnit> units,
  ) {
    if (git.stagingProblem() case final problem?) problems.report(problem);
    if (units.any((unit) => unit.publish.contains(PublishTarget.gitTag))) {
      final unpushed = git.unpushedProblem();
      if (unpushed != null) problems.report(unpushed);
    }
  }
}
