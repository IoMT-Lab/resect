import 'paused_event.dart';

/// Runtime execution control for an emulator engine.
///
/// Methods throw on failure (rather than returning success/result tuples).
/// Streams report lifecycle transitions emitted by the engine.
abstract class EmulationController {
  /// Connect the control channel. Returns true on success.
  Future<bool> connect();

  /// Disconnect the control channel. Idempotent.
  void disconnect();

  /// Whether the control channel is currently open.
  bool get isConnected;

  /// Broadcast stream of connection state changes.
  Stream<bool> get connectionStatus;

  /// Load firmware. Throws on failure.
  /// Load the platform description and firmware.
  ///
  /// [baseImage] is the path to the project's base `.repl`. When
  /// [replContent] is given it is uploaded instead of that file's bytes —
  /// this is how a project's derived platform (base + its own peripherals)
  /// reaches the engine. The file at [baseImage] is only ever read, never
  /// written: one `.repl` is routinely shared by several projects.
  /// [endpointCommands] wire the platform's socket terminals. They belong
  /// here rather than with the run's [start] commands because opening a
  /// socket on a peripheral is machine setup, not execution: the CPU does not
  /// have to be running. Issuing them at start meant nothing could connect to
  /// a peripheral until the firmware had been started once, which is why the
  /// UI booted twice and the CLI stalled for its whole retry budget.
  ///
  /// A failure here costs that peripheral its terminal, not the run.
  Future<void> load(String baseImage, String elfPath,
      {String? replContent, List<String> endpointCommands = const []});

  /// Apply a memory map snapshot.
  Future<void> loadMemoryMap(String memoryMapPath);

  /// Begin execution. Returns once the engine acknowledges the start command;
  /// the [onStarted] stream fires when execution actually begins.
  Future<void> start({
    String? vectorTableOffset,
    String? startFrom,
    List<String>? endAt,
    List<String>? initCommands,
    bool pauseOnUnhandled = true,
  });

  Future<void> pause();
  Future<void> resume();
  Future<void> reset();

  /// Register a named hook implementation with the engine.
  ///
  /// [scope], when set, is the Renode Python execution context the hook runs
  /// in — hooks tagged with the same scope share `globals()`, which is how
  /// stateful read/write pairs and comms (i2c/spi/uart) hooks coordinate.
  /// Honored only by the patched Renode portable; stock builds drop it. Default
  /// `return0`/`return1` hooks pass `null` here and work on any build.
  Future<void> defineHook(String hookName, String hookCode, {String? scope});

  /// Replace listed symbols with previously-defined hooks.
  Future<void> mapHooks(Map<String, String> symbolToHookName);

  /// Run raw Monitor commands and return what each printed.
  ///
  /// Resect already relied on this path for everything else it tells Renode
  /// to do; it just was not on the interface, so anything needing an *answer*
  /// from the engine had to reach past the abstraction to `RenodeClient`.
  /// Peripheral discovery needs one: it asks the running build which
  /// peripheral types exist and what register maps they declare, rather than
  /// carrying a hand-typed table that would drift on every engine upgrade.
  Future<List<String>> execMonitor(List<String> commands);

  Stream<void> get onStarted;
  Stream<PausedEvent> get onPaused;
  Stream<void> get onResumed;
  Stream<void> get onReset;

  /// The most recent function the firmware *entered* (via function-call
  /// tracing), regardless of whether a pause occurred. Unlike the
  /// paused-event symbol, this survives a clean run that ends on the
  /// observation-window timeout — it is "where execution actually got
  /// to." Null before any entry or after a reset. Requires function
  /// tracing to be on (it is, via [load]'s `enableTracing`).
  String? get lastExecutedSymbol;

  /// The last N functions the firmware entered, oldest→newest (a
  /// bounded ring buffer), ending at [lastExecutedSymbol]. Lets a
  /// consumer see the PATH into where execution stopped — e.g.
  /// `[SystemClock_Config, HAL_RCC_OscConfig, Error_Handler]` — so the
  /// call that led to a sink is visible, not just the sink. Entries
  /// only (no exits); cleared on reset. Empty before any entry.
  List<String> get recentExecutionTrace;
}

/// Thrown when one of a run's init commands is rejected by the engine.
///
/// Names the command that actually failed. These commands are dependent —
/// `CreateServerSocketTerminal` then `connector Connect` — so a batch failure
/// used to surface as the follow-up's error, pointing at the wrong thing.
class EmulationInitCommandException implements Exception {
  const EmulationInitCommandException(this.command, this.detail);

  final String command;
  final String detail;

  @override
  String toString() {
    final hint = detail.contains('AddressAlreadyInUse')
        ? ' The port is already in use — an earlier session\'s terminal is '
            'still bound to it.'
        : detail.contains('did not match the signature')
            ? ' A name in this command does not exist on the current machine '
                '— check the platform actually declares it.'
            : '';
    return 'Init command failed: $command\n$detail$hint';
  }
}
