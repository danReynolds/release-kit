import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

import '../transforms/digest.dart';
import '../engine/resolve.dart';
import '../engine/source_tree.dart';
import '../engine/tools.dart';
import 'capability.dart';

/// Use Pub's production dependency graph, like Dart's build command. A hook in
/// a dev dependency or unrelated workspace member must not change this build.
bool hasDartBuildHooks(String directory, String repositoryRoot) {
  final config = dartBuildFile(
    directory,
    repositoryRoot,
    '.dart_tool/package_config.json',
  );
  if (config == null) return false;
  final graphFile = File.fromUri(config.uri.resolve('package_graph.json'));
  if (!graphFile.existsSync()) return false;
  try {
    final packages =
        (jsonDecode(config.readAsStringSync()) as Map)['packages'] as List;
    final roots = {
      for (final package in packages)
        package['name'] as String: Directory.fromUri(
          config.uri.resolve(package['rootUri'] as String),
        ).uri,
    };
    final graph = jsonDecode(graphFile.readAsStringSync()) as Map;
    final dependencies = {
      for (final package in graph['packages'] as List)
        package['name'] as String: (package['dependencies'] as List)
            .cast<String>(),
    };
    final pubspec = dartBuildFile(directory, repositoryRoot, 'pubspec.yaml');
    if (pubspec == null) return false;
    final name =
        (loadYaml(pubspec.readAsStringSync()) as Map)['name'] as String?;
    if (name == null) return false;
    final pending = [name];
    final visited = <String>{};
    while (pending.isNotEmpty) {
      final package = pending.removeLast();
      if (!visited.add(package)) continue;
      final root = roots[package];
      if (root != null &&
          File.fromUri(root.resolve('hook/build.dart')).existsSync()) {
        return true;
      }
      pending.addAll(dependencies[package] ?? const []);
    }
    return false;
  } on Object {
    return false;
  }
}

/// Cheap, zero-side-effect check for whether [project] uses Dart native build
/// hooks — used during preflight before any private staging work begins.
///
/// Checks the project's own `hook/build.dart`, transitive workspace/path
/// sibling `hook/build.dart` files in [tree] / [resolution], and (when present
/// on disk) the workspace's resolved `.dart_tool/package_config.json`.
bool projectUsesDartBuildHooks(
  ResolvedProject project,
  SourceTree tree, {
  Resolution? resolution,
  String? workspaceRoot,
}) {
  if (tree.exists(project.fileAt('hook/build.dart'))) return true;
  if (resolution != null) {
    final byName = {
      for (final member in resolution.allProjects) member.name: member,
    };
    final visited = <String>{project.name};
    final pending = <ResolvedProject>[project];
    while (pending.isNotEmpty) {
      final current = pending.removeLast();
      for (final dep in current.pubspec.dependencies.keys) {
        if (!visited.add(dep)) continue;
        final sibling = byName[dep];
        if (sibling == null) continue;
        if (tree.exists(sibling.fileAt('hook/build.dart'))) return true;
        pending.add(sibling);
      }
    }
  }
  if (workspaceRoot != null) {
    final projectDir = project.directoryIn(workspaceRoot);
    if (hasDartBuildHooks(projectDir, workspaceRoot)) return true;
  }
  return false;
}

/// Expands `{arch}` in a container image reference to `amd64` (`linux-x64`) or
/// `arm64` (`linux-arm64`).
String expandLinuxBuildImage(String template, String platform) => template
    .replaceAll('{arch}', platform.endsWith('-x64') ? 'amd64' : 'arm64');

