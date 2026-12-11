import 'dart:io';

/// Tracks live child processes and temporary scratch directories so an
/// abrupt `SIGINT` (`Ctrl-C`) terminates in-flight tools and cleans up
/// temporary workspaces before exiting.
abstract final class ProcessGuard {
  static final Set<Process> _processes = {};
  static final Map<String, Directory> _scratches = {};

  static int get activeProcessCount => _processes.length;
  static int get activeScratchCount => _scratches.length;

  /// Registers [process] until it exits.
  static void trackProcess(Process process) => _processes.add(process);

  /// Unregisters [process] after it exits.
  static void untrackProcess(Process process) => _processes.remove(process);

  /// Registers [directory] for best-effort removal on abrupt interruption.
  static void trackScratch(Directory directory) =>
      _scratches[directory.path] = directory;

  /// Unregisters [directory] once its normal `finally` block handles cleanup.
  static void untrackScratch(Directory directory) =>
      _scratches.remove(directory.path);

  /// Best-effort termination of active child processes and cleanup of tracked
  /// scratch directories. Safe to call from a `SIGINT` handler.
  static void shutdown() {
    for (final process in List<Process>.of(_processes)) {
      try {
        process.kill(ProcessSignal.sigterm);
      } on Object {
        // The child may already have exited.
      }
    }
    _processes.clear();

    for (final directory in List<Directory>.of(_scratches.values)) {
      try {
        if (directory.existsSync()) directory.deleteSync(recursive: true);
      } on Object {
        // Cleanup is best-effort during abrupt interruption.
      }
    }
    _scratches.clear();
  }
}
