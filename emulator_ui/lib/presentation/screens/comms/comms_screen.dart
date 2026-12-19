import 'package:emulator_orchestrator/data/models/call_graph.dart';
import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_session.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_discovery.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_matcher.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme.dart';
import '../../../providers/app_providers.dart';
import '../../../providers/comms_bus_provider.dart';
import '../../../providers/comms_config_providers.dart';
import '../../../providers/peripheral_discovery_provider.dart';
import '../../../providers/uart_terminal_provider.dart';
import 'peripheral_terminal.dart';

/// COMMS tab — bus endpoint workspace.
///
/// Layout (mirrors the Call Graph toolbar pattern for the class selector):
/// - Top bar with a class-selector dropdown (i2c / spi / uart / unclassified).
/// - Two-pane main area:
///   - Left: functions assigned to the selected class, which the user can
///     reassign. The classification no longer drives hooks; it says which
///     firmware routines drive which bus.
///   - Right: endpoint config (TCP port + host device + Attach) and a wiring
///     readout. Hidden for `unclassified` since that bucket has no protocol.
///
/// Bus-hook application and the UDP server lifecycle live in B3/B4 — for
/// this slice the Virtualize toggle records intent but does not yet apply
/// hooks or start a server.
class CommsScreen extends ConsumerWidget {
  const CommsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final emulator = ref.watch(currentEmulatorProvider);
    final assignments = emulator?.commsAssignments ?? const {};

    if (emulator == null) {
      return const _EmptyState(
        message: 'Open a project to use the Comms workspace.',
      );
    }
    if (assignments.isEmpty) {
      return const _EmptyState(
        message:
            'No comms functions detected yet. Load a call graph; classification '
            'runs at call-graph construction time.',
      );
    }

    final selected = ref.watch(selectedCommsClassProvider);
    final showRightPane = selected != CommsClass.unclassified;

    return Column(
      children: [
        _ClassSelectorBar(selected: selected, assignments: assignments),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                flex: showRightPane ? 3 : 1,
                child: _FunctionsPane(selected: selected, assignments: assignments),
              ),
              if (showRightPane) ...[
                const VerticalDivider(width: 1, color: AppTheme.border),
                Expanded(
                  flex: 2,
                  child: _PythonInterfacePane(selected: selected),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _ClassSelectorBar extends ConsumerWidget {
  final CommsClass selected;
  final Map<String, CommsAssignment> assignments;
  const _ClassSelectorBar({required this.selected, required this.assignments});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final counts = <CommsClass, int>{
      for (final c in CommsClass.values) c: 0,
    };
    for (final a in assignments.values) {
      counts[a.protocol] = (counts[a.protocol] ?? 0) + 1;
    }

    return Container(
      height: 44,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: const BoxDecoration(
        color: AppTheme.bgChrome,
        border: Border(bottom: BorderSide(color: AppTheme.border)),
      ),
      child: Row(
        children: [
          const Icon(Icons.cable_outlined, size: 16, color: AppTheme.textMuted),
          const SizedBox(width: 10),
          const Text(
            'Class:',
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
          ),
          const SizedBox(width: 8),
          DropdownButtonHideUnderline(
            child: DropdownButton<CommsClass>(
              value: selected,
              dropdownColor: AppTheme.bgPanel,
              style: const TextStyle(color: AppTheme.textPrimary, fontSize: 12),
              items: [
                for (final c in CommsClass.values)
                  DropdownMenuItem(
                    value: c,
                    child: Text('${_classLabel(c)}  (${counts[c]})'),
                  ),
              ],
              onChanged: (v) {
                if (v != null) {
                  ref.read(selectedCommsClassProvider.notifier).state = v;
                }
              },
            ),
          ),
          const Spacer(),
          Text(
            '${assignments.length} comms function${assignments.length == 1 ? '' : 's'} total',
            style: const TextStyle(color: AppTheme.textMuted, fontSize: 11),
          ),
        ],
      ),
    );
  }
}

class _FunctionsPane extends ConsumerWidget {
  final CommsClass selected;
  final Map<String, CommsAssignment> assignments;
  const _FunctionsPane({required this.selected, required this.assignments});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final graph = ref.watch(callgraphProvider).valueOrNull;
    if (graph == null) {
      return const _EmptyState(message: 'Call graph not loaded yet.');
    }

    final collapsed = ref.watch(collapsedCommsSymbolsProvider)[selected]
        ?? const <String>{};
    final tree = _buildCommsTree(
      graph: graph,
      assignments: assignments,
      selected: selected,
      collapsed: collapsed,
    );

    if (tree.isEmpty) {
      return _EmptyState(
        message: 'No functions in ${_classLabel(selected)}.',
      );
    }

    return Container(
      color: AppTheme.bgCanvas,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(vertical: 8),
        itemCount: tree.length,
        separatorBuilder: (_, _) =>
            const Divider(height: 1, color: AppTheme.border),
        itemBuilder: (context, i) => _TreeRow(entry: tree[i]),
      ),
    );
  }
}

/// One row in the hierarchical functions list — either a top-level comms
/// function or one called by another in-class comms function (indented).
class _TreeEntry {
  final String symbol;
  final CommsAssignment assignment;

