import 'dart:convert';
import 'dart:io';

import '../../engine/assets.dart';
import '../../engine/diagnostic.dart';
import '../../engine/process_guard.dart';
import '../../engine/publish_target.dart';
import '../../engine/resolve.dart';
import '../../engine/stage.dart';
import '../../engine/tools.dart';
import '../../engine/unit_release.dart';
import '../../engine/verdict.dart';
import '../github_release/client.dart';
import '../target_module.dart';
import 'client.dart';
import 'formula_stage.dart';

final class HomebrewTargetModule extends TargetModule {
  const HomebrewTargetModule();

  @override
  PublishTarget get target => PublishTarget.homebrew;

  /// The tap's formula, compared with the staged one; without a stage, with
  /// one rendered from the digests GitHub reports for the release. A
  /// formula keeps no history of its own: its read carries its version.
  @override
  Future<TargetRead> read(
    TargetReadContext reads,
    ResolvedUnit unit,
    Target target, {
    Stage? stage,
  }) async =>
      (state: await _inspect(reads, unit, target, stage), history: null);

  Future<Inspection> _inspect(
    TargetReadContext context,
    ResolvedUnit unit,
    Target target,
    Stage? stage,
  ) async {
    final tools = context.tools;
    if (tools == null) {
      return const Inspection.unknown('no tools to read the tap with');
    }
    final repository = context.repository;
    if (repository == null) {
      return const Inspection.unknown('no origin remote to ask');
    }
    final tap = unit.tapFor(repository);
    final project = target.project!;
    final executable = project.executable!;
    final destination = HomebrewTarget(
      tools: tools,
      tap: tap,
      workingDirectory: context.git.root,
    );
    if (stage != null) {
      return destination.inspect(
        formulaPath: 'Formula/${ReleaseAssets.formulaName(executable)}',
        intendedVersion: project.version,
        expectedBytes: stage.readBytes(target.files.single.path)!,
      );
    }

    final publicFormula = await destination.inspect(
      formulaPath: 'Formula/${ReleaseAssets.formulaName(executable)}',
      intendedVersion: project.version,
      expectedBytes: null,
    );
    // A formula already at this version is published: what the tap holds
    // is what its users install.
    if (publicFormula.evidence['version'] == project.version.canonical) {
      return Inspection.exact(
        detail: 'the tap formula is at ${project.version.canonical}',
        evidence: publicFormula.evidence,
      );
    }
    if (!publicFormula.isAbsent) return publicFormula;

    // Without its stage, the formula is rendered from the digests GitHub
    // reports for the published archives.
    final current = await _publishedFormula(context, unit, project: project);
    if (!current.inspection.isExact) {
      if (current.inspection.isAbsent ||
          (publicFormula.evidence['public formula'] == 'absent' &&
              current.inspection.verdict != Verdict.conflict)) {
        // The GitHub release is not public yet (or this is a first formula
        // check without a conflicting release). Ordinary staging will render
        // the formula from the exact archives it is about to publish.
        return publicFormula;
      }
      return current.inspection;
    }
    // Keep the tap base already observed. The publish transaction checks it
    // against the fresh clone before updating it; rendering the replacement
    // does not require reading the same formula again.
    final authority = publicFormula.authority;
    return authority is HomebrewUpdateAuthority
        ? publicFormula.recovering(
            authority: authority.replacingWith(current.bytes!),
          )
        : publicFormula;
  }

  Future<({Inspection inspection, List<int>? bytes})> _publishedFormula(
    TargetReadContext context,
    ResolvedUnit unit, {
    required ResolvedProject project,
  }) async {
    final repository = context.repository!;
    final tag = unit.tag!;
    final executable = project.executable!;
    final archiveNames = {
      for (final platform in project.binaryPlatforms)
        ReleaseAssets.archiveName(
          executable,
          project.version.canonical,
          platform,
        ),
    };
    final read =
        await GithubRelease(
          tools: context.tools!,
          repository: repository,
          workingDirectory: context.git.root,
          observations: context.githubReleases,
        ).readAssetDigests(
          tag: tag,
          expectedAssets: ReleaseAssets.expectedForUnit(unit).toSet(),
          requestedAssets: archiveNames,
          prerelease: unit.version.isPrerelease,
        );
    if (!read.inspection.isExact) {
      return (inspection: read.inspection, bytes: null);
    }
    final assets = <String, PlatformAsset>{};
    for (final platform in project.binaryPlatforms) {
      final name = ReleaseAssets.archiveName(
        executable,
        project.version.canonical,
        platform,
      );
      final sha256 = read.digests[name];
      if (sha256 == null) {
        return (
          inspection: Inspection.unknown(
            'the GitHub Release did not report a digest for $name',
          ),
          bytes: null,
        );
      }
      assets[platform] = PlatformAsset(name: name, sha256: sha256);
    }
    return (
      inspection: read.inspection,
      bytes: utf8.encode(
        HomebrewFormula.renderRelease(
          className: ReleaseAssets.formulaClass(executable),
          version: project.version.canonical,
          repository: repository,
          tag: tag,
          assets: assets,
          executable: executable,
          description: unit.homebrewDescription,
        ),
      ),
    );
  }

  @override
  Diagnostic explain(ResolvedUnit unit, Target target, Inspection state) =>
      Diagnostic(
        code: 'RK-REL-001',
        message:
            '${target.label}: '
            '${state.detail ?? 'the published formula does not match'}',
        remedy:
            'restore the formula to the exact release bytes it is meant '
            'to reference, or advance the source version intentionally; '
            'then run rk status ${unit.name} again',
      );

