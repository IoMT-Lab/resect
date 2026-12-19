import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:renode/renode.dart';

import '../../../services/platform/endpoint_commands.dart';
import '../emulation_controller.dart';
import '../paused_event.dart';
import 'dart_engine.dart';

/// [EmulationController] backed by the shared [RenodeClient] in [DartEngine].
///
/// Reconstructs the legacy `PausedEvent` (which the synthesizer depends on) by
/// combining the client's separate state-change, function-call, and
/// unhandled-access streams — mirroring what the old Python `_process_machine_paused`
/// did:
///   * `lastSymbol`          — most recent function entry (needs tracing on)
///   * `lastUnhandledSymbol` — symbol of the most recent unhandled access
///   * `pendingPause`        — set when the user explicitly pauses
/// On pause: `unhandledAccess = lastUnhandledSymbol == lastSymbol`.
///
/// Hooks are applied via raw monitor commands (`set name """code"""` +
/// `AddHookAtSymbol "sym" $name`) — the exact sequence the Python backend used —
/// rather than the client's inline-quoted `AddHookAtSymbol "sym" "code"`, so
/// multi-line hook bodies with quotes survive intact.
class DartEmulationController implements EmulationController {
  DartEmulationController(this._engine);

  final DartEngine _engine;

  final _connectionController = StreamController<bool>.broadcast();
  final _startedController = StreamController<void>.broadcast();
  final _pausedController = StreamController<PausedEvent>.broadcast();
  final _resumedController = StreamController<void>.broadcast();
  final _resetController = StreamController<void>.broadcast();

  StreamSubscription<StateChangeEvent>? _stateSub;
  StreamSubscription<FunctionCallEvent>? _fcSub;
  StreamSubscription<UnhandledAccessEvent>? _uaSub;

  var _connected = false;
  String? _lastSymbol;
  // Like _lastSymbol, but NOT cleared when a pause event is built — so it
  // survives a clean run that ends on the observation-window timeout (no
  // pause). This is "where execution actually got to." Cleared only on
  // reset (fresh run).
  String? _lastExecutedSymbol;
  // Bounded ring buffer of the last function ENTRIES (oldest→newest),
  // so consumers see the PATH into where execution stopped, not just the
  // last symbol. Cleared on reset.
  static const _kRecentTraceCap = 16;
  final List<String> _recentExecutionTrace = [];
  String? _lastUnhandledSymbol;
  var _pendingPause = false;

  // hookName -> (hookCode, optional Renode Python execution scope).
  // Scope is honored only by the patched Renode portable; null elsewhere is
  // equivalent to today's no-scope behavior.
  final _hooks = <String, ({String code, String? scope})>{};
  final _hookMap = <String, String>{}; // symbol -> hookName

  RenodeClient get _client {
    final c = _engine.client;
    if (c == null) {
      throw EmulationControllerException('Engine not started');
    }
    return c;
  }

  @override
  Future<bool> connect() async {
    if (_engine.client == null) return false;
    // `isConnected`, not the raw flag: after the engine is stopped and
    // relaunched the flag is still set, and branching on it skipped the
    // resubscribe and the status emission entirely.
    if (!isConnected) {
      // Drop any left from a previous engine before resubscribing. They are
      // attached to DartEngine's long-lived re-emitters, so they would not
      // break anything — they would just quietly deliver every event twice.
      _stateSub?.cancel();
      _fcSub?.cancel();
      _uaSub?.cancel();
      _stateSub = _engine.onStateChanged.listen(_onState);
      _fcSub = _engine.onFunctionCalled.listen(_onFunctionCall);
      _uaSub = _engine.onUnhandledAccess.listen(_onUnhandled);
      _connected = true;
      _connectionController.add(true);
    }
    return true;
  }

  @override
  void disconnect() {
    // Unconditional: the early return on the raw flag meant a controller
    // whose engine had gone away could keep subscriptions it would never
    // drop. Cancelling a null or already-cancelled subscription is a no-op.
    _stateSub?.cancel();
    _fcSub?.cancel();
    _uaSub?.cancel();
    _stateSub = null;
    _fcSub = null;
    _uaSub = null;
    _connected = false;
    _connectionController.add(false);
  }

  @override
  /// Connected *and* there is still an engine behind it.
  ///
  /// `_connected` alone is a flag this class sets when [connect] succeeds, and
  /// nothing clears it when the engine goes away: `EngineLifecycle.stop()`
  /// disposes the client without telling the controller. The workflow calls
  /// that in its catch block whenever a start fails partway through.
  ///
  /// So after one failed run the controller went on reporting `true`, every
  /// later run took `restart()`'s already-connected path, and the first touch
  /// of the client threw `Engine not started` — for the rest of the session.
  /// Checking the engine makes `restart()` fall back to `start()`, which
  /// relaunches and reconnects.
  bool get isConnected => _connected && _engine.client != null;