  /// Depth in the in-class call tree (0 for roots).
  final int depth;

  /// True for the second-and-subsequent appearances of [symbol] in the
  /// flattened tree (functions with multiple in-class parents appear under
  /// each, per the design). The first appearance is the "canonical" one.
  final bool isRepeat;

  /// Whether this node has in-class children (drives chevron rendering).
  final bool hasChildren;

  /// Whether this node's subtree is currently collapsed in the UI.
  final bool isCollapsed;

  const _TreeEntry({
    required this.symbol,
    required this.assignment,
    required this.depth,
    required this.isRepeat,
    required this.hasChildren,
    required this.isCollapsed,
  });
}

/// Build the in-class call tree for [selected] as a flat depth-first list.
///
/// Construction:
/// - Members = symbols whose `commsAssignments[sym].protocol == selected`.
/// - In-class children of a member = its `calledSymbols` keys that are also
///   members. Cycles are broken via a per-path visited set.
/// - Roots = members with no in-class parent. If a cycle exists between
///   members and there's no external entry, leftover members are emitted
///   as additional roots after the main pass.
/// - A symbol with multiple in-class parents appears under each — its
///   second-and-subsequent appearances carry `isRepeat = true` for the UI
///   to mark visually. The underlying state for all instances is one entry
///   in `commsAssignments`, so a mapping change on any instance propagates
///   automatically when the widget tree rebuilds.
List<_TreeEntry> _buildCommsTree({
  required CallGraph graph,
  required Map<String, CommsAssignment> assignments,
  required CommsClass selected,
  required Set<String> collapsed,
}) {
  final inClass = <String>{
    for (final e in assignments.entries)
      if (e.value.protocol == selected) e.key,
  };
  if (inClass.isEmpty) return const [];

  // Which in-class symbols have at least one in-class parent? (Reverse-edge
  // scan: for each in-class symbol that's a *caller*, mark its in-class
  // callees as having a parent.)
  final hasInClassParent = <String>{};
  for (final caller in inClass) {
    final callerSym = graph.symbols[caller];
    if (callerSym == null) continue;
    for (final callee in callerSym.calledSymbols.keys) {
      if (callee != caller && inClass.contains(callee)) {
        hasInClassParent.add(callee);
      }
    }
  }

  final roots = inClass.difference(hasInClassParent).toList()..sort();
  final out = <_TreeEntry>[];
  final seen = <String>{};

  void emit(String symbol, int depth, Set<String> path) {
    final isRepeat = seen.contains(symbol);
    seen.add(symbol);
    final sym = graph.symbols[symbol];
    final children = sym == null
        ? const <String>[]
        : (sym.calledSymbols.keys
            .where((c) =>
                c != symbol && inClass.contains(c) && !path.contains(c))
            .toList()
          ..sort());
    final hasChildren = children.isNotEmpty;
    final isCollapsed = hasChildren && collapsed.contains(symbol);
    out.add(_TreeEntry(
      symbol: symbol,
      assignment: assignments[symbol]!,
      depth: depth,
      isRepeat: isRepeat,
      hasChildren: hasChildren,
      isCollapsed: isCollapsed,
    ));
    if (isCollapsed) return;
    for (final c in children) {
      emit(c, depth + 1, {...path, c});
    }
  }

  for (final r in roots) {
    emit(r, 0, {r});
  }
  // Fallback: in-class cycle with no external entry — emit any unseen members
  // as roots so they still show up.
  for (final s in inClass.toList()..sort()) {
    if (!seen.contains(s)) emit(s, 0, {s});
  }

  return out;
}

class _TreeRow extends ConsumerWidget {
  final _TreeEntry entry;
  const _TreeRow({required this.entry});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final indent = entry.depth * 18.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(16 + indent, 10, 16, 10),
      child: Row(
        children: [
          if (entry.hasChildren)
            InkWell(
              onTap: () => _toggleCollapsed(
                ref,
                entry.assignment.protocol,
                entry.symbol,
              ),
              borderRadius: BorderRadius.circular(2),
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(
                  entry.isCollapsed
                      ? Icons.chevron_right
                      : Icons.expand_more,
                  size: 16,
                  color: AppTheme.textPrimary,
                ),
              ),
            )
          else
            const SizedBox(width: 20),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              entry.symbol,
              style: TextStyle(
                color: entry.isRepeat
                    ? AppTheme.textMuted
                    : AppTheme.textPrimary,
                fontSize: 12,
                fontFamily: 'monospace',
                fontStyle:
                    entry.isRepeat ? FontStyle.italic : FontStyle.normal,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (entry.isRepeat) ...[
            const SizedBox(width: 6),
            const Tooltip(
              message: 'Listed again — same function as earlier in the tree. '
                  'Mapping is shared across all instances.',
              child: Icon(Icons.link, size: 14, color: AppTheme.textMuted),
            ),
          ],
          const SizedBox(width: 12),
          _ReassignButton(
            symbol: entry.symbol,
            currentClass: entry.assignment.protocol,
          ),
        ],
      ),
    );
  }
}

