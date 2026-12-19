import 'dart:async';
import 'dart:io';

import '../../data/models/emulation_state.dart';
import '../engine/call_graph_source.dart';
import '../engine/emulation_controller.dart';
import '../engine/engine_lifecycle.dart';
import '../engine/paused_event.dart';
import '../engine/trace_event.dart';
import '../engine/trace_source.dart';
import '../exceptions/orchestrator_exceptions.dart';
import '../hook_spec.dart';

/// Handles the complex emulation lifecycle workflow.
///
/// Coordinates the engine abstractions to:
/// 1. Start/stop the engine process
/// 2. Connect to lifecycle, callgraph, and trace channels
/// 3. Load firmware with retry logic
/// 4. Start/pause/resume/reset emulation
/// Everything needed to put firmware on the engine and start it.
///
/// One object rather than two matching parameter lists. `start` and `restart`
/// used to spell out the same ten parameters each, and `restart` re-stated
/// them by hand when it delegated — which is how `replContent` came to be
/// omitted there. The platform text was silently dropped on every first run
/// of a session, so Renode booted the base `.repl` without the project's
/// discovered peripherals while still being told to wire them up. Passing a
/// record makes that omission impossible to write.
class EmulationLoadRequest {
  const EmulationLoadRequest({
    required this.elfPath,
    this.baseImagePath,
    this.replContent,
    this.vectorTableOffset,
    this.startFrom,
    this.endAt,
    this.initCommands,
    this.endpointCommands = const [],
    this.startAfterLoad = true,
    this.pauseOnUnhandled = true,
    this.resolvedOverrides = const {},
    this.memoryMapPath,
  });

  final String elfPath;

  /// The project's base `.repl` on disk. Read-only input; never written.
  final String? baseImagePath;

  /// The project's rendered platform, uploaded in place of the base file's
  /// bytes. Null means boot the base file as-is.
  final String? replContent;

  final String? vectorTableOffset;
  final String? startFrom;
  final List<String>? endAt;

  /// The project's own Monitor commands, issued when execution starts. A
  /// failure in one of these stops the run.
  final List<String>? initCommands;

  /// Socket-terminal wiring, issued as part of loading the platform. Separate
  /// from [initCommands] because it is machine setup rather than part of a
  /// run, and because a failure here is survivable.
  final List<String> endpointCommands;

  /// Whether to begin execution once the platform is loaded.
  ///
  /// False when a synthesizer is about to own the run: it resets, reloads and
  /// starts on its own first iteration, so starting here booted the firmware
  /// a second time for nothing and left a stray engine-initiated pause in the
  /// trace.
  final bool startAfterLoad;

  final bool pauseOnUnhandled;
  final Map<String, HookSpec> resolvedOverrides;
  final String? memoryMapPath;
}

class EmulationWorkflow {
  final EngineLifecycle engineLifecycle;
  final EmulationController emulationController;
  final CallGraphSource callGraphSource;
  final TraceSource traceSource;
  final void Function(EmulationState) onStateChanged;
  final void Function(PausedEvent) onPauseEvent;

  static const maxLoadRetries = 3;
  static const retryDelay = Duration(seconds: 2);

  StreamSubscription? _traceSubscription;
  StreamSubscription? _filteredTraceSubscription;
  StreamSubscription? _pauseSubscription;
  StreamSubscription? _resumeSubscription;
  StreamSubscription? _resetSubscription;

  EmulationWorkflow({
    required this.engineLifecycle,
    required this.emulationController,
    required this.callGraphSource,
    required this.traceSource,
    required this.onStateChanged,
    required this.onPauseEvent,
  });

