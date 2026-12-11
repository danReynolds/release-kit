part of 'release.dart';

/// Partial multi-unit release reconciliation and human reporting for
/// [ReleaseCommand].
extension _ReleasePartialAndReporting on ReleaseCommand {
  /// When a repository-wide run finds both already-released units whose source
  /// has changed and unreleased units, shows a clear breakdown of what is
  /// released vs. unreleased. In an interactive terminal (without `--yes`),
  /// asks whether to continue with only the unreleased units; otherwise fails
  /// closed with actionable scoped-unit advice.
  Future<List<UnitRun>?> _resolvePartiallyReleased(
    List<UnitRun> runs, {
    required bool explicitUnit,
  }) async {
    if (explicitUnit || runs.length <= 1) return runs;
    final sameSourceReleased = <UnitRun>[];
    final drifted = <UnitRun>[];
    final unreleased = <UnitRun>[];
    for (final run in runs) {
      if (run.read.released) {
        sameSourceReleased.add(run);
      } else if (run.read.releasedFromDifferentSource) {
        drifted.add(run);
      } else {
        unreleased.add(run);
      }
    }
    if (drifted.isEmpty || unreleased.isEmpty) return runs;

    // Drifted units will not publish in this run; verify that every unreleased
    // unit can proceed before presenting the decision.
    _releasing = {
      for (final run in [...sameSourceReleased, ...unreleased])
        for (final project in run.read.unit.projects) project.name,
    };
    for (final run in unreleased) {
      if (!_admit(run.read)) return null;
    }

    final interactive = confirm != null && !assumeYes;
    final driftedByProject = <String, UnitRun>{
      for (final run in drifted)
        for (final project in run.read.unit.projects) project.name: run,
    };

    _showPartialReleaseSummary(
      sameSourceReleased: sameSourceReleased,
      drifted: drifted,
      unreleased: unreleased,
      driftedByProject: driftedByProject,
      interactive: interactive,
    );

    if (interactive) {
      final verb = stageOnly ? 'staging' : 'releasing';
      final series = _series([
        for (final run in unreleased)
          '${run.read.unit.name} ${run.read.unit.version}',
      ]);
      output.blank();
      final answer = await confirm!('Continue $verb only $series? [y/N] ');
      final accepted = const {
        'y',
        'yes',
      }.contains(answer?.trim().toLowerCase());
      if (accepted) {
        _releasing = {
          for (final run in unreleased)
            for (final project in run.read.unit.projects) project.name,
        };
        output.blank();
        return unreleased;
      }
      output.blank();
      final past = stageOnly ? 'staged' : 'released';
      output.say(
        answer == null
            ? 'No confirmation received; nothing was $past.'
            : 'Cancelled; nothing was $past.',
      );
      output.blank();
      _refuseDriftedUnits(drifted, unreleased);
      return null;
    }

    output.blank();
    _refuseDriftedUnits(drifted, unreleased);
    return null;
  }

  void _showPartialReleaseSummary({
    required List<UnitRun> sameSourceReleased,
    required List<UnitRun> drifted,
    required List<UnitRun> unreleased,
    required Map<String, UnitRun> driftedByProject,
    required bool interactive,
  }) {
    final labels = [
      for (final run in [...sameSourceReleased, ...drifted, ...unreleased])
        '${run.read.unit.name} ${run.read.unit.version}',
    ];
    // Output.line counts the 2-space depth-1 indent inside labelWidth.
    final colWidth =
        labels.fold<int>(
          16,
          (width, label) => label.length > width ? label.length : width,
        ) +
        4;

    output.heading(
      interactive ? 'Already released (will be skipped)' : 'Already released',
    );
    for (final run in sameSourceReleased) {
      final unit = run.read.unit;
      output.line(
        '${unit.name} ${unit.version}',
        mark: Mark.satisfied,
        note: 'unchanged since release',
        depth: 1,
        labelWidth: colWidth,
        noteRole: VisualRole.secondary,
      );
    }
    for (final run in drifted) {
      final unit = run.read.unit;
      final mismatch = run.read.releasedSourceMismatch!;
      final shortCommit = _shortSha(mismatch.releasedCommit);
      final paths = mismatch.changedPaths;
      final note = paths.isEmpty
          ? 'released from $shortCommit; current source differs'
          : 'released from $shortCommit; '
                '${paths.length} ${paths.length == 1 ? 'file' : 'files'} changed since';
      output.line(
        '${unit.name} ${unit.version}',
        mark: Mark.warning,
        note: note,
        depth: 1,
        labelWidth: colWidth,
        state: RuntimeState.attention,
        noteRole: VisualRole.secondary,
        noteState: RuntimeState.neutral,
      );
      for (final path in paths.take(5)) {
        output.line(path, depth: 2, role: VisualRole.secondary);
      }
      if (paths.length > 5) {
        output.line(
          '…and ${paths.length - 5} more',
          depth: 2,
          role: VisualRole.secondary,
        );
      }
    }

    output.blank();
    output.heading(
      interactive
          ? 'Not yet released (will ${stageOnly ? 'stage' : 'release'})'
          : 'Not yet released',
    );
    for (final run in unreleased) {
      final unit = run.read.unit;
      output.line(
        '${unit.name} ${unit.version}',
        note: _unreleasedSummary(run.read),
        depth: 1,
        labelWidth: colWidth,
        strong: true,
        noteRole: VisualRole.secondary,
      );
      final driftedDeps = _driftedWorkspaceDependencies(unit, driftedByProject);
      for (final dep in driftedDeps) {
        final depUnit = dep.read.unit;
        final shortCommit = _shortSha(
          dep.read.releasedSourceMismatch!.releasedCommit,
        );
        output.line(
          'depends on workspace ${depUnit.name} (source differs from $shortCommit)',
          mark: Mark.warning,
          depth: 2,
          state: RuntimeState.attention,
        );
      }
    }
  }

