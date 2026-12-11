part of 'status.dart';

class StatusSnapshot {
  StatusSnapshot({
    required Iterable<StatusUnitSnapshot> units,
    required Iterable<StatusIssue> issues,
    this.nextCommand,
  }) : units = List.unmodifiable(units),
       issues = List.unmodifiable(issues);
  final List<StatusUnitSnapshot> units;
  final List<StatusIssue> issues;
  final String? nextCommand;
}

class StatusUnitSnapshot {
  StatusUnitSnapshot({
    required this.observed,
    required Map<String, Inspection> states,
    required Iterable<TargetObservation> targets,
    required this.stageState,
    required Iterable<StatusIssue> issues,
    required this.sourceVersionAlreadyReleased,
  }) : states = Map<String, Inspection>.unmodifiable(states),
       targets = List<TargetObservation>.unmodifiable(targets),
       issues = List<StatusIssue>.unmodifiable(issues);

  /// What was read, shared with `rk release`.
  final UnitSnapshot observed;
  ResolvedUnit get unit => observed.unit;
  UnitRelease get release => observed.release;
  StageCheck? get stage => observed.stageCheck;
  final Map<String, Inspection> states;
  final List<TargetObservation> targets;
  final Inspection stageState;
  final List<StatusIssue> issues;
  final bool sourceVersionAlreadyReleased;
}

bool _isLocalOnlyOutput(StatusUnitSnapshot snapshot) =>
    snapshot.targets.isEmpty && snapshot.unit.shipsBinaries;

bool _workRemains(StatusUnitSnapshot snapshot) =>
    snapshot.sourceVersionAlreadyReleased ||
    snapshot.targets.any((target) => !target.inspection.isExact) ||
    _localBinaryWorkRemains(
      release: snapshot.release,
      targets: snapshot.targets,
      stage: snapshot.stage,
    );

/// Whether this release still needs a private binary stage.
///
/// A binary is a selected local output until an exact public target binds all
/// of its archives. Once that happens, losing its stage does not turn a
/// completed release back into unfinished local work. This stays data-driven:
/// the destination's artifact inventory establishes the binding, so status
/// does not need to know which target kind published the bytes.
bool _localBinaryWorkRemains({
  required UnitRelease release,
  required Iterable<TargetObservation> targets,
  required StageCheck? stage,
}) {
  if (!release.unit.shipsBinaries || stage?.reusable == true) return false;
  // A binary unit's release files are its archives.
  final published = targets.any(
    (target) =>
        target.inspection.isExact &&
        release.assets.every(
          (archive) => target.expectation.artifacts.contains(archive.name),
        ),
  );
  return !published;
}

class _StageResult {
  const _StageResult({required this.state, this.check, this.issue});

  final StageCheck? check;
  final Inspection state;
  final StatusIssue? issue;
}

/// What the stage holds of one file a target publishes: the word a row
/// says, its mark, and the state both are drawn in.
enum ArtifactStatus {
  notStaged('not staged', 'Not staged', Mark.none, RuntimeState.neutral),
  staged('staged', 'Staged', Mark.satisfied, RuntimeState.satisfied),
  invalid('invalid', 'Cannot be staged', Mark.blocked, RuntimeState.failure);

  const ArtifactStatus(this.word, this.heading, this.mark, this.state);

  final String word;

  /// What a stage section says when every row agrees on this.
  final String heading;
  final Mark mark;
  final RuntimeState state;
}

/// What the exact stage inspection established about one expected filename.
class ArtifactObservation {
  const ArtifactObservation({
    required this.name,
    required this.status,
    this.problem,
  });

  final String name;
  final ArtifactStatus status;
  final String? problem;
}

/// One public observation, kept in configured order by its caller.
class TargetObservation {
  TargetObservation({
    required this.expectation,
    required this.inspection,
    required this.currentVersion,
    required this.currentKnown,
    this.currentDetail,
    Iterable<Diagnostic> historyProblems = const [],
    required Iterable<ArtifactObservation> artifacts,
  }) : historyProblems = List<Diagnostic>.unmodifiable(historyProblems),
       artifacts = List<ArtifactObservation>.unmodifiable(artifacts);

  final Target expectation;
  final Inspection inspection;

  /// Null with [currentKnown] true means the provider definitively has no
  /// current release. Null with it false means the read could not answer.
  final String? currentVersion;
  final bool currentKnown;
  final String? currentDetail;
  final List<Diagnostic> historyProblems;

  final List<ArtifactObservation> artifacts;

  /// The kind of destination, without the thing it points at.
  String get kindLabel => expectation.kindLabel;

  /// What this row is about, when the section heading has already said what
  /// state it is in — a tag name, a package, a repository. A row that
  /// carried neither state nor identity read as unfinished.
  String get identity => expectation.identity;

  /// What this target has waiting for it here.
  String get stagedSummary => artifacts.length == 1
      ? artifacts.single.name
      : '${artifacts.length} artifacts';

  /// What `targets[]` says of it in `--json`.
  Map<String, Object?> toJson() => {
    'id': expectation.id,
    'kind': expectation.target.wireName,
    'label': expectation.label,
    'coordinate': expectation.coordinate,
    'current_known': currentKnown,
    'current_version': currentVersion,
    'target_version': expectation.targetVersion,
    'verdict': inspection.verdict.name,
    'detail': ?inspection.detail,
    'uses': ?expectation.uses,
    'artifacts': [
      for (final artifact in artifacts)
        {
          'name': artifact.name,
          'status': artifact.status.name,
          'problem': ?artifact.problem,
        },
    ],
  };
}

/// A report issue linked to its unit but independent of rendering.
class StatusIssue {
  StatusIssue({
    required this.diagnostic,
    this.unit,
    this.target,
    Map<String, String> evidence = const {},
  }) : evidence = Map<String, String>.unmodifiable(evidence);

  final String? unit;
  final String? target;
  final Diagnostic diagnostic;
  final Map<String, String> evidence;

  String get deduplicationKey => [
    unit ?? '',
    target ?? '',
    diagnostic.code,
    diagnostic.source?.toString() ?? '',
    diagnostic.message,
    diagnostic.remedy ?? '',
  ].join('\u0000');
}