class _ReassignButton extends ConsumerWidget {
  final String symbol;
  final CommsClass currentClass;
  const _ReassignButton(
      {required this.symbol, required this.currentClass});

  @override
  Widget build(BuildContext context, WidgetRef ref) =>
      PopupMenuButton<CommsClass>(
        icon: const Icon(Icons.swap_horiz, size: 16, color: AppTheme.textMuted),
        tooltip: 'Reassign to class',
        color: AppTheme.bgPanel,
        itemBuilder: (context) => [
          for (final c in CommsClass.values)
            if (c != currentClass)
              PopupMenuItem(
                value: c,
                child: Text(
                  _classLabel(c),
                  style: const TextStyle(
                      color: AppTheme.textPrimary, fontSize: 12),
                ),
              ),
        ],
        onSelected: (newClass) {
          final current =
              ref.read(currentEmulatorProvider)?.commsAssignments[symbol];
          if (current == null) return;
          _updateAssignment(ref, symbol, CommsAssignment(protocol: newClass));
        },
      );
}

/// Endpoint configuration for the selected protocol, plus a wiring readout.
///
/// This used to be the "Python interface" pane: a UDP port and a device
/// handler for the forwarding hooks that replaced the firmware's driver.
/// There are no forwarding hooks. The firmware's own driver runs against a
/// modeled peripheral, Renode opens a socket terminal for it, and the only
/// choice left here is whether Resect connects a host-side device to the far
/// end of that terminal, and which one.
class _PythonInterfacePane extends ConsumerWidget {
  final CommsClass selected;
  const _PythonInterfacePane({required this.selected});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final configs = ref.watch(commsProtocolConfigProvider);
    final config = configs[selected] ??
        CommsProtocolConfig(port: defaultPort(selected));
    final emulator = ref.watch(currentEmulatorProvider);
    final assignments = emulator?.commsAssignments ?? const {};
    final links = ref.watch(commsLinkServiceProvider);

