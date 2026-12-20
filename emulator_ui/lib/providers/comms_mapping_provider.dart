import 'dart:async';
import 'dart:io';

import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/emulator.dart';
import 'package:emulator_orchestrator/data/models/hook_binding.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/data/models/synthesis_manifest.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_session.dart';
import 'package:emulator_orchestrator/services/comms/forwarding_target.dart';
import 'package:emulator_orchestrator/services/comms/mapping_validator.dart';
import 'package:emulator_orchestrator/services/hooks/hook_binding_seeder.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_discovery.dart';
import 'package:emulator_orchestrator/services/platform/platform_materializer.dart';
import 'package:emulator_orchestrator/services/platform/repl_renderer.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../presentation/screens/synthesize/synthesis_controller.dart';
import 'app_providers.dart';
import 'comms_bus_provider.dart';
import 'comms_config_providers.dart';
import 'peripheral_discovery_provider.dart';

/// How a bus is served.
enum CommsStrategy {
  /// Add the peripheral discovery matched, at the address the firmware's own
  /// driver writes to, and let that driver run untouched.
  modelled,

  /// Hook the driver's entry points and hand their payload to one of the
  /// fork's register-less generic devices. The driver does not run.
  forwarded,
}

/// The outcome of the last mapping action, and which bus it was about.
///
/// [protocol] exists because the Comms tab shows one bus at a time off a
/// single controller: without it, an error from SPI stayed on screen when the
/// user switched to UART, reading as a statement about UART.
sealed class CommsMappingState {
  const CommsMappingState(this.protocol);

  /// Null only for [CommsMappingIdle], which is about no bus in particular.
  final CommsClass? protocol;
}

class CommsMappingIdle extends CommsMappingState {
  const CommsMappingIdle() : super(null);
}

class CommsMappingRunning extends CommsMappingState {
  final String message;
  final int done;
  final int total;
  const CommsMappingRunning(
    super.protocol,
    this.message, {
    this.done = 0,
    this.total = 0,
  });
}

class CommsMappingDone extends CommsMappingState {
  final String summary;
  const CommsMappingDone(super.protocol, this.summary);
}

class CommsMappingFailed extends CommsMappingState {
  final String reason;
  const CommsMappingFailed(super.protocol, this.reason);
}

/// Carries out the comms mapping the user chose for one bus.
///
/// Both strategies land here rather than in two places, because the choice
/// between them is the whole point: a modeled peripheral is better evidence
/// when Renode has the part, and forwarding is the only option when it does
/// not. Neither happens on its own — a mapping costs either a platform change
/// or a model call, and both are the user's to ask for.
class CommsMappingController extends StateNotifier<CommsMappingState> {
  CommsMappingController(this._ref) : super(const CommsMappingIdle());

  final Ref _ref;

  /// Add what discovery matched for [protocol] and leave the driver running.
  ///
  /// Runs discovery first if it has not run. Only settled proposals are
  /// applied: an ambiguous match is a question, not an answer.
  Future<void> modelled(CommsClass protocol) async {
    final discovery = _ref.read(peripheralDiscoveryProvider.notifier);
    if (_ref.read(peripheralDiscoveryProvider) is! DiscoveryDone) {
      state = CommsMappingRunning(protocol, 'Reading the firmware’s driver…');
      await discovery.run();
    }
    final result = _ref.read(peripheralDiscoveryProvider);
    if (result is DiscoveryFailed) {
      state = CommsMappingFailed(protocol, result.message);
      return;
    }
    if (result is! DiscoveryDone) {
      state = CommsMappingFailed(
        protocol,
        'Discovery did not produce a result.',
      );
      return;
    }
    final matched = result.report.settled
        .where((p) => protocolOfType(p.peripheral.type) == protocol)
        .map((p) => p.peripheral)
        .toList();
    if (matched.isEmpty) {
      state = CommsMappingFailed(
        protocol,
        'Nothing in the running Renode matched this firmware’s '
        '${protocol.name.toUpperCase()} registers. Forwarding is the option '
        'that does not depend on the part being modeled.',
      );
      return;
    }
    discovery.accept(matched);
    state = CommsMappingDone(
      protocol,
      'Added ${matched.map((p) => p.type.split('.').last).join(', ')}. '
      'The firmware’s own driver runs against it.',
    );
  }