  List<UnitRun> _driftedWorkspaceDependencies(
    ResolvedUnit unit,
    Map<String, UnitRun> driftedByProject,
  ) {
    if (driftedByProject.isEmpty) return const [];
    final workspaceProjects = {
      for (final project in resolution.allProjects) project.name: project,
    };
    final visited = <String>{for (final project in unit.projects) project.name};
    final queue = <ResolvedProject>[...unit.projects];
    final found = <UnitRun>[];
    final seenUnits = <String>{};
    while (queue.isNotEmpty) {
      final current = queue.removeAt(0);
      final depNames = [
        ...current.pubspec.dependencies.keys,
        ...current.pubspec.devDependencies.keys,
      ];
      for (final name in depNames) {
        if (!visited.add(name)) continue;
        if (driftedByProject[name] case final driftedRun?) {
          if (seenUnits.add(driftedRun.read.unit.name)) {
            found.add(driftedRun);
          }
        }
        if (workspaceProjects[name] case final sibling?) {
          queue.add(sibling);
        }
      }
    }
    return found;
  }

  void _refuseDriftedUnits(List<UnitRun> drifted, List<UnitRun> unreleased) {
    final verb = stageOnly ? 'stage' : 'release';
    final scopedHint = unreleased.length == 1
        ? 'Or run rk $verb ${unreleased.single.read.unit.name} to $verb only '
              'the unreleased unit.'
        : 'Or run rk $verb <unit> for each unreleased unit '
              '(${unreleased.map((run) => run.read.unit.name).join(', ')}).';
    for (final run in drifted) {
      final tagStep = run.read.release.tag!;
      final state = run.read.states[tagStep.id]!;
      final base = inspector.targets
          .moduleFor(tagStep.target)
          .explain(run.read.unit, tagStep, state);
      output.problem(
        Diagnostic(
          code: base.code,
          message: base.message,
          source: base.source,
          remedy: base.remedy == null
              ? scopedHint
              : '${base.remedy}\n$scopedHint',
          evidence: base.evidence,
        ),
        unit: run.read.unit.name,
      );
    }
    output.halt(Stop.unfixable);
    if (unreleased.length == 1 &&
        !unreleased.single.read.releasesAfterSibling) {
      output.next('rk $verb ${unreleased.single.read.unit.name}');
    }
  }

  /// Says once what this run stages or releases, and from which commit.
  void _sayRun(List<ResolvedUnit> selected) {
    final publishes = selected.any(
      (unit) =>
          unit.publish.isNotEmpty ||
          unit.projects.any((project) => project.publish.isNotEmpty),
    );
    output.heading(
      '${!stageOnly && publishes ? 'Releasing' : 'Staging'} '
      '${_series([for (final unit in selected) '${unit.name} ${unit.version}'])}',
    );
    output.line(
      [
        tree.description.split('/').last,
        '${git.branch ?? 'detached'}@${git.shortHead}',
      ].join(' · '),
      role: VisualRole.secondary,
    );
    output.blank();
  }