  @override
  Stream<bool> get connectionStatus => _connectionController.stream;

  @override
  Future<void> load(String baseImage, String elfPath,
      {String? replContent, List<String> endpointCommands = const []}) async {
    // A derived platform, when the project has one, is uploaded in place of
    // the base file's bytes. The base file itself is never written.
    final repl = replContent != null
        ? Base64Data.fromBytes(utf8.encode(replContent))
        : Base64Data.fromBytes(await File(baseImage).readAsBytes());
    final elf = Base64Data.fromBytes(await File(elfPath).readAsBytes());
    await _client.createMachine(repl);
    await _client.loadFirmware(elf);
    // Enable function-name logging so function-call events populate lastSymbol
    // (the paused-event symbol) and feed the trace source.
    await _client.enableTracing();
    await _issueEndpointCommands(endpointCommands);
  }

  /// Open the platform's socket terminals and connect them to their
  /// peripherals. Best-effort per command: the firmware drives its peripheral
  /// through registers whether or not anything is listening, so a socket that
  /// cannot be opened costs that terminal and not the run.
  Future<void> _issueEndpointCommands(List<String> commands) async {
    // Say what is being wired. When this list is empty the run comes up with
    // no socket and nothing in the log explains it — which is exactly how a
    // dead terminal pane looked from the outside.
    stderr.writeln('[emulation] endpoint wiring: ${commands.length} command(s)'
        '${commands.isEmpty ? ' — no peripheral in this platform declares a '
            'socket endpoint' : ''}');
    for (final command in commands) {
      stderr.writeln('[emulation]   $command');
    }
    for (final command in commands) {
      try {
        // `mach set 0` first, in the same batch. `emulation
        // CreateServerSocketTerminal` is emulation-scoped and works with no
        // machine selected, but `connector Connect sysbus.<name>` is not — it
        // failed with "A name in this command does not exist on the current
        // machine", and `sysbus` alone answered "No such command or device".
        // The socket then opened and was wired to nothing: the Comms panel
        // reported the peripheral attached while no firmware output ever
        // reached it.
        await _client.callMany(['mach set 0', command]);
      } catch (e) {
        stderr.writeln(
          '[emulation] endpoint wiring skipped — the run continues without '
          'it, and this peripheral has no socket a host device or terminal '
          'can reach.\n${EmulationInitCommandException(command, '$e')}',
        );
      }
    }
  }

  @override
  Future<void> loadMemoryMap(String memoryMapPath) async {
    final snapshotData = await File(memoryMapPath).readAsString();
    final snapshot = Snapshot.fromJson(jsonDecode(snapshotData));
    await _client.restore(snapshot);
  }

  @override
  Future<void> start({
    String? vectorTableOffset,
    String? startFrom,
    List<String>? endAt,
    List<String>? initCommands,
    bool pauseOnUnhandled = true,
  }) async {
    await _applyHooks();
    await _client.enableTracing(firstOccurenceOnly: true);
    _pendingPause = false;
    _lastUnhandledSymbol = null; // fresh run — detect new unhandled accesses
    if (vectorTableOffset != null) {
      await _client.setVectorTableOffsetSymbol(vectorTableOffset);
    }

    if (initCommands != null && initCommands.isNotEmpty) {
      // The project's own init commands. Endpoint wiring is not here any
      // more — it is issued by [load], because a socket terminal is machine
      // setup rather than part of starting execution. These are the user's,
      // so a failure is a real failure and stops the run.
      //
      // One at a time, so a failure names the command that failed. Sent as a
      // batch, the first failure surfaced as the *second* command's error.
      for (final command in initCommands) {
        try {
          await _client.call(command);
        } catch (e) {
          throw EmulationInitCommandException(command, '$e');
        }
      }
    }

    await _client.start(
      startFrom: startFrom,
      endAt: endAt,
      pauseOnUnhandled: pauseOnUnhandled,
    );
  }

  @override
  Future<void> pause() async {
    // Latch it only once the engine has accepted the pause. Setting it first
    // meant a pause that threw — unreachable engine, dead socket — left the
    // flag set, and the next *unhandled access* was then reported as a user
    // pause. The synthesizer treats those differently: a non-unhandled pause
    // sends it into a wait for a resume that nobody is going to send.
    await _client.pause();
    _pendingPause = true;
  }