  /// Hook [protocol]'s driver functions onto a generic device.
  ///
  /// Adds the device if the platform has none, then authors one hook per
  /// comms function that does not already have one. Each hook is a model
  /// call, which is why this is a button and not something that happens when
  /// a project opens.
  Future<void> forward(CommsClass protocol) async {
    final emulator = _ref.read(currentEmulatorProvider);
    if (emulator == null) {
      state = CommsMappingFailed(protocol, 'No project is open.');
      return;
    }
    final elfPath = emulator.elfFilePath;
    if (elfPath == null || elfPath.isEmpty) {
      state = CommsMappingFailed(protocol, 'This project has no firmware set.');
      return;
    }

    state = CommsMappingRunning(protocol, 'Preparing…');
    final String elfHash;
    try {
      elfHash = await _ref
          .read(artifactLibraryServiceProvider)
          .hashElfFile(elfPath);
    } catch (e) {
      state = CommsMappingFailed(protocol, 'Could not read the firmware: $e');
      return;
    }

    final target = _ensureDevice(protocol);
    if (target == null) {
      state = CommsMappingFailed(
        protocol,
        'There is no generic device for ${protocol.name.toUpperCase()} in '
        'this Renode build. UART is the one that exists today.',
      );
      return;
    }

    // A function the rule engine stubbed at project open counts as unmapped
    // here. Its binding says "return 0", which on a bus the user has just
    // chosen to forward is a wire that carries nothing — the mapping replaces
    // it. Only a binding that already points at a device is left alone.
    final wanted = <String>{
      for (final e in emulator.commsAssignments.entries)
        if (e.value.protocol == protocol &&
            emulator.hookBindings[e.key]?.targetInstance == null)
          e.key,
    };
    if (wanted.isEmpty) {
      state = CommsMappingDone(
        protocol,
        'Every function on this bus already has a mapping.',
      );
      return;
    }

    final generator = _ref.read(llmHookGeneratorProvider);
    if (generator == null) {
      state = CommsMappingFailed(
        protocol,
        'The hook author is not available — open a project with a RAG index '
        'built, and check the model in System Configuration.',
      );
      return;
    }
    final model = _ref.read(llmClientProvider).model;

    // Confine the pass to the symbols the button names. Without this the
    // seeder would also run the rule classifier over every other function in
    // the firmware, which is project-open's job, not this button's.
    final everySymbol =
        emulator.cachedCallGraph?.symbols.keys.toSet() ??
        emulator.commsAssignments.keys.toSet();
    final skip = {...everySymbol, ...emulator.hookBindings.keys}
      ..removeAll(wanted);

    var done = 0;
    state = CommsMappingRunning(
      protocol,
      'Writing the first of ${wanted.length} hooks…',
      total: wanted.length,
    );

    final seeder = HookBindingSeeder(
      artifactDb: _ref.read(artifactDatabaseProvider),
    );
    final SeedOutcome outcome;
    try {
      outcome = await seeder.seedBindingsForElf(
        elfHash: elfHash,
        skipSymbols: skip,
        commsAssignments: {
          for (final s in wanted) s: emulator.commsAssignments[s]!,
        },
        forwardTargets: {protocol: target},
        author:
            ({
              required symbol,
              required signature,
              required decompilation,
              required target,
            }) async {
              state = CommsMappingRunning(
                protocol,
                'Writing the hook for $symbol…',
                done: done,
                total: wanted.length,
              );
              final body = StringBuffer();
              try {
                await for (final chunk in generator.generate(
                  userPrompt:
                      'Write the hook that carries $symbol’s payload to '
                      '${target.peripheralPath}.',
                  targetSymbol: symbol,
                  elfHash: elfHash,
                  signature: signature,
                  forwardTo: target,
                  // What discovery saw this function do, when it has run.
                  // The decompilation is the primary evidence; this
                  // corroborates the direction and says which offset
                  // carries the payload.
                  mmioRegions: emulator.mmioRegions,
                )) {
                  body.write(chunk);
                }
              } catch (e) {
                debugPrint(
                  '[commsMapping] authorship failed for "$symbol": $e',
                );
                return null;
              }
              done++;
              final text = body.toString().trim();
              if (text.isEmpty) return null;
              return AuthoredForwardingHook(
                body: text,
                provenance: 'comms:llm:$model',
              );
            },
      );
    } catch (e) {
      state = CommsMappingFailed(protocol, '$e');
      return;
    }

    _applyOutcome(outcome);
    final mapped = outcome.bindings.length;
    state = CommsMappingDone(
      protocol,
      mapped == wanted.length
          ? 'Mapped $mapped function${mapped == 1 ? '' : 's'} onto '
                '${target.peripheralPath}.'
          : 'Mapped $mapped of ${wanted.length}. The rest came back empty and '
                'were left unmapped rather than stubbed.',
    );
  }