  /// Says, once for the run, what every unit's stage holds: the names its
  /// release would claim first, where local archives are, and whether each
  /// stage was built now or was already there.
  void _sayStaged(List<UnitRun> staged) {
    _sayStageClaims(
      [for (final run in staged) ...run.read.claims],
      [
        for (final run in staged)
          if (run.read.targets.isNotEmpty)
            if (run.identity case final signing? when signing.first) signing,
      ],
    );
    for (final run in staged) {
      final UnitSnapshot(:unit, :targets, :stage) = run.read;
      if (targets.isNotEmpty) continue;
      if (unit.binaryProject case final project?) {
        final archives =
            '${stage!.relativePath}/'
            '${ReleaseAssets.producerRoot(project)}/archives';
        output.blank();
        output.line(
          'Archives',
          note: staged.length == 1
              ? archives
              : '${unit.name} ${unit.version} · $archives',
          role: VisualRole.secondary,
          noteRole: VisualRole.secondary,
        );
      }
    }
    String names(Iterable<UnitRun> runs) => _series([
      for (final run in runs) '${run.read.unit.name} ${run.read.unit.version}',
    ]);
    final built = staged.where((run) => !run.read.stageReusable).toList();
    final reused = staged.where((run) => run.read.stageReusable).toList();
    output.blank();
    output.line(
      '${[if (built.isNotEmpty) '${names(built)} staged successfully', if (reused.isNotEmpty) '${names(reused)} ${reused.length == 1 ? 'is' : 'are'} already staged and verified'].join('; ')}.',
      mark: Mark.done,
      strong: true,
    );
  }

  /// Says, once for the run, the command that publishes what [staged]
  /// holds: the unit's own `rk release`, unless several units were staged or
  /// the unit releases after a sibling — then the repository's, which
  /// publishes them in order.
  void _sayReadyToPublish(List<UnitSnapshot> staged) {
    final command = staged.length == 1 && !staged.single.releasesAfterSibling
        ? 'rk release ${staged.single.unit.name}'
        : 'rk release';
    // Only the tag a release pushes needs a commit origin can fetch. Until
    // origin has it, the release would refuse (RK-GIT-003), so that comes
    // first, and nothing is offered that would refuse.
    final unpushed =
        staged.any((read) => read.unit.publish.contains(PublishTarget.gitTag))
        ? git.unpushedProblem()
        : null;
    output.blank();
    if (unpushed != null) {
      output.warning(unpushed, depth: 1);
      output.line(
        'Ready to publish once origin has this commit: $command',
        depth: 1,
        role: VisualRole.operatorAction,
      );
      return;
    }
    output.report.next(command);
    output.line(
      'Ready to publish: $command',
      depth: 1,
      role: VisualRole.operatorAction,
    );
  }

  /// Shows irreversible first-claim facts beside the completed private
  /// stages: every unit's, under one heading.
  void _sayStageClaims(
    List<TargetClaim> claims,
    List<MacIdentity> firstSignings,
  ) {
    if (claims.isEmpty && firstSignings.isEmpty) return;
    output.blank();
    // Tense matters: at staging nothing public has happened yet, so saying
    // these *are* permanent would be false a moment before it is true.
    output.line(
      'First release · permanent once published',
      depth: 1,
      state: RuntimeState.attention,
      strong: true,
    );
    for (final claim in claims) {
      output.line(
        '${claim.registrar} package',
        note: claim.name,
        depth: 2,
        labelWidth: 26,
        noteRole: VisualRole.secondary,
      );
    }
    for (final firstSigning in firstSignings) {
      output.line(
        'macOS code identifier',
        note: firstSigning.codeId,
        depth: 2,
        labelWidth: 26,
        noteRole: VisualRole.secondary,
      );
      output.line(
        'Apple team',
        note: _shortCertificate(firstSigning.certificate),
        depth: 2,
        labelWidth: 26,
        noteRole: VisualRole.secondary,
      );
    }
  }
}

String _unreleasedSummary(UnitSnapshot read) {
  if (read.targets.isEmpty) return 'local binaries';
  final remaining = read.remaining;
  final labels = <String>[];
  for (final target in remaining) {
    if (!labels.contains(target.kindLabel)) labels.add(target.kindLabel);
  }
  if (remaining.length < read.targets.length) {
    return 'remaining: ${labels.join(', ')}';
  }
  return labels.join(', ');
}

String _shortSha(String sha) => sha.length > 7 ? sha.substring(0, 7) : sha;

/// Every Developer ID certificate begins the same way; what varies is the
/// team it names.
String _shortCertificate(String certificate) =>
    certificate.replaceFirst('Developer ID Application: ', '');

/// "a", "a and b", "a, b and c": several names in one sentence.
String _series(List<String> names) => names.length <= 2
    ? names.join(' and ')
    : '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