  @override
  ({Diagnostic diagnostic, String? next}) explainAct(
    ResolvedUnit unit,
    Target target,
    Inspection state,
    TargetActOutcome acted,
  ) => (
    diagnostic: switch (state.verdict) {
      Verdict.unknown => const Diagnostic(
        code: 'RK-BREW-002',
        message: 'the tap was updated and could not be read back',
      ),
      Verdict.conflict => const Diagnostic(
        code: 'RK-BREW-003',
        message: 'the public tap does not hold what rk pushed',
      ),
      Verdict.absent || Verdict.exact => const Diagnostic(
        code: 'RK-BREW-001',
        message: 'the tap formula was not updated',
      ),
    },
    next: null,
  );

  @override
  bool get needsSignIn => true;

  /// With [signIn], confirms a GitHub CLI session and write access to the
  /// Homebrew tap before any permanent target acts.
  @override
  Future<TargetReadiness> ready(
    TargetReadinessContext context,
    ResolvedUnit unit, {
    required bool signIn,
  }) async {
    if (!signIn) return const TargetReadiness();
    ToolResult status;
    try {
      status = await context.tools.run('gh', const [
        'auth',
        'status',
        '--active',
        '--hostname',
        'github.com',
      ], workingDirectory: context.git.root);
    } on ProcessException {
      status = ToolResult(exitCode: -1, stdout: '', stderr: '');
    }
    if (!status.ok) {
      return TargetReadiness.refused(
        Diagnostic(
          code: 'RK-GITHUB-010',
          message: 'the GitHub CLI has no usable session',
          remedy:
              'Run gh auth login from a terminal, then re-run rk release '
              '${unit.name}.',
        ),
      );
    }
    final tap =
        unit.homebrewTap ??
        (context.git.originUrl == null
            ? null
            : unit.tapFor(context.git.originUrl!));
    if (tap != null) {
      ToolResult view;
      try {
        view = await context.tools.run('gh', [
          'repo',
          'view',
          tap,
          '--json',
          'viewerPermission',
        ], workingDirectory: context.git.root);
      } on ProcessException {
        view = ToolResult(exitCode: -1, stdout: '', stderr: '');
      }
      if (!view.ok) {
        return TargetReadiness.refused(
          Diagnostic(
            code: 'RK-BREW-004',
            message: 'the Homebrew tap $tap is not accessible',
            remedy:
                'verify $tap exists on GitHub and your gh account can access '
                'it (or set homebrew.tap in release.toml), then re-run '
                'rk release ${unit.name}.',
          ),
        );
      }
      final trimmed = view.stdout.trim();
      if (trimmed.isNotEmpty) {
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map && decoded['viewerPermission'] is String) {
            final permission = (decoded['viewerPermission'] as String)
                .toUpperCase();
            if (!const {'ADMIN', 'MAINTAIN', 'WRITE'}.contains(permission)) {
              return TargetReadiness.refused(
                Diagnostic(
                  code: 'RK-BREW-004',
                  message:
                      'the signed-in GitHub account cannot push to $tap '
                      '($permission)',
                  remedy:
                      'grant write access to $tap or sign in with an account '
                      'that can push to it (gh auth login), then re-run '
                      'rk release ${unit.name}.',
                ),
              );
            }
          }
        } on FormatException {
          // A non-JSON response does not prove a missing permission; the push
          // remains authoritative.
        }
      }
    }
    return const TargetReadiness(note: 'signed in');
  }

  @override
  Future<TargetActOutcome> publish(
    TargetReleaseContext context,
    ResolvedUnit unit,
    Target target,
    Inspection before,
  ) async {
    final repository = context.repository;
    if (repository == null) {
      return TargetActOutcome(
        ok: false,
        diagnostic: Diagnostic(
          code: 'RK-GIT-003',
          message:
              'homebrew needs an origin remote, and this repository '
              'has none',
          remedy:
              'rk publishes what others can fetch, and reads back what it '
              'published. git remote add origin <url>, then git push -u '
              'origin ${context.git.branch ?? 'main'}',
        ),
      );
    }
    final authority = before.authority;
    if (authority is! HomebrewUpdateAuthority) {
      return const TargetActOutcome(
        ok: false,
        problem:
            'the formula update has no exact public base; re-run so rk '
            'can inspect the tap before updating it',
      );
    }
    final project = target.project!;
    final executable = project.executable!;
    // A recovered payload is authenticated public input; without one, the
    // stage was checked just before this act.
    final formula =
        authority.replacement ??
        context.stage!.readBytes(target.files.single.path)!;
    final Directory scratch;
    try {
      scratch = Directory.systemTemp.createTempSync('rk-tap-');
    } on FileSystemException catch (error) {
      return TargetActOutcome(
        ok: false,
        problem: 'a temporary checkout could not be created: $error',
      );
    }
    ProcessGuard.trackScratch(scratch);
    final TapOutcome outcome;
    try {
      outcome =
          await HomebrewTap(
            tools: context.tools,
            tap: unit.tapFor(repository),
            checkout: '${scratch.path}/tap',
          ).update(
            formulaPath: 'Formula/${ReleaseAssets.formulaName(executable)}',
            contents: utf8.decode(formula),
            message: '$executable ${project.version}',
            authority: authority,
          );
    } finally {
      ProcessGuard.untrackScratch(scratch);
      try {
        scratch.deleteSync(recursive: true);
      } on FileSystemException {
        // Public truth, not scratch cleanup, decides the target.
      }
    }
    return TargetActOutcome(
      ok: outcome.ok,
      problem: outcome.problem,
      mayHaveActed: outcome.mayHaveActed,
      evidence: outcome.ok ? null : outcome.transcript,
    );
  }

  @override
  Future<Produced> prepare(StageRun run, Work work) =>
      prepareFormula(run, work);
}