/// Pinned, SHA-256-verified built-in Dockerfile for standard Dart native-hook
/// builds on Linux (Ubuntu 22.04 / glibc 2.35, C/C++/CMake toolchain, stock
/// Dart 3.13.5, and the rk-dart-build helper for `-D` compile-time defines).
///
/// Used automatically when a project has Dart native hooks and declares
/// neither `binary.linux_dockerfile` nor `RK_DART_BUILD_IMAGE`.
const defaultLinuxBuildDockerfile = r'''
# Built-in rk Linux native-hook builder: Ubuntu 22.04 / glibc 2.35 (arm64/x64).
FROM ubuntu:22.04@sha256:5ec03bb3441e8b0bf3b4f9cd4629a1ae763010dc3035bb8da3ae6cf026486401
ARG TARGETARCH
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl unzip build-essential clang cmake pkg-config patchelf git \
 && rm -rf /var/lib/apt/lists/*

RUN case "$TARGETARCH" in \
      arm64) arch=arm64; checksum=19a731647c3ed55058ee46dde00330150e6a8729bb6121b4a31e86084c8a3e6d ;; \
      amd64) arch=x64; checksum=ea864bc64df30a6b8bdf30b2e32550f7717d9a890de8f40293aeabb924fe232b ;; \
      *) exit 64 ;; \
    esac \
 && curl -fsSL --retry 3 "https://storage.googleapis.com/dart-archive/channels/stable/release/3.13.5/sdk/dartsdk-linux-${arch}-release.zip" -o /tmp/dart.zip \
 && echo "$checksum  /tmp/dart.zip" | sha256sum -c - \
 && unzip -q /tmp/dart.zip -d /opt && rm /tmp/dart.zip
ENV PATH="/opt/dart-sdk/bin:$PATH"

RUN curl -fsSL --retry 3 https://github.com/danReynolds/release-kit/releases/download/dart-build-patch-3.13.5-1/rk-dart-build-3.13.5-1-source.tar.gz -o /tmp/helper.tar.gz \
 && echo 'e507671d5bb0ef3f34d9e31a69d01a3c19b27e65dc6d74653125b79981783d1c  /tmp/helper.tar.gz' | sha256sum -c - \
 && mkdir /opt/rk-dart-build && tar -xzf /tmp/helper.tar.gz -C /opt/rk-dart-build --strip-components=1 \
 && rm /tmp/helper.tar.gz \
 && curl -fsSL --retry 3 https://raw.githubusercontent.com/danReynolds/release-kit/04f53573d611c7b89c119883d7d1e82f976643f3/tool/dart_build_patch/rebuild.sh -o /opt/rk-dart-build/rebuild.sh \
 && echo 'a10ffa4ab9bb9b9adac5ebb9927df14a0ba56453badcef536d4b762665beca16  /opt/rk-dart-build/rebuild.sh' | sha256sum -c - \
 && curl -fsSL --retry 3 https://raw.githubusercontent.com/danReynolds/release-kit/04f53573d611c7b89c119883d7d1e82f976643f3/tool/dart_build_patch/rk-dart-build -o /opt/rk-dart-build/rk-dart-build \
 && echo '91cb94fa92866a1c94330501e7c44a096596ad22eec4ee6da9126148692489c3  /opt/rk-dart-build/rk-dart-build' | sha256sum -c - \
 && chmod +x /opt/rk-dart-build/rebuild.sh /opt/rk-dart-build/rk-dart-build \
 && /opt/rk-dart-build/rebuild.sh /opt/dart-sdk \
 && rm -rf /opt/rk-dart-build/packages
ENV PATH="/opt/rk-dart-build:$PATH"
''';

/// Deterministic local image tag for a committed Dockerfile (or rk's built-in
/// default), keyed by its SHA-256 digest so edits automatically rebuild.
String dockerfileBuildImageTag({
  required String projectName,
  required String platform,
  required List<int> dockerfileBytes,
}) {
  final arch = platform.endsWith('-x64') ? 'amd64' : 'arm64';
  final safeName = projectName
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9._-]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  final hash = Sha256.hex(dockerfileBytes).substring(0, 12);
  return 'rk-linux-build-${safeName.isEmpty ? 'app' : safeName}-$arch:$hash';
}