    final symbolCount =
        assignments.values.where((a) => a.protocol == selected).length;

    // Peripherals in the project's platform that speak this protocol, and
    // whether each actually has an endpoint Resect could connect to.
    final peripherals = <PeripheralInstance>[
      for (final p
          in emulator?.platform.peripherals ?? const <PeripheralInstance>[])
        if (protocolOfType(p.type) == selected) p,
    ];

    return Container(
      color: AppTheme.bgPanel,
      padding: const EdgeInsets.all(20),
      child: ListView(
        children: [
          Text(
            'ENDPOINT — ${_classLabel(selected).toUpperCase()}',
            style: const TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 11,
              fontWeight: FontWeight.w600,
              letterSpacing: 2,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            "$symbolCount function${symbolCount == 1 ? '' : 's'} in this "
            "class drive the firmware's own ${_classLabel(selected)} driver. "
            'Resect does not replace them — it can attach a device to the '
            "other end of the peripheral's endpoint.",
            style: const TextStyle(
                color: AppTheme.textMuted, fontSize: 11, height: 1.4),
          ),
          const SizedBox(height: 24),
          _ConfigField(
            label: 'TCP port',
            child: _PortField(
              key: ValueKey('port-$selected'),
              protocol: selected,
              config: config,
            ),
          ),
          const SizedBox(height: 16),
          _ConfigField(
            label: 'Host device',
            child: DropdownButtonHideUnderline(
              child: DropdownButton<CommsDeviceHandlerKind>(
                value: config.handler,
                dropdownColor: AppTheme.bgPanel,
                style: const TextStyle(
                    color: AppTheme.textPrimary, fontSize: 12),
                items: [
                  for (final h in CommsDeviceHandlerKind.values)
                    DropdownMenuItem(value: h, child: Text(h.label)),
                ],
                onChanged: (v) {
                  if (v == null) return;
                  _updateConfig(ref, selected, config.copyWith(handler: v));
                },
              ),
            ),
          ),
          if (config.handler == CommsDeviceHandlerKind.scripted) ...[
            const SizedBox(height: 16),
            _RepliesEditor(
              key: ValueKey('replies-$selected'),
              protocol: selected,
              config: config,
            ),
          ],
          const SizedBox(height: 24),
          Row(
            children: [
              Switch(
                value: config.attached,
                onChanged: (v) =>
                    _updateConfig(ref, selected, config.copyWith(attached: v)),
              ),
              const SizedBox(width: 8),
              Text(
                'Attach a host device to ${_classLabel(selected)}',
                style: const TextStyle(
                    color: AppTheme.textPrimary, fontSize: 12),
              ),
            ],
          ),
          const SizedBox(height: 12),
          _WiringPanel(
            protocol: selected,
            config: config,
            peripherals: peripherals,
            links: links,
          ),
          const SizedBox(height: 20),
          const _DiscoverySection(),
          for (final p in peripherals)
            if (protocolOfType(p.type) == CommsClass.uart) ...[
              const SizedBox(height: 20),
              const Text(
                'TERMINAL',
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 2,
                ),
              ),
              const SizedBox(height: 8),
              // Same buffer the Synthesize rail shows — one wire, one
              // scrollback, rather than two half-histories of it.
              PeripheralTerminal(
                buffer: ref
                    .read(uartTerminalControllerProvider)
                    .bufferFor(p.name),
                outputHeight: 220,
              ),
            ],
        ],
      ),
    );
  }
}