  /// Start the full emulation workflow.
  ///
  /// This method coordinates the entire startup sequence:
  /// 1. Disconnect all channels
  /// 2. Start the engine process
  /// 3. Connect emulation control + callgraph
  /// 4. Load firmware (with retry logic)
  /// 5. Apply memory map + forced hook overrides
  /// 6. Connect trace channels + subscribe to lifecycle events
  /// 7. Start emulation
  ///
  /// Throws [EmulationException] on any failure.
  Future<void> start(EmulationLoadRequest request) async {
    final elfPath = request.elfPath;
    final baseImagePath = request.baseImagePath;
    final replContent = request.replContent;
    final vectorTableOffset = request.vectorTableOffset;
    final startFrom = request.startFrom;
    final endAt = request.endAt;
    final initCommands = request.initCommands;
    final endpointCommands = request.endpointCommands;
    final pauseOnUnhandled = request.pauseOnUnhandled;
    final resolvedOverrides = request.resolvedOverrides;
    final memoryMapPath = request.memoryMapPath;
    try {
      _disconnectAllChannels();

      await engineLifecycle.start();

      await _connectEmulationController();
      await _connectCallGraphSource();

      if (baseImagePath == null || baseImagePath.isEmpty) {
        throw EmulationException('No base image (.repl) file specified in emulator');
      }

      // Clear whatever the engine was holding before adopting it.
      //
      // Renode is a long-lived service — restarting the app replaces only the
      // app container — so it can still own a machine and, more awkwardly, a
      // socket terminal bound to a port from the previous session. Without
      // this, `CreateServerSocketTerminal` fails with "address already in
      // use" and the endpoint is never wired up. `restart` has always done
      // this; `start` adopted the engine as-is.
      await emulationController.reset();

      await _loadFirmwareWithRetry(baseImagePath, elfPath,
          replContent: replContent, endpointCommands: endpointCommands);
      await _applyMemoryMap(memoryMapPath);
      await _applyForcedOverrides(resolvedOverrides);
      await _setupTraceChannels();
      await _setupLifecycleListeners();

      // A synthesizer about to take over resets, reloads and starts on its
      // own first iteration. Starting here as well booted the firmware twice
      // per run — the second boot's stop is the stray engine-initiated pause
      // in the trace, and the banner printed twice in the terminal.
      if (!request.startAfterLoad) {
        onStateChanged(EmulationState.stopped);
        return;
      }

      await _startEmulation(
        vectorTableOffset: vectorTableOffset,
        startFrom: startFrom,
        endAt: endAt,
        initCommands: initCommands,
        pauseOnUnhandled: pauseOnUnhandled,
      );

      onStateChanged(EmulationState.running);
    } catch (e, st) {
      stderr
        ..writeln('[emulation_workflow.start] FAILED: $e')
        ..writeln(st.toString());
      // Tear down the engine if startup failed partway through, and the
      // channels with it. Stopping the engine alone left the controller, the
      // trace source and the call-graph source all claiming to be connected
      // to a disposed client.
      _disconnectAllChannels();
      await engineLifecycle.stop();
      // Say so. Without this the state stays whatever it was — usually
      // `running` — and the Call Graph view then offers only PAUSE, which
      // throws every time because there is no engine. RESET, the control
      // that would clear the session, renders only for `paused`, so there is
      // no way out of that view at all.
      onStateChanged(EmulationState.stopped);
      throw EmulationException('Failed to start emulation', e);
    }
  }