/// Resolves (and builds/caches if absent) the Linux container image used for a
/// native-hook build:
/// 1. Explicit [envImage] override (`RK_DART_BUILD_IMAGE`),
/// 2. Project-declared [dockerfile] (`binary.linux_dockerfile`), or
/// 3. rk's built-in [defaultLinuxBuildDockerfile] out of the box.
Future<
  ({
    String? image,
    String? imageId,
    bool isDefault,
    String? problem,
    String? transcript,
  })
>
ensureLinuxBuildImage({
  required Tools tools,
  required String runtime,
  required String platform,
  required String repositoryRoot,
  required String projectName,
  String? envImage,
  String? dockerfile,
  void Function()? onBuildImage,
}) async {
  if (envImage != null && envImage.isNotEmpty) {
    final tag = expandLinuxBuildImage(envImage, platform);
    final inspected = await tools.run(runtime, [
      'image',
      'inspect',
      '--format',
      '{{.Id}}',
      tag,
    ]);
    return (
      image: tag,
      imageId: inspected.ok ? inspected.stdout.trim() : null,
      isDefault: false,
      problem: null,
      transcript: null,
    );
  }
  final isDefault = dockerfile == null || dockerfile.isEmpty;
  final List<int> dockerfileBytes;
  if (isDefault) {
    dockerfileBytes = utf8.encode(defaultLinuxBuildDockerfile);
  } else {
    final dockerfileFile = File('$repositoryRoot/$dockerfile');
    if (!dockerfileFile.existsSync()) {
      return (
        image: null,
        imageId: null,
        isDefault: false,
        problem: 'Linux build Dockerfile "$dockerfile" was not found',
        transcript: null,
      );
    }
    dockerfileBytes = dockerfileFile.readAsBytesSync();
  }
  final tag = dockerfileBuildImageTag(
    projectName: isDefault ? 'default' : projectName,
    platform: platform,
    dockerfileBytes: dockerfileBytes,
  );
  final existing = await tools.run(runtime, [
    'image',
    'inspect',
    '--format',
    '{{.Id}}',
    tag,
  ]);
  if (existing.ok && existing.stdout.trim().isNotEmpty) {
    return (
      image: tag,
      imageId: existing.stdout.trim(),
      isDefault: isDefault,
      problem: null,
      transcript: null,
    );
  }
  onBuildImage?.call();
  final arch = platform.endsWith('-x64') ? 'amd64' : 'arm64';
  final ToolResult built;
  if (isDefault) {
    final scratch = Directory.systemTemp.createTempSync('rk-default-linux-');
    try {
      final file = File('${scratch.path}/Dockerfile')
        ..writeAsBytesSync(dockerfileBytes);
      built = await tools.run(runtime, [
        'build',
        '--platform',
        'linux/$arch',
        '-f',
        file.path,
        '-t',
        tag,
        scratch.path,
      ]);
    } finally {
      if (scratch.existsSync()) scratch.deleteSync(recursive: true);
    }
  } else {
    built = await tools.run(runtime, [
      'build',
      '--platform',
      'linux/$arch',
      '-f',
      '$repositoryRoot/$dockerfile',
      '-t',
      tag,
      repositoryRoot,
    ]);
  }
  if (!built.ok) {
    return (
      image: null,
      imageId: null,
      isDefault: isDefault,
      problem: isDefault
          ? 'failed to build rk\'s default Linux build image: ${built.summary}'
          : 'failed to build Linux image from $dockerfile: ${built.summary}',
      transcript: built.transcript,
    );
  }
  final after = await tools.run(runtime, [
    'image',
    'inspect',
    '--format',
    '{{.Id}}',
    tag,
  ]);
  return (
    image: tag,
    imageId: after.ok ? after.stdout.trim() : null,
    isDefault: isDefault,
    problem: null,
    transcript: null,
  );
}

File? dartBuildFile(String directory, String repositoryRoot, String name) {
  var current = Directory(directory).absolute;
  final root = Directory(repositoryRoot).absolute.path;
  while (true) {
    final file = File('${current.path}/$name');
    if (file.existsSync()) return file;
    if (current.path == root || current.parent.path == current.path) {
      return null;
    }
    current = current.parent;
  }
}