  /// The generic device for [protocol], adding one to the platform if the
  /// project has none. Null when this Renode build has no generic device for
  /// that bus.
  ForwardingTarget? _ensureDevice(CommsClass protocol) {
    final emulator = _ref.read(currentEmulatorProvider)!;
    final existing = forwardingTargetsIn(emulator.platform)[protocol];
    if (existing != null) return existing;
    if (protocol != CommsClass.uart) return null;

    final taken = {
      ...baseReplNames(_baseRepl(emulator)),
      ...emulator.platform.peripherals.map((p) => p.name),
    };
    var name = 'uart_generic';
    var n = 1;
    while (taken.contains(name)) {
      name = 'uart_generic$n';
      n++;
    }

    final device = withEndpoints([
      PeripheralInstance(
        name: name,
        type: 'UART.Generic_UART',
        // Attached to the bus but at no address: these devices cannot be
        // given one, which is why a hook has to reach them instead of the
        // firmware's driver.
        attachment: const PeripheralAttachment(),
        origin: PeripheralOrigin.userAuthored,
      ),
    ], existing: emulator.platform);

    final base = _baseRepl(emulator);
    final platform = acceptInto(
      platform: emulator.platform,
      peripherals: device,
      baseRepl: base,
    );
    _ref.read(currentEmulatorProvider.notifier).state = storeRenderedPlatform(
      emulator: emulator.copyWith(platform: platform),
      baseReplText: base,
    );
    _ref.read(emulatorDirtyProvider.notifier).state = true;
    return forwardingTargetsIn(platform)[protocol];
  }

  /// Write the bindings and the claims the hooks made back onto the project.
  void _applyOutcome(SeedOutcome outcome) {
    if (outcome.isEmpty) return;
    final emulator = _ref.read(currentEmulatorProvider);
    if (emulator == null) return;

    final bindings = Map<String, HookBinding>.from(emulator.hookBindings)
      ..addAll(outcome.bindings);
    final assignments = Map<String, CommsAssignment>.from(
      emulator.commsAssignments,
    );
    for (final entry in outcome.claims.entries) {
      final current = assignments[entry.key];
      if (current == null) continue;
      assignments[entry.key] = current.copyWith(
        direction: entry.value.direction,
        emptyContract: entry.value.emptyContract,
        provenance: CommsProvenance.llm,
      );
    }

    _ref.read(currentEmulatorProvider.notifier).state = emulator.copyWith(
      hookBindings: bindings,
      commsAssignments: assignments,
    );
    _ref.read(hookBindingsProvider.notifier).state = bindings;
    _ref.read(emulatorDirtyProvider.notifier).state = true;
  }

  /// Read-only input: this learns which declaration names the board already
  /// uses, because Renode rejects a whole platform on a duplicate name.
  static String _baseRepl(Emulator emulator) {
    final path = emulator.baseImagePath;
    if (path == null || path.isEmpty) return '';
    final file = File(path);
    return file.existsSync() ? file.readAsStringSync() : '';
  }