/// Runs peripheral discovery and offers what it found.
///
/// Discovery reads the firmware's own driver — the register map is written
/// out in it — and matches what it touches against the peripheral types the
/// running Renode actually ships. Nothing is applied until the user says so.
class _DiscoverySection extends ConsumerWidget {
  const _DiscoverySection();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(peripheralDiscoveryProvider);
    final controller = ref.read(peripheralDiscoveryProvider.notifier);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'DISCOVERY',
              style: TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 2,
              ),
            ),
            const Spacer(),
            if (state is DiscoveryRunning)
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              OutlinedButton(
                onPressed: controller.run,
                child: const Text('Find peripherals',
                    style: TextStyle(fontSize: 11)),
              ),
          ],
        ),
        const SizedBox(height: 8),
        switch (state) {
          DiscoveryIdle() => const Text(
              "Reads the firmware's driver and matches the registers it "
              'touches against the peripheral types this Renode ships.',
              style: TextStyle(
                  color: AppTheme.textMuted, fontSize: 11, height: 1.4),
            ),
          DiscoveryRunning(:final message) => Text(
              message ?? 'Reading decompilation and querying the engine…',
              style: const TextStyle(
                  color: AppTheme.textMuted, fontSize: 11, height: 1.4),
            ),
          DiscoveryFailed(:final message) => Text(
              message,
              style: TextStyle(
                  color: Colors.orange.shade300, fontSize: 11, height: 1.4),
            ),
          DiscoveryDone(:final report) =>
            _DiscoveryResults(report: report, controller: controller),
        },
      ],
    );
  }
}

class _DiscoveryResults extends StatelessWidget {
  const _DiscoveryResults({required this.report, required this.controller});

  final DiscoveryReport report;
  final PeripheralDiscoveryController controller;

  @override
  Widget build(BuildContext context) {
    if (report.note != null) {
      return Text(
        report.note!,
        style: TextStyle(
            color: Colors.orange.shade300, fontSize: 11, height: 1.4),
      );
    }
    if (report.isEmpty) {
      return const Text(
        'No memory-mapped peripheral regions found in this firmware.',
        style: TextStyle(color: AppTheme.textMuted, fontSize: 11),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${report.regions.length} region'
          '${report.regions.length == 1 ? '' : 's'} · '
          '${report.registerableTypes} usable types of ${report.catalogSize} '
          'with a register map',
          style: const TextStyle(color: AppTheme.textMuted, fontSize: 11),
        ),
        const SizedBox(height: 10),
        for (final p in report.proposals) ...[
          _ProposalRow(proposal: p, controller: controller),
          const SizedBox(height: 10),
        ],
        if (report.settled.isNotEmpty)
          FilledButton(
            onPressed: () => controller
                .accept(report.settled.map((p) => p.peripheral).toList()),
            child: Text(
              'Add ${report.settled.length} peripheral'
              '${report.settled.length == 1 ? '' : 's'} to the platform',
              style: const TextStyle(fontSize: 11),
            ),
          ),
      ],
    );
  }
}

class _ProposalRow extends StatelessWidget {
  const _ProposalRow({required this.proposal, required this.controller});

  final PeripheralProposal proposal;
  final PeripheralDiscoveryController controller;