/// Pub owns the lock beside the nearest pubspec whose resolution is not
/// `workspace`. An independent nested package must not inherit a parent's lock.
bool dartBuildIsLocked(String directory, String repositoryRoot) {
  var current = Directory(directory).absolute;
  final root = Directory(repositoryRoot).absolute.path;
  while (true) {
    final pubspec = File('${current.path}/pubspec.yaml');
    if (pubspec.existsSync()) {
      try {
        final manifest = loadYaml(pubspec.readAsStringSync());
        final overrides = File('${current.path}/pubspec_overrides.yaml');
        final override = overrides.existsSync()
            ? loadYaml(overrides.readAsStringSync())
            : null;
        final resolution = override is Map && override.containsKey('resolution')
            ? override['resolution']
            : manifest is Map
            ? manifest['resolution']
            : null;
        if (resolution != 'workspace') {
          return File('${current.path}/pubspec.lock').existsSync();
        }
      } on YamlException {
        // Let Pub report the malformed manifest in its normal build output.
        return false;
      }
    }
    if (current.path == root || current.parent.path == current.path) {
      return false;
    }
    current = current.parent;
  }
}

/// Result of probing whether this host can compile a Dart native-hook CLI
/// that requires `--format=aot-snapshot` and/or `-D` compile-time defines.
final class NativeBuildHelperProbe {
  const NativeBuildHelperProbe({
    required this.ready,
    this.compiler,
    this.helper,
    this.detail,
    this.remedy,
  });

  final bool ready;

  /// Paired Dart SDK `bin/dart` executable to use for `pub get`, compilation,
  /// and bundling `dartaotruntime`.
  final String? compiler;

  /// Resolved `rk-dart-build` helper path when the stock SDK lacks required
  /// flags; null when the stock SDK supports them natively.
  final String? helper;
  final String? detail;
  final String? remedy;
}

/// Probes whether [compiler] (or a paired `rk-dart-build` + Dart SDK) can
/// build a native-hook CLI on this host.
///
/// Resolution order:
/// 1. Stock [compiler] natively supports the required `dart build cli` flags
///    (when [helper] is not explicitly forced).
/// 2. Explicit [helper] (or `rk-dart-build` on PATH) paired with [compiler].
/// 3. Standard local install layout under `$HOME/.local/share/rk-dart-build`
///    paired with `$HOME/.local/share/dart/*/bin/dart` (when [helper] was not
///    explicitly forced).
Future<NativeBuildHelperProbe> probeLocalNativeBuildHelper({
  required Tools tools,
  required String compiler,
  String? helper,
  required bool separateAot,
  required bool hasDefines,
  String? workingDirectory,
  Map<String, String>? environment,
}) async {
  final env = environment ?? Platform.environment;
  var needsHelper = helper != null;
  if (!needsHelper && (separateAot || hasDefines)) {
    try {
      final help = await tools.run(compiler, const [
        'build',
        'cli',
        '--help',
      ], workingDirectory: workingDirectory);
      needsHelper =
          !help.ok ||
          (separateAot && !help.stdout.contains('--format')) ||
          (hasDefines && !help.stdout.contains('--define'));
    } on ProcessException {
      needsHelper = true;
    }
  }
  if (!needsHelper) {
    return NativeBuildHelperProbe(
      ready: true,
      compiler: compiler,
      detail: 'native Dart SDK',
    );
  }

  final sdkRoot = File(compiler).absolute.parent.parent.path;
  final primaryHelper = helper ?? 'rk-dart-build';
  if (await _helperAcceptsSdk(
    tools,
    primaryHelper,
    sdkRoot,
    workingDirectory: workingDirectory,
  )) {
    return NativeBuildHelperProbe(
      ready: true,
      compiler: compiler,
      helper: primaryHelper,
      detail: 'rk-dart-build',
    );
  }

  // Only search standard user-local directories when RK_DART_BUILD_TOOL was
  // not explicitly set to a specific helper path.
  if (helper == null) {
    final home = env['HOME'] ?? env['USERPROFILE'];
    if (home != null && home.isNotEmpty) {
      final candidates = _discoverLocalHelperPairs(home);
      for (final pair in candidates) {
        final pairSdk = File(pair.dart).absolute.parent.parent.path;
        if (await _helperAcceptsSdk(
          tools,
          pair.helper,
          pairSdk,
          workingDirectory: workingDirectory,
        )) {
          final sdkName = File(
            pairSdk,
          ).uri.pathSegments.where((segment) => segment.isNotEmpty).lastOrNull;
          return NativeBuildHelperProbe(
            ready: true,
            compiler: pair.dart,
            helper: pair.helper,
            detail: sdkName == null
                ? 'rk-dart-build (local)'
                : 'rk-dart-build (paired Dart $sdkName)',
          );
        }
      }
    }
  }

  return const NativeBuildHelperProbe(
    ready: false,
    detail: 'rk-dart-build + matching stock Dart 3.13.5 SDK not found',
    remedy:
        'Install stock Dart 3.13.5 under ~/.local/share/dart/3.13.5 and '
        'rk-dart-build under ~/.local/share/rk-dart-build/ (or put both on '
        'PATH / set RK_DART_BUILD_TOOL). Setup: '
        'https://github.com/danReynolds/release-kit/tree/main/tool/dart_build_patch',
  );
}

