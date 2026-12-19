/// Peripheral discovery, end to end: firmware in, proposed platform out.
///
/// Everything it needs is already on disk or in the running engine.
/// Decompilation comes from the artifact DB, where the Ghidra pass already
/// stored it, so discovery never re-runs Ghidra. The peripheral catalog comes
/// from the running Renode by reflection, so it describes the build actually
/// in use rather than a table someone typed.
///
/// The one thing it will not do is guess. Where the evidence leaves two
/// shipped types equally good, it says so and leaves the choice to a person.
library;

import 'dart:convert';

import '../../config/component.dart';
import '../../data/database/artifact_database.dart';
import '../../data/models/comms_assignment.dart';
import '../../data/models/platform_spec.dart';
import '../../orchestrator/comms/comms_config.dart';
import '../../orchestrator/comms/comms_session.dart';
import 'mmio_extractor.dart';
import 'peripheral_catalog.dart';
import 'peripheral_matcher.dart';
import 'repl_renderer.dart';

/// What one discovery pass found.
class DiscoveryReport {
  const DiscoveryReport({
    required this.proposals,
    required this.regions,
    required this.catalogSize,
    required this.registerableTypes,
    this.note,
  });

  final List<PeripheralProposal> proposals;
  final List<MmioRegion> regions;
  final int catalogSize;
  final int registerableTypes;

  /// Set when the pass could not run at all — no decompilation stored yet,
  /// typically. The UI shows this instead of an empty result, which would
  /// read as "this firmware has no peripherals".
  final String? note;

  bool get isEmpty => proposals.isEmpty;

  /// Proposals the evidence settled on. The rest are shown but not applied:
  /// an ambiguous proposal is a question for the user, and a `RegisterShim`
  /// is an admission that nothing fit.
  List<PeripheralProposal> get settled =>
      proposals.where((p) => !p.ambiguous && !p.isShim).toList();
}

class PeripheralDiscovery {
  const PeripheralDiscovery();

  /// Read fresh each call: the user can toggle the module without restarting,
  /// and this is a file read of a few hundred bytes.
  bool get ghidraEnabled => moduleEnabled('MODULE_GHIDRA');

  /// Runs a pass against the firmware identified by [elfHash].
  ///
  /// [monitor] runs Monitor commands against the live engine —
  /// `EmulationController.execMonitor`. [takenNames] are names already in
  /// use, so a proposal never collides with a declaration in the base
  /// `.repl`; Renode rejects the whole platform on a duplicate.
  /// [extractDecompilation], when given, is run if the artifact DB holds no
  /// decompilation for this firmware yet — it is the same Ghidra pass the
  /// call-graph source performs, and it installs Ghidra on first use.
  ///
  /// It exists because the alternative was telling the user to "run the Ghidra
  /// signature extraction first", which named no button in the app and no
  /// flag on the CLI. On a fresh clone that message was the whole experience:
  /// `resect.config` is not in the repository, so `MODULE_GHIDRA` is unset,
  /// the call graph comes from objdump, no decompilation is ever stored, and
  /// discovery refused with an instruction nobody could follow.
  Future<DiscoveryReport> run({
    required String elfHash,
    required ArtifactDatabase db,
    required Future<List<String>> Function(List<String>) monitor,
    Set<String> takenNames = const {},
    /// The project's base platform text. Used to screen out regions the board
    /// already claims; omitting it only means that screen does not run.
    String? baseRepl,
    Future<void> Function()? extractDecompilation,
  }) async {
    var rows = await db.decompilationsFor(elfHash);
    if (rows.isEmpty && extractDecompilation != null && ghidraEnabled) {
      await extractDecompilation();
      rows = await db.decompilationsFor(elfHash);
    }
    if (rows.isEmpty) {
      return DiscoveryReport(
        proposals: const [],
        regions: const [],
        catalogSize: 0,
        registerableTypes: 0,
        note: ghidraEnabled
            ? 'Ghidra produced no decompilation for this firmware, so there '
                'is no driver to read. Check the extraction in Tools ▸ System '
                'Configuration.'
            : 'Discovery reads the register map out of the firmware\'s own '
                'driver, which needs Ghidra. Turn on the Ghidra module in '
                'Tools ▸ System Configuration ▸ Modules — it installs itself '
                'and a Java runtime on first use — then load the call graph '
                'and try again.',
      );
    }
    final sources = {
      for (final r in rows) r.functionName: r.sourceText,
    };

    // The ELF's own section table says which addresses are ordinary memory.
    // Without it, flash constants and .bss globals look exactly like
    // peripheral registers — Ghidra renders every absolute global the same
    // way — and the whole firmware collapses into one meaningless region.
    final mapped = <MappedRange>[];
    final payload = await db.memoryMapPayloadFor(elfHash);
    if (payload != null) {
      for (final e in jsonDecode(payload) as List<dynamic>) {
        final m = e as Map<String, dynamic>;
        final perms = (m['permissions'] as String?) ?? '---';
        // Sections with no permissions are not loaded at runtime — symtab,
        // the ELF headers — and they all report address 0.
        if (perms.replaceAll('-', '').isEmpty) continue;
        mapped.add(MappedRange(
            (m['start'] as num).toInt(), (m['end'] as num).toInt()));
      }
    }

    final allRegions = extractRegions(sources, mapped: mapped);

    final response = await monitor([catalogQueryCommand()]);
    final catalog = parseCatalogResponse(response.join('\n'));

    // Addresses the base platform already claims. The ELF's section table is
    // not enough on its own: it describes what the image fills, not what the
    // board declares. This firmware loads 6649 bytes at 0x0 while the platform
    // registers flash as 0x0 + size 0x400000, so an access just past the end
    // of the image looked unclaimed to the section screen and became a
    // proposal at 0x1A00 — which Renode then refused with
    // `E39: ... conflicts with peripheral MappedMemory registered at
    // <0x00000000, 0x003FFFFF>`, taking the whole platform down.
    //
    // Read from the `.repl` rather than from `peripherals` on the Monitor:
    // discovery runs before any machine exists, and that command answers
    // `Select active machine first.`
    final claimed = parseBaseReplRanges(baseRepl ?? '');
    final regions = [
      for (final r in allRegions)
        if (!claimed.any((c) => r.base <= c.end && c.start <= r.base))
          r,
    ];

    final taken = Set<String>.from(takenNames);
    final proposals = <PeripheralProposal>[];
    for (final region in regions) {
      final proposal = proposeFor(region, catalog, taken: taken);
      taken.add(proposal.peripheral.name);
      proposals.add(proposal);
    }

    return DiscoveryReport(
      proposals: proposals,
      regions: regions,
      catalogSize: catalog.length,
      registerableTypes:
          catalog.where((e) => e.knownSize && e.defaultConstructible).length,
    );
  }
}


