part of 'client.dart';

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