Future<bool> _helperAcceptsSdk(
  Tools tools,
  String helperCommand,
  String sdkRoot, {
  String? workingDirectory,
}) async {
  try {
    final ready = await tools.run(helperCommand, [
      sdkRoot,
      '--help',
    ], workingDirectory: workingDirectory);
    return ready.ok;
  } on ProcessException {
    return false;
  }
}

List<({String helper, String dart})> _discoverLocalHelperPairs(String home) {
  final helperRoot = Directory('$home/.local/share/rk-dart-build');
  final dartRoot = Directory('$home/.local/share/dart');
  if (!helperRoot.existsSync() || !dartRoot.existsSync()) return const [];

  final helpers = <String>[];
  final direct = File('${helperRoot.path}/rk-dart-build');
  if (direct.existsSync()) helpers.add(direct.path);
  try {
    final entries = helperRoot.listSync(followLinks: false).toList()
      ..sort((a, b) => b.path.compareTo(a.path));
    for (final entry in entries.whereType<Directory>()) {
      final candidate = File('${entry.path}/rk-dart-build');
      if (candidate.existsSync()) helpers.add(candidate.path);
    }
  } on FileSystemException {
    return const [];
  }

  final darts = <String>[];
  try {
    final entries = dartRoot.listSync(followLinks: false).toList()
      ..sort((a, b) => b.path.compareTo(a.path));
    for (final entry in entries.whereType<Directory>()) {
      final candidate = File('${entry.path}/bin/dart');
      if (candidate.existsSync()) darts.add(candidate.path);
    }
  } on FileSystemException {
    return const [];
  }

  return [
    for (final helper in helpers)
      for (final dart in darts) (helper: helper, dart: dart),
  ];
}