/// An address range the base platform already claims on the sysbus.
typedef RegisteredRange = ({int start, int end});

/// Pulls the claimed address ranges out of a base `.repl`.
///
/// An entry gives its base in the `@ sysbus 0x...` clause and, for memories,
/// its extent in a `size:` attribute on a following indented line:
///
/// ```
/// flash: Memory.MappedMemory @ sysbus 0x00000000
///     size: 0x400000
/// ```
///
/// Without a `size:` the extent is unknown, and the entry claims only its base
/// address — enough to stop a proposal landing exactly on top of it, and no
/// more. An entry with no `@ sysbus <addr>` clause (`Generic_UART`, the CPU)
/// claims nothing, so it is skipped rather than treated as address 0.
List<RegisteredRange> parseBaseReplRanges(String repl) {
  final entry =
      RegExp(r'^([A-Za-z_][\w.]*)\s*:.*@\s*sysbus\s+0x([0-9A-Fa-f]+)');
  final size = RegExp(r'^\s+size\s*:\s*0x([0-9A-Fa-f]+)', caseSensitive: false);

  final out = <RegisteredRange>[];
  int? pendingBase;
  void flush(int extent) {
    if (pendingBase == null) return;
    out.add((start: pendingBase!, end: pendingBase! + extent));
    pendingBase = null;
  }

  for (final line in repl.split('\n')) {
    final m = entry.firstMatch(line);
    if (m != null) {
      flush(0);
      pendingBase = int.parse(m.group(2)!, radix: 16);
      continue;
    }
    final sz = size.firstMatch(line);
    if (sz != null && pendingBase != null) {
      flush(int.parse(sz.group(1)!, radix: 16) - 1);
      continue;
    }
    // A blank line or a non-size attribute ends the entry's attribute block
    // only when the next entry starts; nothing else to do here.
  }
  flush(0);
  return out;
}