  @override
  Widget build(BuildContext context) {
    final addr = proposal.peripheral.attachment?.addresses.firstOrNull;
    final Color dot;
    if (proposal.ambiguous) {
      dot = Colors.orange.shade300;
    } else if (proposal.isShim) {
      dot = AppTheme.textDisabled;
    } else {
      dot = const Color(0xFF66BB6A);
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppTheme.bgCanvas,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${proposal.peripheral.name}: ${proposal.peripheral.type}'
                  "${addr == null ? '' : ' @ 0x${addr.toRadixString(16)}'}",
                  style: const TextStyle(
                      color: AppTheme.textPrimary,
                      fontSize: 12,
                      fontFamily: 'monospace'),
                ),
              ),
              if (!proposal.ambiguous && !proposal.isShim)
                TextButton(
                  onPressed: () => controller.accept([proposal.peripheral]),
                  child: const Text('Add', style: TextStyle(fontSize: 11)),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.only(left: 16),
            child: Text(
              proposal.rationale,
              style: const TextStyle(
                  color: AppTheme.textMuted, fontSize: 11, height: 1.4),
            ),
          ),
          if (proposal.ambiguous) ...[
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Wrap(
                spacing: 6,
                children: [
                  for (final m in proposal.tied)
                    OutlinedButton(
                      onPressed: () => controller.accept([
                        proposal.peripheral.copyWith(type: m.entry.replName),
                      ]),
                      child: Text(m.entry.replName,
                          style: const TextStyle(fontSize: 10)),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Answers "is this actually connected?" by asking the links, not by reading
/// the user's own checkbox back to them.
///
/// Its predecessor displayed two lines, both derived from the user's
/// selections. The status dot and "Server: listening on UDP :port" came from
/// the Virtualize flag alone — `isRunning()` was never called, so a bind that
/// had failed with `PortInUseException` still showed green. And the hook count
/// was tallied from the assignments without calling `buildCommsHooks`, so it
/// ignored that function's own gate: with no `spi_read`/`spi_write` in the
/// catalog every SPI hook was dropped while the panel reported staging them.
class _WiringPanel extends StatelessWidget {
  final CommsClass protocol;
  final CommsProtocolConfig config;
  final List<PeripheralInstance> peripherals;
  final CommsLinkService links;

  const _WiringPanel({
    required this.protocol,
    required this.config,
    required this.peripherals,
    required this.links,
  });

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];

    if (peripherals.isEmpty) {
      rows.add(_line(
        AppTheme.textDisabled,
        'No ${_classLabel(protocol)} peripheral in this platform',
        'Nothing to attach to. Add one in the platform, or run peripheral '
            'discovery.',
      ));
    }

    for (final p in peripherals) {
      final endpoint = p.endpoint;
      if (endpoint is! SocketBridgeEndpoint) {
        rows.add(_line(
          Colors.orange.shade300,
          '${p.name}: declared, no endpoint',
          'The peripheral exists but nothing opens a socket terminal for it, '
              'so there is no far end to connect to.',
        ));
        continue;
      }
      final connected = links.isAttached(p.name);
      rows.add(_line(
        connected ? const Color(0xFF66BB6A) : AppTheme.textDisabled,
        '${p.name}: ${connected ? 'connected' : 'not connected'} '
            '(tcp :${endpoint.port})',
        connected
            ? 'A ${config.handler.label.toLowerCase()} device is on the far '
                'end.'
            : config.attached
                ? 'Attach is on; the link is made when a run starts.'
                : 'Nothing attached. The firmware still drives the '
                    'peripheral.',
      ));
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppTheme.bgCanvas,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(color: AppTheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < rows.length; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            rows[i],
          ],
        ],
      ),
    );
  }

  static Widget _line(Color dot, String title, String detail) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                      color: AppTheme.textPrimary, fontSize: 12),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.only(left: 16),
            child: Text(
              detail,
              style: const TextStyle(
                  color: AppTheme.textMuted, fontSize: 11, height: 1.4),
            ),
          ),
        ],
      );
}

/// What a scripted device answers, one `request => reply` rule per line.
///
/// Selecting "Scripted replies" used to do nothing at all: the handler was
/// built with an empty table, so it answered nothing and behaved exactly like
/// Silent, while the wiring panel said a scripted device was on the far end.
/// There was nowhere to put a table. This is that somewhere.
///
/// Matching is on the whole trimmed line, which is what `ScriptedDeviceHandler`
/// does — no wildcards. Committed when editing finishes, like the port.
class _RepliesEditor extends ConsumerStatefulWidget {
  final CommsClass protocol;
  final CommsProtocolConfig config;

  const _RepliesEditor({
    required this.protocol,
    required this.config,
    super.key,
  });

  @override
  ConsumerState<_RepliesEditor> createState() => _RepliesEditorState();
}

class _RepliesEditorState extends ConsumerState<_RepliesEditor> {
  late final _controller =
      TextEditingController(text: _format(widget.config.replies));
  late final _focus = FocusNode()..addListener(_onFocusChange);
  String? _error;

  static String _format(Map<String, String> replies) =>
      [for (final e in replies.entries) '${e.key} => ${e.value}'].join('\n');

  @override
  void dispose() {
    _focus
      ..removeListener(_onFocusChange)
      ..dispose();
    _controller.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    if (!_focus.hasFocus) _commit();
  }