  /// Restart emulation using the existing engine process.
  ///
  /// Instead of tearing down and recreating the engine, this resets state,
  /// reloads firmware, reapplies hooks, and restarts.
  /// Falls back to full [start] if the control channel isn't connected.
  Future<void> restart(EmulationLoadRequest request) async {
    // Nothing connected yet — the first run of a session. Hand the whole
    // request over; it cannot lose a field on the way.
    if (!emulationController.isConnected) {
      return start(request);
    }
    final elfPath = request.elfPath;
    final baseImagePath = request.baseImagePath;
    final replContent = request.replContent;
    final vectorTableOffset = request.vectorTableOffset;
    final startFrom = request.startFrom;
    final endAt = request.endAt;
    final initCommands = request.initCommands;
    final endpointCommands = request.endpointCommands;
    final pauseOnUnhandled = request.pauseOnUnhandled;
    final resolvedOverrides = request.resolvedOverrides;
    final memoryMapPath = request.memoryMapPath;

    try {
      await _traceSubscription?.cancel();
      await _filteredTraceSubscription?.cancel();
      await _pauseSubscription?.cancel();
      await _resumeSubscription?.cancel();
      await _resetSubscription?.cancel();

      await emulationController.reset();
      await Future.delayed(const Duration(milliseconds: 500));

      if (baseImagePath == null || baseImagePath.isEmpty) {
        throw EmulationException('No base image (.repl) file specified');
      }

      await _loadFirmwareWithRetry(baseImagePath, elfPath,
          replContent: replContent, endpointCommands: endpointCommands);
      await _applyMemoryMap(memoryMapPath);
      await _applyForcedOverrides(resolvedOverrides);

      // Reconnect trace channels for a clean slate.
      traceSource.disconnect();
      await _setupTraceChannels();

      await _setupLifecycleListeners();

      // A synthesizer about to take over resets, reloads and starts on its
      // own first iteration. Starting here as well booted the firmware twice
      // per run — the second boot's stop is the stray engine-initiated pause
      // in the trace, and the banner printed twice in the terminal.
      if (!request.startAfterLoad) {
        onStateChanged(EmulationState.stopped);
        return;
      }

      await _startEmulation(
        vectorTableOffset: vectorTableOffset,
        startFrom: startFrom,
        endAt: endAt,
        initCommands: initCommands,
        pauseOnUnhandled: pauseOnUnhandled,
      );

      onStateChanged(EmulationState.running);
    } catch (e, st) {
      stderr
        ..writeln('[emulation_workflow.restart] FAILED: $e')
        ..writeln(st.toString());
      // Same reasoning as `start`. This path had no teardown at all: it had
      // already cancelled the lifecycle subscriptions on the way in, so even
      // a real engine-side transition could no longer correct the state.
      onStateChanged(EmulationState.stopped);
      throw EmulationException('Failed to restart emulation', e);
    }
  }

  /// Pause the running emulation.
  Future<void> pause() async {
    try {
      await emulationController.pause();
      onStateChanged(EmulationState.paused);
    } catch (e) {
      throw EmulationException('Failed to pause emulation', e);
    }
  }

  /// Resume paused emulation.
  Future<void> resume() async {
    try {
      await emulationController.resume();
      onStateChanged(EmulationState.running);
    } catch (e) {
      throw EmulationException('Failed to resume emulation', e);
    }
  }

  /// Cancel all subscriptions and disconnect channels.
  ///
  /// The orchestrator is responsible for stopping the engine process.
  Future<void> reset() async {
    await _traceSubscription?.cancel();
    await _filteredTraceSubscription?.cancel();
    await _pauseSubscription?.cancel();
    await _resumeSubscription?.cancel();
    await _resetSubscription?.cancel();

    _traceSubscription = null;
    _filteredTraceSubscription = null;
    _pauseSubscription = null;
    _resumeSubscription = null;
    _resetSubscription = null;

    _disconnectAllChannels();

    onStateChanged(EmulationState.stopped);
  }

  void dispose() {
    _traceSubscription?.cancel();
    _filteredTraceSubscription?.cancel();
    _pauseSubscription?.cancel();
    _resumeSubscription?.cancel();
    _resetSubscription?.cancel();
  }

  // =========================================================================
  // PRIVATE WORKFLOW STEPS
  // =========================================================================

  void _disconnectAllChannels() {
    callGraphSource.disconnect();
    emulationController.disconnect();
    traceSource.disconnect();
  }

  Future<void> _connectEmulationController() async {
    print('Connecting emulation control channel...');
    final connected = await emulationController.connect();
    if (!connected) {
      throw EmulationException('Failed to connect emulation control channel');
    }
    print('Emulation control channel connected');
  }

  Future<void> _connectCallGraphSource() async {
    await callGraphSource.connect();
    print('Reconnected to callgraph channel');
  }