/// Gives a discovered peripheral the endpoint that makes it reachable from
/// the host, when its protocol has one.
///
/// A `.repl` only declares a peripheral. Without an endpoint there is nothing
/// to connect to, which is exactly the state the DispensingCabinet project
/// was in: a `Generic_UART` with no bus address, a socket terminal wired to
/// the host, and nothing joining the two.
PeripheralInstance withEndpoint(
  PeripheralInstance peripheral, {
  required Map<CommsClass, CommsProtocolConfig> configs,
  Set<int> takenPorts = const {},
}) {
  if (peripheral.endpoint != null) return peripheral;
  if (protocolOfType(peripheral.type) != CommsClass.uart) return peripheral;
  const protocol = CommsClass.uart;
  final base = configs[protocol]?.port ?? defaultPort(protocol);
  return peripheral.copyWith(
    endpoint: SocketBridgeEndpoint(
      port: _freePort(base, takenPorts),
      bridgeName: '${peripheral.name}_term',
    ),
  );
}

/// The configured port, or the next one up if it is already spoken for.
///
/// Every UART used to get the configured port verbatim, so a platform with
/// two of them produced two peripherals bound to the same port and
/// `deriveEndpointCommands` refused to render it at all — a two-UART board
/// could not be materialized. The configured value is the base; the rest
/// follow it.
int _freePort(int base, Set<int> taken) {
  var port = base;
  while (taken.contains(port)) {
    port++;
  }
  return port;
}

/// Gives each of [peripherals] an endpoint, keeping their ports distinct and
/// clear of any the platform already uses.
List<PeripheralInstance> withEndpoints(
  Iterable<PeripheralInstance> peripherals, {
  required Map<CommsClass, CommsProtocolConfig> configs,
  PlatformSpec? existing,
}) {
  final taken = <int>{
    for (final p in existing?.peripherals ?? const <PeripheralInstance>[])
      if (p.endpoint case final SocketBridgeEndpoint e) e.port,
  };
  final out = <PeripheralInstance>[];
  for (final p in peripherals) {
    final withIt = withEndpoint(p, configs: configs, takenPorts: taken);
    if (withIt.endpoint case final SocketBridgeEndpoint e) taken.add(e.port);
    out.add(withIt);
  }
  return out;
}

/// Moves [protocol]'s peripherals onto ports starting at [base].
///
/// The configured port used to be a seed consumed once, when a peripheral was
/// first accepted; after that the peripheral owned its port and editing the
/// setting moved nothing, while the panel went on showing the edited value.
/// This is what makes the setting mean what it says.
///
/// Ports held by peripherals of *other* protocols are stepped over, in the
/// same order and by the same rule as [withEndpoints], so a two-UART board
/// lands on `base` and `base + 1`. Duplicates matter: `deriveEndpointCommands`
/// refuses a platform that has any.
///
/// Peripherals without a socket endpoint are returned untouched — there is no
/// port to move. Nothing else about the platform changes, and in particular
/// the rendered `.repl` does not need regenerating: ports are not part of it
/// (see `repl_renderer.dart`), they reach Renode as Monitor commands derived
/// from this model at boot.
PlatformSpec rebaseEndpointPorts(
  PlatformSpec platform,
  CommsClass protocol,
  int base,
) {
  bool movable(PeripheralInstance p) =>
      protocolOfType(p.type) == protocol && p.endpoint is SocketBridgeEndpoint;

  if (!platform.peripherals.any(movable)) return platform;

  final taken = <int>{
    for (final p in platform.peripherals)
      if (!movable(p))
        if (p.endpoint case final SocketBridgeEndpoint e) e.port,
  };

  return platform.copyWith(
    peripherals: [
      for (final p in platform.peripherals)
        if (!movable(p))
          p
        else
          p.copyWith(
            endpoint: switch (p.endpoint) {
              final SocketBridgeEndpoint e => () {
                  final port = _freePort(base, taken);
                  taken.add(port);
                  return SocketBridgeEndpoint(
                    port: port,
                    bridgeName: e.bridgeName,
                    flushOnConnect: e.flushOnConnect,
                  );
                }(),
              _ => p.endpoint,
            },
          ),
    ],
  );
}

/// Adds [peripherals] to [platform], refusing any name the base `.repl` or an
/// existing peripheral already uses.
PlatformSpec acceptInto({
  required PlatformSpec platform,
  required Iterable<PeripheralInstance> peripherals,
  required String baseRepl,
}) {
  final taken = baseReplNames(baseRepl)
    ..addAll(platform.peripherals.map((p) => p.name));
  final added = <PeripheralInstance>[];
  for (final p in peripherals) {
    if (taken.contains(p.name)) continue;
    taken.add(p.name);
    added.add(p);
  }
  return platform.copyWith(
    peripherals: [...platform.peripherals, ...added],
  );
}