  @override
  Future<void> resume() async {
    _pendingPause = false;
    _lastUnhandledSymbol = null;
    await _client.resume();
  }

  @override
  Future<void> reset() async {
    _pendingPause = false;
    _lastSymbol = null;
    _lastExecutedSymbol = null;
    _recentExecutionTrace.clear();
    _lastUnhandledSymbol = null;
    _hooks.clear();
    _hookMap.clear();
    await _client.reset();
  }

  @override
  Future<void> defineHook(String hookName, String hookCode, {String? scope}) async {
    _hooks[hookName] = (code: hookCode, scope: scope);
  }

  @override
  Future<void> mapHooks(Map<String, String> symbolToHookName) async {
    _hookMap.addAll(symbolToHookName);
  }

  Future<void> _applyHooks() async {
    if (_hooks.isEmpty && _hookMap.isEmpty) return;

    // Log every hook being applied (symbol → hook name + scope + code body)
    // so it's possible to verify *what* actually got installed without
    // shimming through Renode. One block per symbol; indented code body.
    for (final entry in _hookMap.entries) {
      final symbol = entry.key;
      final hookName = entry.value;
      final hook = _hooks[hookName];
      if (hook == null) continue;
      final scope = hook.scope ?? '(none)';
      final indented = hook.code
          .split('\n')
          .map((line) => '    $line')
          .join('\n');
      print('[Hook applied] $symbol → $hookName (scope: $scope)\n$indented');
    }

    final cmds = <String>[];
    for (final entry in _hooks.entries) {
      cmds.add('set ${entry.key} \n"""\n${entry.value.code}\n"""');
    }
    for (final entry in _hookMap.entries) {
      final scope = _hooks[entry.value]?.scope;
      cmds.add(addHookAtSymbolCommand(entry.key, entry.value, scope));
    }
    await _client.callMany(cmds);
  }

  @override
  Future<List<String>> execMonitor(List<String> commands) =>
      _client.callMany(commands);

  /// Build the `sysbus AddHookAtSymbol` line for the variable-reference form
  /// (a previously-`set` hook variable referenced by `$name`). Public so it
  /// can be unit-tested without spinning up an engine; see comment in this
  /// class's header on why we keep the two-step `set var """..."""` strategy.
  static String addHookAtSymbolCommand(String symbol, String hookName, String? scope) =>
      'sysbus AddHookAtSymbol "$symbol" \$$hookName${scope != null ? ' "$scope"' : ''}';

  @override
  Stream<void> get onStarted => _startedController.stream;
  @override
  Stream<PausedEvent> get onPaused => _pausedController.stream;
  @override
  Stream<void> get onResumed => _resumedController.stream;
  @override
  Stream<void> get onReset => _resetController.stream;

  void _onFunctionCall(FunctionCallEvent event) {
    if (event.isEntry) {
      _lastSymbol = event.name;
      _lastExecutedSymbol = event.name;
      _recentExecutionTrace.add(event.name);
      if (_recentExecutionTrace.length > _kRecentTraceCap) {
        _recentExecutionTrace.removeAt(0);
      }
    }
  }

  @override
  String? get lastExecutedSymbol => _lastExecutedSymbol;

  @override
  List<String> get recentExecutionTrace =>
      List.unmodifiable(_recentExecutionTrace);

  void _onUnhandled(UnhandledAccessEvent event) {
    _lastUnhandledSymbol = event.name;
  }

  void _onState(StateChangeEvent event) {
    switch (event.state) {
      case State.started:
        _startedController.add(null);
      case State.resumed:
        _resumedController.add(null);
      case State.paused:
        // Renode emits the unhandled-access event (carrying the enclosing
        // symbol) immediately before the pause. Prefer that symbol — it's
        // authoritative and doesn't depend on function-call tracing being on.
        // A user-requested pause always takes precedence and is never flagged
        // as an unhandled access.
        final unhandled = _lastUnhandledSymbol != null && !_pendingPause;
        _pausedController.add(PausedEvent(
          user: _pendingPause,
          symbol: unhandled ? _lastUnhandledSymbol : _lastSymbol,
          unhandledAccess: unhandled,
        ));
      case State.reset:
        _lastSymbol = null;
        _lastUnhandledSymbol = null;
        _pendingPause = false;
        _resetController.add(null);
    }
  }
}

class EmulationControllerException implements Exception {
  final String message;
  EmulationControllerException(this.message);
  @override
  String toString() => 'EmulationControllerException: $message';
}