  /// Run the firmware once with an echo device on the far end, and judge
  /// each mapping on what actually happened.
  ///
  /// This is what moves a mapping off `untested`. Two things are being
  /// watched: whether bytes reach the device at all, which no amount of
  /// plausible-looking Python can fake, and whether the firmware keeps going
  /// when there is nothing to read — the empty-receive contract, whose
  /// failure is otherwise completely silent.
  ///
  /// It drives the ordinary synthesis path rather than a private one, so
  /// what is checked is what a real run does.
  Future<void> validate(CommsClass protocol) async {
    final emulator = _ref.read(currentEmulatorProvider);
    if (emulator == null) {
      state = CommsMappingFailed(protocol, 'No project is open.');
      return;
    }
    final target = forwardingTargetsIn(emulator.platform)[protocol];
    if (target == null) {
      state = CommsMappingFailed(
        protocol,
        'This bus is not forwarded, so there is no mapping to check.',
      );
      return;
    }
    final mapped = {
      for (final e in emulator.hookBindings.entries)
        if (e.value.targetInstance == target.peripheralPath) e.key: e.value,
    };
    if (mapped.isEmpty) {
      state = CommsMappingFailed(
        protocol,
        'Nothing is mapped on this bus yet.',
      );
      return;
    }

    // An echo device on the far end for the duration. Put through the
    // ordinary config so the run attaches it the way any run would.
    final peripheral = target.peripheralPath.split('.').last;
    final configs = _ref.read(commsDeviceConfigProvider);
    final before = configs[peripheral];
    _ref.read(commsDeviceConfigProvider.notifier).state = {
      ...configs,
      peripheral: (before ?? defaultDeviceConfig).copyWith(
        handler: CommsDeviceHandlerKind.echo,
        attached: true,
      ),
    };

    // What the device received. The link is made part-way through the run —
    // the endpoint only exists once the machine is up — so this watches for
    // it to appear rather than reaching for it up front.
    final received = <int>[];
    final links = _ref.read(commsLinkServiceProvider);
    final watched = <String>{};
    final byteSubs = <StreamSubscription<List<int>>>[];
    final linkSub = links.changes.listen((current) {
      for (final link in current) {
        if (link.peripheral != peripheral) continue;
        if (!watched.add(link.peripheral)) continue;
        byteSubs.add(link.bytes.listen(received.addAll));
      }
    });

    state = CommsMappingRunning(
      protocol,
      'Running the firmware with an echo '
      'device on the far end…',
    );

    RoundTripObservation observation;
    try {
      await _ref
          .read(synthesisControllerProvider)
          .startSynthesis(emulator, persistResolvedHooks: false);
      final result = _ref.read(synthesisResultProvider);
      observation = RoundTripObservation(
        received: received,
        executed: _ref.read(executedSymbolsProvider),
        // "Kept going" rather than "succeeded": a run that ends on the
        // iteration cap still shows the firmware making progress, which is
        // what the empty-receive check is actually asking about.
        completed:
            result != null &&
            result.terminationReason !=
                SynthesisTerminationReason.commsMappingFailed,
      );
    } catch (e) {
      observation = RoundTripObservation(error: '$e');
    } finally {
      await linkSub.cancel();
      for (final s in byteSubs) {
        await s.cancel();
      }
      // Put the user's own choice back. The echo device was borrowed for
      // the check, not configured.
      final after = {..._ref.read(commsDeviceConfigProvider)};
      if (before == null) {
        after.remove(peripheral);
      } else {
        after[peripheral] = before;
      }
      _ref.read(commsDeviceConfigProvider.notifier).state = after;
    }

    final checks = judgeRoundTrip(
      observation: observation,
      assignments: emulator.commsAssignments,
      bindings: mapped,
      target: target,
    );
    final current = _ref.read(currentEmulatorProvider);
    if (current != null) {
      final updated = applyChecks(
        bindings: current.hookBindings,
        checks: checks,
        at: DateTime.now(),
      );
      _ref.read(currentEmulatorProvider.notifier).state = current.copyWith(
        hookBindings: updated,
      );
      _ref.read(hookBindingsProvider.notifier).state = updated;
      _ref.read(emulatorDirtyProvider.notifier).state = true;
    }

    final passed = checks.values
        .where((c) => c.result == MappingValidation.passed)
        .length;
    final failed = checks.values
        .where((c) => c.result == MappingValidation.failed)
        .length;
    state = CommsMappingDone(
      protocol,
      '$passed passed, $failed failed, '
      '${checks.length - passed - failed} still untested.',
    );
  }

  /// Stop serving [protocol] the way it is served now.
  ///
  /// Leaves what the other strategy needs and, when asked, removes what this
  /// one leaves behind: the generic device and its hooks, or the matched
  /// peripherals. Removal is off by default because an authored hook took
  /// minutes of a model's time and a click should not be able to throw it
  /// away silently.
  void switchAway(CommsClass protocol, {bool removeLeftovers = false}) {
    final emulator = _ref.read(currentEmulatorProvider);
    if (emulator == null) return;
    final current = strategiesIn(emulator.platform, protocol);
    if (current.isEmpty) return;

    var platform = emulator.platform;
    var bindings = emulator.hookBindings;
    var devices = emulator.commsDevices;

    if (removeLeftovers) {
      final drop = <String>{
        if (current.forwarded case final target?)
          target.peripheralPath.split('.').last,
        for (final p in current.modelled) p.name,
      };
      platform = platform.copyWith(
        peripherals: [
          for (final p in platform.peripherals)
            if (!drop.contains(p.name)) p,
        ],
      );
      devices = {
        for (final e in devices.entries)
          if (!drop.contains(e.key)) e.key: e.value,
      };
      if (current.forwarded case final target?) {
        bindings = {
          for (final e in bindings.entries)
            if (e.value.targetInstance != target.peripheralPath) e.key: e.value,
        };
      }
    }

    _ref.read(currentEmulatorProvider.notifier).state = emulator.copyWith(
      platform: platform,
      hookBindings: bindings,
      commsDevices: devices,
    );
    _ref.read(hookBindingsProvider.notifier).state = bindings;
    _ref.read(commsDeviceConfigProvider.notifier).state = devices;
    _ref.read(emulatorDirtyProvider.notifier).state = true;
    state = CommsMappingDone(
      protocol,
      removeLeftovers
          ? 'Removed what the old strategy left behind.'
          : 'Left the old strategy in place. It is bypassed, not removed.',
    );
  }

  void reset() => state = const CommsMappingIdle();
}

final commsMappingProvider =
    StateNotifierProvider<CommsMappingController, CommsMappingState>(
      CommsMappingController.new,
    );