  Future<void> _applyMemoryMap(String? memoryMapPath) async {
    if (memoryMapPath == null || memoryMapPath.isEmpty) return;
    print('Applying memory map: $memoryMapPath');
    await emulationController.loadMemoryMap(memoryMapPath);
    print('Memory map applied successfully');
  }

  Future<void> _applyForcedOverrides(Map<String, HookSpec> overrides) async {
    if (overrides.isEmpty) return;
    for (final entry in overrides.entries) {
      final hookName = '${entry.key}_override';
      await emulationController.defineHook(
        hookName,
        entry.value.code,
        scope: entry.value.scope,
      );
    }
    await emulationController.mapHooks({
      for (final key in overrides.keys) key: '${key}_override',
    });
    print('Applied ${overrides.length} forced hook overrides');
  }

  /// [replContent], when given, is the project's derived platform description
  /// and is uploaded in place of the bytes at [baseImagePath]. The file at
  /// [baseImagePath] is only ever read — one `.repl` is routinely shared by
  /// several projects.
  Future<void> _loadFirmwareWithRetry(String baseImagePath, String elfPath,
      {String? replContent, List<String> endpointCommands = const []}) async {
    print('Loading firmware: $baseImagePath and $elfPath'
        '${replContent != null ? ' (derived platform)' : ''}');

    Object? lastError;
    for (var attempt = 0; attempt < maxLoadRetries; attempt++) {
      try {
        await emulationController.load(baseImagePath, elfPath,
            replContent: replContent, endpointCommands: endpointCommands);
        return;
      } catch (e) {
        lastError = e;
        print('Load failed (attempt ${attempt + 1}): $e');
        if (attempt < maxLoadRetries - 1) {
          print('Waiting ${retryDelay.inSeconds} seconds before retry...');
          await Future.delayed(retryDelay);
        }
      }
    }

    throw EmulationException(
      'Failed to load firmware after $maxLoadRetries attempts: $lastError',
    );
  }

  Future<void> _setupTraceChannels() async {
    if (!traceSource.isConnected) {
      print('Connecting trace channels...');
      await traceSource.connect();
      print('Trace channels connected: ${traceSource.isConnected}');
    }

    _traceSubscription?.cancel();
    _traceSubscription = traceSource.traceStream.listen((_) {
      // Forwarded by the orchestrator's own subscription.
    });

    _filteredTraceSubscription?.cancel();
    _filteredTraceSubscription = traceSource.filteredTraceStream.listen((_) {
      // Forwarded by the orchestrator's own subscription.
    });
  }

  Future<void> _setupLifecycleListeners() async {
    print('Setting up lifecycle event listeners...');

    _pauseSubscription?.cancel();
    _pauseSubscription = emulationController.onPaused.listen((event) {
      print('Pause event received: ${event.symbol}, user=${event.user}, unhandled=${event.unhandledAccess}');
      onStateChanged(EmulationState.paused);
      onPauseEvent(event);
    });

    _resumeSubscription?.cancel();
    _resumeSubscription = emulationController.onResumed.listen((_) {
      print('Resume event received');
      onStateChanged(EmulationState.running);
    });

    _resetSubscription?.cancel();
    _resetSubscription = emulationController.onReset.listen((_) {
      print('Reset event received');
      onStateChanged(EmulationState.stopped);
    });

    print('Lifecycle event listeners subscribed');
  }

  Future<void> _startEmulation({
    required bool pauseOnUnhandled, String? vectorTableOffset, String? startFrom,
    List<String>? endAt,
    List<String>? initCommands,
  }) async {
    print('Starting emulation...');
    await emulationController.start(
      vectorTableOffset: vectorTableOffset,
      startFrom: startFrom,
      endAt: endAt,
      initCommands: initCommands,
      pauseOnUnhandled: pauseOnUnhandled,
    );
  }

  /// Trace event streams from the underlying [TraceSource], exposed for
  /// callers that want to listen externally.
  Stream<TraceEvent> get traceEvents => traceSource.traceStream;
  Stream<TraceEvent> get filteredTraceEvents => traceSource.filteredTraceStream;
}
