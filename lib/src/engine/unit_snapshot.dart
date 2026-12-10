import '../targets/target_module.dart';
import 'diagnostic.dart';
import 'inspect.dart';
import 'publish_target.dart';
import 'receipt.dart';
import 'resolve.dart';
import 'stage.dart';
import 'unit_release.dart';
import 'verdict.dart';

/// One unit's public and private state, read once.
///
/// `rk status` shows it and `rk release` decides from it, so the two answer
/// every question about a unit the same way: what each destination holds,
/// what the stage holds, whether a partial release needs the exact stage it
/// no longer has, and which prerequisites this repository publishes first.
final class UnitSnapshot {
  UnitSnapshot._({
    required this.release,
    required Iterable<Diagnostic> releaseProblems,
    required this.inspector,
    required this.stage,
    required this.stageCheck,
    required this.stageError,
  }) : releaseProblems = List.unmodifiable(releaseProblems);

  /// Starts every read [unit] needs — each step's destination, each lane's
  /// history — and returns at once, so a caller can start every unit's reads
  /// before awaiting any. [stageFor] is asked only of a source with a commit
  /// ([hasCommit]): a stage is named by its commit. [repository] is the
  /// `owner/name` the targets are published under.
  factory UnitSnapshot.start(
    ResolvedUnit unit, {
    required Resolution resolution,
    required Inspector inspector,
    required String? repository,
    required bool hasCommit,
    Stage Function(ResolvedUnit unit)? stageFor,
  }) {
    final releaseProblems = Diagnostics();
    final release = UnitRelease.derive(
      unit,
      resolution,
      repository: repository,
      problems: releaseProblems,
    );
    Stage? stage;
    StageCheck? check;
    Object? error;
    if (hasCommit && stageFor != null) {
      try {
        stage = stageFor(unit);
        check = stage.check(release);
      } on Object catch (caught) {
        error = caught;
      }
    }
    final snapshot = UnitSnapshot._(
      release: release,
      releaseProblems: releaseProblems.found,
      inspector: inspector,
      stage: stage,
      stageCheck: check,
      stageError: error,
    );
    snapshot.targetReads = {
      for (final target in release.targets)
        target.id: snapshot._readTarget(target),
    };
    snapshot.reads = {
      for (final step in release.steps)
        step.id: switch (step) {
          Target() => snapshot.targetReads[step.id]!.then((read) => read.state),
          _ => snapshot._read(step),
        },
    };
    return snapshot;
  }

  final UnitRelease release;
  ResolvedUnit get unit => release.unit;

  /// What deriving [release] refused: a dependency rk cannot order or read.
  final List<Diagnostic> releaseProblems;

  /// The public targets, in release order.
  List<Target> get targets => release.targets;
  final Inspector inspector;
  late final _context = inspector.targetReads.forSnapshot();

  /// This commit's stage; null without a commit, or when it could not be
  /// read ([stageError]).
  final Stage? stage;
  final StageCheck? stageCheck;
  final Object? stageError;

  /// Each step's read as it arrives, by step id.
  late final Map<String, Future<Inspection>> reads;

  /// Each public target's read as it arrives, with its lane's history, by
  /// step id.
  late final Map<String, Future<TargetRead>> targetReads;

  /// What every step's read found, by step id. Set by [settle].
  late final Map<String, Inspection> states;
  late final Map<String, TargetHistory?> histories;

  /// The names this release would claim for the first time.
  late final List<TargetClaim> claims;

  /// What the lanes' histories refuse, and what the tag guards do.
  late final List<Diagnostic> historyProblems;
  late final List<Diagnostic> tagProblems;

  /// Waits for every read, then records what they found.
  Future<void> settle() async {
    final steps = release.steps.toList();
    final read = await Future.wait([for (final step in steps) reads[step.id]!]);
    states = Map.unmodifiable({
      for (final (index, step) in steps.indexed) step.id: read[index],
    });
    final latest = [
      for (final read in await Future.wait([
        for (final target in targets) targetReads[target.id]!,
      ]))
        read.history,
    ];
    histories = Map.unmodifiable({
      for (final (index, target) in targets.indexed) target.id: latest[index],
    });
    final problems = Diagnostics();
    final history = Inspector.historyFindings([
      for (final (index, target) in targets.indexed) (target, latest[index]),
    ], problems);
    claims = history.claims;
    historyProblems = List.unmodifiable(problems.found);
    tagProblems = List.unmodifiable(inspector.tagGuards(unit, release, states));
  }

  Future<Inspection> _read(Step step) async {
    if (step.kind == StepKind.completeStage) return stageState;
    if (step.phase == StepPhase.stage) {
      return stageReusable
          ? const Inspection.exact(detail: 'validated in the release stage')
          : const Inspection.unknown('local work, decided when it runs');
    }
    try {
      return await inspector.inspect(step, unit);
    } on Object catch (error) {
      return Inspection.unknown('the target read failed: $error');
    }
  }

  /// [target]'s read, against the stage when it is complete. One that
  /// throws is unknown, never absent.
  Future<TargetRead> _readTarget(Target target) async {
    try {
      return await inspector.read(
        target,
        unit,
        stage: stageReusable ? stage : null,
        reads: _context,
      );
    } on Object catch (error) {
      return (
        state: Inspection.unknown('the target read failed: $error'),
        history: null,
      );
    }
  }