  /// Parses the rules, reporting the first bad line rather than dropping it.
  ///
  /// Silently ignoring a malformed rule is the failure this whole fix is
  /// about: a device that looks configured and answers nothing.
  void _commit() {
    final parsed = <String, String>{};
    var lineNo = 0;
    for (final raw in _controller.text.split('\n')) {
      lineNo++;
      final line = raw.trim();
      if (line.isEmpty) continue;
      final sep = line.indexOf('=>');
      if (sep < 0) {
        setState(() => _error =
            'Line $lineNo: expected "request => reply", found "$line".');
        return;
      }
      final request = line.substring(0, sep).trim();
      if (request.isEmpty) {
        setState(() => _error = 'Line $lineNo: the request is empty.');
        return;
      }
      parsed[request] = line.substring(sep + 2).trim();
    }
    setState(() => _error = null);
    if (_sameTable(parsed, widget.config.replies)) return;
    _updateConfig(
        ref, widget.protocol, widget.config.copyWith(replies: parsed));
  }

  static bool _sameTable(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      if (b[e.key] != e.value) return false;
    }
    return true;
  }

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Replies',
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
          ),
          const SizedBox(height: 4),
          const Text(
            'One rule per line: the whole line the firmware sends, then '
            '"=>", then what to answer.',
            style: TextStyle(
                color: AppTheme.textMuted, fontSize: 11, height: 1.4),
          ),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: AppTheme.bgCanvas,
              border: Border.all(
                  color: _error == null ? AppTheme.border : Colors.redAccent),
            ),
            height: 120,
            child: TextField(
              controller: _controller,
              focusNode: _focus,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              style: const TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 12,
                fontFamily: 'monospace',
                height: 1.4,
              ),
              decoration: const InputDecoration(
                border: InputBorder.none,
                contentPadding: EdgeInsets.all(10),
                isCollapsed: true,
                hintText: 'PING => PONG',
                hintStyle:
                    TextStyle(color: AppTheme.textDisabled, fontSize: 12),
              ),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 6),
            Text(
              _error!,
              style: const TextStyle(color: Colors.redAccent, fontSize: 11),
            ),
          ],
        ],
      );
}

/// The TCP port the protocol's peripherals listen on.
///
/// Stateful because the value is committed when editing finishes, not on
/// every keystroke: typing `1300` over `1236` would otherwise move every
/// peripheral four times, once per digit, and two of those intermediate
/// numbers could collide with a port another protocol holds.
///
/// Committing also *moves* the peripherals (see [_applyPort]). Before, this
/// setting only seeded the port a peripheral was given when it was first
/// discovered; editing it afterwards changed nothing while the panel went on
/// displaying the edited number.
class _PortField extends ConsumerStatefulWidget {
  final CommsClass protocol;
  final CommsProtocolConfig config;

  const _PortField({
    required this.protocol,
    required this.config,
    super.key,
  });

  @override
  ConsumerState<_PortField> createState() => _PortFieldState();
}

class _PortFieldState extends ConsumerState<_PortField> {
  late final _controller =
      TextEditingController(text: widget.config.port.toString());
  late final _focus = FocusNode()..addListener(_onFocusChange);

  @override
  void dispose() {
    _focus
      ..removeListener(_onFocusChange)
      ..dispose();
    _controller.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    if (!_focus.hasFocus) _commit();
  }

  void _commit() {
    final port = int.tryParse(_controller.text.trim());
    if (port == null || port < 1 || port > 65535) {
      // Put the last good value back rather than leaving nonsense on screen.
      _controller.text = widget.config.port.toString();
      return;
    }
    if (port == widget.config.port) return;
    _applyPort(ref, widget.protocol, port);
  }

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 100,
        child: TextField(
          controller: _controller,
          focusNode: _focus,
          keyboardType: TextInputType.number,
          style: const TextStyle(color: AppTheme.textPrimary, fontSize: 12),
          decoration: const InputDecoration(
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => _commit(),
        ),
      );
}