/// Native hooks run on the target OS/architecture. A Linux container is an
/// ordinary build environment supplied by the operator, not an RK SDK manager.
Future<ToolResult> buildDartNative({
  required Tools tools,
  required HostCapabilities capabilities,
  required String compiler,
  required String platform,
  required String directory,
  required String repositoryRoot,
  required String entryPoint,
  required String output,
  required Map<String, String> defines,
  required bool locked,
  String? helper,
  String? image,
  String? pubCacheDir,
  bool separateAot = true,
  void Function()? onCompile,
}) async {
  // Signed macOS releases separate the runtime and AOT module. Development
  // snapshots use the SDK's ordinary executable bundle on every host.
  final macos = platform.startsWith('macos-') && separateAot;
  List<String> arguments(String destination) => [
    if (macos) '--format=aot-snapshot',
    for (final name in defines.keys.toList()..sort())
      '-D$name=${defines[name]}',
    '--target',
    entryPoint,
    '--output',
    destination,
  ];
  if (platform == capabilities.hostPlatform) {
    var useHelper = helper != null;
    if (!useHelper && (macos || defines.isNotEmpty)) {
      final help = await tools.run(compiler, [
        'build',
        'cli',
        '--help',
      ], workingDirectory: directory);
      useHelper =
          !help.ok ||
          (macos && !help.stdout.contains('--format')) ||
          (defines.isNotEmpty && !help.stdout.contains('--define'));
    }
    if (useHelper) {
      final sdk = File(compiler).absolute.parent.parent.path;
      final command = helper ?? 'rk-dart-build';
      try {
        // The helper owns its SDK compatibility check. Its help validates that
        // pairing without running hooks or starting compilation.
        final ready = await tools.run(command, [
          sdk,
          '--help',
        ], workingDirectory: directory);
        if (!ready.ok) {
          return await _helperUnready(
            tools,
            compiler,
            command,
            started: true,
            detail: ready.transcript,
          );
        }
        onCompile?.call();
        return await tools.run(command, [
          sdk,
          ...arguments(output),
        ], workingDirectory: directory);
      } on ProcessException catch (error) {
        return _helperUnready(
          tools,
          compiler,
          command,
          started: false,
          detail: 'Could not start $command: ${error.message}',
        );
      }
    }
    onCompile?.call();
    return tools.run(compiler, [
      'build',
      'cli',
      ...arguments(output),
    ], workingDirectory: directory);
  }
  final runtime = await capabilities.containerRuntime();
  if (!platform.startsWith('linux-')) {
    return _failure(
      '$platform native hooks must be built natively on a $platform host.',
    );
  }
  if (runtime == null) {
    return _failure(
      '$platform native hooks need Docker or Podman running on this host. '
      'Start Docker Desktop (or podman) and re-run. For custom Linux system '
      'libraries, declare binary.linux_dockerfile in release.toml or set '
      'RK_DART_BUILD_IMAGE.',
    );
  }
  if (image == null || image.isEmpty) {
    return _failure(
      '$platform native hooks need a Linux build image. Declare '
      'binary.linux_dockerfile in release.toml or set RK_DART_BUILD_IMAGE.',
    );
  }
  final root = Directory(repositoryRoot).absolute.path;
  final working = Directory(directory).absolute.path;
  if (working != root && !working.startsWith('$root/')) {
    return _failure(
      'the native build directory must be inside the staged repository',
    );
  }
  // Linux bind mounts retain container ownership. Run as the operator so the
  // output and hook cache remain removable by RK after success or failure.
  String? user;
  if (capabilities.hostPlatform.startsWith('linux-')) {
    final ids = await Future.wait([
      tools.run('id', const ['-u']),
      tools.run('id', const ['-g']),
    ]);
    if (ids.any(
      (id) => !id.ok || !RegExp(r'^\d+$').hasMatch(id.stdout.trim()),
    )) {
      return _failure('could not determine the Linux build user and group');
    }
    user = ids.map((id) => id.stdout.trim()).join(':');
  }
  if (pubCacheDir != null) {
    Directory(pubCacheDir).createSync(recursive: true);
  }
  onCompile?.call();
  return tools.run(runtime, [
    'run',
    '--rm',
    '--platform',
    'linux/${platform.endsWith('-x64') ? 'amd64' : 'arm64'}',
    if (user != null) ...[
      '--user',
      user,
      if (runtime == 'podman') '--userns=keep-id',
      '-e',
      'HOME=/tmp',
    ],
    if (pubCacheDir != null) ...[
      '-e',
      'PUB_CACHE=/tmp/rk-pub-cache',
      '-v',
      '$pubCacheDir:/tmp/rk-pub-cache',
    ] else if (user != null) ...[
      '-e',
      'PUB_CACHE=/tmp/rk-pub-cache',
    ],
    '-v',
    '$root:/src',
    '-v',
    '${Directory(output).parent.path}:/out',
    '-w',
    '/src${working.substring(root.length)}',
    image,
    'sh',
    '-c',
    _containerBuild,
    'rk-native-build',
    locked ? 'locked' : 'unlocked',
    defines.isEmpty ? 'ordinary' : 'defines',
    ...arguments(
      '/out/${Directory(output).uri.pathSegments.where((part) => part.isNotEmpty).last}',
    ),
  ]);
}