  /// What the stage holds, as the complete-stage step reads it.
  Inspection get stageState {
    if (stageError case final error?) {
      return Inspection.unknown('the release stage could not be read: $error');
    }
    return stageCheck?.asInspection ??
        const Inspection.absent(detail: 'not staged');
  }

  /// Why this unit's stage could not be read at all, when it could not.
  Diagnostic? get stageReadProblem => stageError == null
      ? null
      : Diagnostic(
          code: 'RK-STAGE-002',
          message: 'the release stage could not be inspected',
          remedy:
              'fix the recorded stage read error, then rebuild it with '
              'rk stage ${unit.name}',
          evidence: '$stageError',
        );

  bool get stageReusable => stageCheck?.reusable == true;

  /// Every public target is already where this release puts it.
  bool get released =>
      targets.isNotEmpty &&
      targets.every((target) => states[target.id]!.isExact);

  /// The source mismatch on this unit's tag when the version is already fully
  /// released from an earlier commit whose unit files have since changed.
  ///
  /// Returns null when any non-tag target is not yet exact (an unfinished
  /// release), when history or tag guards refuse the unit, or when the tag
  /// conflict is anything other than a valid earlier release.
  SourceBindingMismatch? get releasedSourceMismatch {
    if (targets.isEmpty ||
        stageReadProblem != null ||
        historyProblems.isNotEmpty ||
        tagProblems.isNotEmpty) {
      return null;
    }
    final tagStep = release.tag;
    if (tagStep == null) return null;
    final tagState = states[tagStep.id];
    final mismatch = tagState?.sourceMismatch;
    if (tagState == null ||
        tagState.verdict != Verdict.conflict ||
        mismatch == null) {
      return null;
    }
    final othersExact = targets.every(
      (target) => target == tagStep || states[target.id]!.isExact,
    );
    return othersExact ? mismatch : null;
  }

  /// Whether this unit's declared version is already completely released from
  /// an earlier commit whose source under this unit has since changed.
  bool get releasedFromDifferentSource => releasedSourceMismatch != null;

  /// The public targets this release still publishes.
  List<Target> get remaining => [
    for (final target in targets)
      if (!states[target.id]!.isExact) target,
  ];

  /// Whether an earlier commit released this version. It is public from
  /// that commit's stage, not from one this commit could have lost: what
  /// remains of it is finished there (RK-GIT-009).
  bool get releasedElsewhere =>
      targets.any((target) => states[target.id]!.releasedFrom != null);

  /// Whether public bytes already bind this unit's stage, and it is gone:
  /// built assets partly published on a GitHub release, in a formula, or in
  /// a pushed tag's manifest.
  ///
  /// Only built release assets bind a stage: on a GitHub release, in a
  /// Homebrew formula that names their hashes, and in the release manifest a
  /// tag annotation records. A unit without them stages the same manifest
  /// again from its commit, and a published package binds nothing.
  bool get partialStageLoss =>
      !stageReusable &&
      !releasedElsewhere &&
      unit.buildsReleaseAssets &&
      targets.any(
        (target) =>
            target.target != PublishTarget.pubDev && states[target.id]!.isExact,
      );

  /// Whether every target a unit has left can finish from authenticated
  /// public inputs without its stage, as a moving channel may. One versioned
  /// publication that still needs bytes keeps the stage recovery-critical.
  bool get recoversWithoutStage =>
      !stageReusable &&
      remaining.isNotEmpty &&
      remaining.every((target) {
        final state = states[target.id]!;
        return state.isAbsent && state.recoversWithoutStage;
      });

  /// Whether a partial release needs the exact stage it no longer has, when
  /// [recovering] says whether recovery from public inputs is on offer.
  /// Unread destinations cannot authorize rebuilding it.
  bool needsLostStage({required bool recovering}) =>
      partialStageLoss &&
      !(recovering && recoversWithoutStage) &&
      targets.any((target) {
        final state = states[target.id]!;
        return state.isAbsent || state.verdict == Verdict.unknown;
      });

  /// Why a partial release cannot finish here: see [needsLostStage].
  Diagnostic get lostStageProblem => Diagnostic(
    code: 'RK-STAGE-005',
    message: unit.shipsBinaries
        ? 'the partial binary release needs its exact stage'
        : 'the partial release needs its exact stage',
    remedy:
        'restore ${stage?.path ?? '.rk/work/stages/<stage-id>'} '
        'from the machine that staged this release. '
        '${unit.shipsBinaries ? 'Signed or notarized bytes' : 'Recorded archive bytes'} '
        'cannot be recreated byte-for-byte after a public target has bound '
        'them.',
  );

  /// Whether this unit needs a package another unit of this repository has
  /// yet to put on pub.dev: only a repository release, which publishes that
  /// unit first, can release it.
  bool get releasesAfterSibling => release.requirements.any(
    (requirement) => releasedFirstBy(requirement) != null,
  );

  /// The project in this repository that publishes the package [step] needs,
  /// when it is not on pub.dev yet: a repository release publishes it first,
  /// so it orders this release rather than blocking it.
  ResolvedProject? releasedFirstBy(Step step) =>
      step is Requirement && states[step.id]!.isAbsent ? step.provider : null;
}