class _ConfigField extends StatelessWidget {
  final String label;
  final Widget child;
  const _ConfigField({required this.label, required this.child});

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          SizedBox(
            width: 120,
            child: Text(
              label,
              style: const TextStyle(color: AppTheme.textMuted, fontSize: 12),
            ),
          ),
          child,
        ],
      );
}

class _EmptyState extends StatelessWidget {
  final String message;
  const _EmptyState({required this.message});

  @override
  Widget build(BuildContext context) => Container(
        color: AppTheme.bgCanvas,
        alignment: Alignment.center,
        padding: const EdgeInsets.all(32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(
                color: AppTheme.textMuted, fontSize: 13, height: 1.5),
          ),
        ),
      );
}

String _classLabel(CommsClass c) {
  switch (c) {
    case CommsClass.i2c:
      return 'I2C';
    case CommsClass.spi:
      return 'SPI';
    case CommsClass.uart:
      return 'UART';
    case CommsClass.unclassified:
      return 'unclassified';
  }
}

void _updateAssignment(WidgetRef ref, String symbol, CommsAssignment next) {
  final emulator = ref.read(currentEmulatorProvider);
  if (emulator == null) return;
  final updated = Map<String, CommsAssignment>.from(emulator.commsAssignments);
  updated[symbol] = next;
  ref.read(currentEmulatorProvider.notifier).state =
      emulator.copyWith(commsAssignments: updated);
  ref.read(emulatorDirtyProvider.notifier).state = true;
}

/// Writes a config change to the session provider **and** to the project.
///
/// It only went to the provider before, so ports and handler choices were
/// lost on every restart. The platform is the project artifact now, and the
/// endpoint configuration is part of it.
void _updateConfig(
    WidgetRef ref, CommsClass cls, CommsProtocolConfig next) {
  final current = ref.read(commsProtocolConfigProvider);
  final updated = Map<CommsClass, CommsProtocolConfig>.from(current);
  updated[cls] = next;
  ref.read(commsProtocolConfigProvider.notifier).state = updated;

  final emulator = ref.read(currentEmulatorProvider);
  if (emulator == null) return;
  ref.read(currentEmulatorProvider.notifier).state =
      emulator.copyWith(commsConfigs: updated);
  ref.read(emulatorDirtyProvider.notifier).state = true;
}

/// Stores the new port **and** moves this protocol's peripherals onto it.
///
/// The setting alone used to be the whole of it, which made it a number that
/// described nothing: it seeded the port a peripheral was given the first time
/// discovery proposed it, and after that the peripheral owned its port and
/// editing the box moved nothing.
///
/// The rendered `.repl` is deliberately not regenerated. Ports are not in it —
/// they reach Renode as Monitor commands derived from the platform at boot —
/// so moving one is a change to the peripheral list and nothing else. That
/// also keeps this path clear of the base-`.repl` read that
/// `PeripheralDiscoveryController.accept` needs.
void _applyPort(WidgetRef ref, CommsClass cls, int port) {
  final emulator = ref.read(currentEmulatorProvider);
  if (emulator == null) return;

  final current = ref.read(commsProtocolConfigProvider);
  final updated = Map<CommsClass, CommsProtocolConfig>.from(current);
  final config = updated[cls] ?? CommsProtocolConfig(port: defaultPort(cls));
  updated[cls] = config.copyWith(port: port);
  ref.read(commsProtocolConfigProvider.notifier).state = updated;

  ref.read(currentEmulatorProvider.notifier).state = emulator.copyWith(
    commsConfigs: updated,
    platform: rebaseEndpointPorts(emulator.platform, cls, port),
  );
  ref.read(emulatorDirtyProvider.notifier).state = true;
}

void _toggleCollapsed(WidgetRef ref, CommsClass cls, String symbol) {
  final current = ref.read(collapsedCommsSymbolsProvider);
  final classSet = Set<String>.from(current[cls] ?? const <String>{});
  if (!classSet.remove(symbol)) classSet.add(symbol);
  final updated = Map<CommsClass, Set<String>>.from(current);
  updated[cls] = classSet;
  ref.read(collapsedCommsSymbolsProvider.notifier).state = updated;
}