/// A native build that did not start because the selected SDK and the
/// temporary helper do not pair: [message] and [remedy] for a person, apart
/// from [detail], what the helper said or why it could not start.
///
/// The process fields carry all three, so a caller that only reads a tool
/// result still reports everything.
final class NativeHelperUnready extends ToolResult {
  NativeHelperUnready({
    required this.message,
    required this.remedy,
    required this.detail,
  }) : super(
         exitCode: 64,
         stdout: '',
         stderr: [message, remedy, detail].join('\n'),
       );

  final String message;
  final String remedy;
  final String detail;
}

// Read the version only on failure; successful builds need no extra SDK probe.
Future<NativeHelperUnready> _helperUnready(
  Tools tools,
  String compiler,
  String helper, {
  required bool started,
  required String detail,
}) async {
  final said = (await tools.run(compiler, const ['--version'])).lines.join(' ');
  final version =
      RegExp(r'Dart SDK version: (\S+)').firstMatch(said)?[1] ?? said.trim();
  return NativeHelperUnready(
    message: started
        ? 'Native build could not start: $helper refused Dart $version; it '
              'needs stock Dart 3.13.5.'
        : 'Native build could not start $helper, which needs stock Dart '
              '3.13.5 (selected: Dart $version).',
    remedy:
        'Put stock Dart 3.13.5\'s bin first on PATH, and the rk-dart-build '
        'directory on PATH or its executable in RK_DART_BUILD_TOOL. Setup: '
        'https://github.com/danReynolds/release-kit/tree/main/tool/dart_build_patch',
    detail: detail,
  );
}

// Only fixed shell code: application paths and declarations are positional
// arguments. A container gets its own package map and Pub cache; host paths in
// the first resolution cannot leak into the target's hooks.
const _containerBuild = r'''
set -eu
if [ "$1" = locked ]; then
  dart --suppress-analytics pub get --enforce-lockfile
else
  dart --suppress-analytics pub get
fi
shift
declarations=$1
shift
if [ "$declarations" = defines ] && ! dart build cli --help | grep -q -- --define; then
  dart_path=$(readlink -f "$(command -v dart)")
  exec rk-dart-build "$(dirname "$(dirname "$dart_path")")" "$@"
fi
exec dart build cli "$@"
''';

ToolResult _failure(String message) =>
    ToolResult(exitCode: 64, stdout: '', stderr: message);

/// Accept every regular library the SDK produced, retaining nested paths.
/// Unexpected output is refused rather than silently left out of a release.
List<String> dartNativeLibraries(String bundle, String entry) {
  final root = Directory(bundle);
  final libraries = <String>[];
  var foundEntry = false;
  for (final entity in root.listSync(recursive: true, followLinks: false)) {
    final relative = entity.path.substring(root.path.length + 1);
    if (entity is Directory) continue;
    if (entity is! File) {
      throw FormatException(
        'Dart bundle contains a non-regular file: $relative',
      );
    }
    if (relative == entry) {
      foundEntry = true;
    } else if (relative.startsWith('lib/')) {
      libraries.add(relative.substring(4));
    } else {
      throw FormatException('unexpected Dart bundle file: $relative');
    }
  }
  if (!foundEntry) throw FormatException('Dart bundle is missing $entry');
  return libraries..sort();
}
