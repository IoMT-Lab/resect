import 'package:emulator_orchestrator/data/models/call_graph.dart';
import 'package:emulator_orchestrator/data/models/comms_assignment.dart';
import 'package:emulator_orchestrator/data/models/hook_binding.dart';
import 'package:emulator_orchestrator/data/models/platform_spec.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_config.dart';
import 'package:emulator_orchestrator/orchestrator/comms/comms_session.dart';
import 'package:emulator_orchestrator/services/comms/forwarding_target.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_matcher.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme.dart';
import '../../../providers/app_providers.dart';
import '../../../providers/comms_bus_provider.dart';
import '../../../providers/comms_mapping_provider.dart';
import '../../../providers/comms_config_providers.dart';
import '../../../providers/peripheral_discovery_provider.dart';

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
                child: _FunctionsPane(
                  selected: selected,
                  assignments: assignments,
                ),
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
    final counts = <CommsClass, int>{for (final c in CommsClass.values) c: 0};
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

    final collapsed =
        ref.watch(collapsedCommsSymbolsProvider)[selected] ?? const <String>{};
    final tree = _buildCommsTree(
      graph: graph,
      assignments: assignments,
      selected: selected,
      collapsed: collapsed,
    );

    if (tree.isEmpty) {
      return _EmptyState(message: 'No functions in ${_classLabel(selected)}.');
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
              .where(
                (c) => c != symbol && inClass.contains(c) && !path.contains(c),
              )
              .toList()
            ..sort());
    final hasChildren = children.isNotEmpty;
    final isCollapsed = hasChildren && collapsed.contains(symbol);
    out.add(
      _TreeEntry(
        symbol: symbol,
        assignment: assignments[symbol]!,
        depth: depth,
        isRepeat: isRepeat,
        hasChildren: hasChildren,
        isCollapsed: isCollapsed,
      ),
    );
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
    final forwarded =
        strategiesIn(
          ref.watch(currentEmulatorProvider)?.platform ?? const PlatformSpec(),
          entry.assignment.protocol,
        ).forwarded !=
        null;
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
                  entry.isCollapsed ? Icons.chevron_right : Icons.expand_more,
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
                fontStyle: entry.isRepeat ? FontStyle.italic : FontStyle.normal,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          // Direction and mapping state are forwarding concepts. On a bus
          // served by a modelled peripheral the driver runs untouched, so a
          // column reading "— untested" against every function is noise that
          // implies outstanding work where there is none.
          if (forwarded) ...[
            const SizedBox(width: 10),
            _DirectionChip(symbol: entry.symbol, assignment: entry.assignment),
            const SizedBox(width: 8),
            _MappingChip(symbol: entry.symbol),
          ] else ...[
            const SizedBox(width: 10),
            const SizedBox(
              width: 160,
              child: Text(
                'driver runs',
                textAlign: TextAlign.center,
                style: TextStyle(color: AppTheme.textMuted, fontSize: 11),
              ),
            ),
          ],
          if (entry.isRepeat) ...[
            const SizedBox(width: 6),
            const Tooltip(
              message:
                  'Listed again — same function as earlier in the tree. '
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

/// Whether this function has a mapping, and whether anything has checked it.
///
/// Blank for a function with no mapping — most of them. The point of showing
/// `untested` next to `passed` in the same list is that an unchecked mapping
/// is visibly unchecked: an authored hook is a claim about the firmware until
/// the round trip has run.
class _MappingChip extends ConsumerWidget {
  const _MappingChip({required this.symbol});

  final String symbol;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final binding = ref.watch(currentEmulatorProvider)?.hookBindings[symbol];
    final target = binding?.targetInstance;
    if (binding == null || target == null) return const SizedBox(width: 78);

    final (label, color) = switch (binding.validation) {
      MappingValidation.passed => ('passed', const Color(0xFF6FCF97)),
      MappingValidation.failed => ('failed', Colors.orange.shade300),
      MappingValidation.untested => ('untested', AppTheme.textMuted),
    };

    return Tooltip(
      message: ['Forwards to $target', ?binding.validationDetail].join('\n'),
      child: SizedBox(
        width: 78,
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: TextStyle(color: color, fontSize: 11),
        ),
      ),
    );
  }
}

/// Which way this function moves its payload, and a menu to correct it.
///
/// Shown for every comms symbol because "no direction yet" is itself the
/// state worth seeing: a forwarding hook cannot be authored for a symbol
/// whose direction nobody has established. Setting it by hand stamps
/// [CommsProvenance.user] so a later authoring pass does not overwrite it.
class _DirectionChip extends ConsumerWidget {
  final String symbol;
  final CommsAssignment assignment;
  const _DirectionChip({required this.symbol, required this.assignment});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final direction = assignment.direction;
    final known = direction != null;
    return PopupMenuButton<String>(
      tooltip: known
          ? 'Direction: ${_directionLabel(direction)} '
                '(${assignment.provenance.name})'
          : 'No direction established',
      color: AppTheme.bgPanel,
      itemBuilder: (context) => [
        for (final d in CommsDirection.values)
          PopupMenuItem(
            value: d.name,
            child: Text(
              _directionLabel(d),
              style: const TextStyle(color: AppTheme.textPrimary, fontSize: 12),
            ),
          ),
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: '',
          child: Text(
            'not established',
            style: TextStyle(color: AppTheme.textMuted, fontSize: 12),
          ),
        ),
      ],
      onSelected: (value) {
        final current = ref
            .read(currentEmulatorProvider)
            ?.commsAssignments[symbol];
        if (current == null) return;
        _updateAssignment(
          ref,
          symbol,
          current.copyWith(
            direction: value.isEmpty
                ? null
                : CommsDirection.values.byName(value),
            clearDirection: value.isEmpty,
            provenance: CommsProvenance.user,
          ),
        );
      },
      child: Container(
        width: 74,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          border: Border.all(
            color: known ? AppTheme.border : Colors.transparent,
          ),
          borderRadius: BorderRadius.circular(3),
        ),
        child: Text(
          known ? _directionLabel(direction) : '—',
          textAlign: TextAlign.center,
          style: TextStyle(
            color: known ? AppTheme.textPrimary : AppTheme.textMuted,
            fontSize: 11,
          ),
        ),
      ),
    );
  }
}

String _directionLabel(CommsDirection d) {
  switch (d) {
    case CommsDirection.transmit:
      return 'transmit';
    case CommsDirection.receive:
      return 'receive';
    case CommsDirection.transfer:
      return 'transfer';
  }
}

class _ReassignButton extends ConsumerWidget {
  final String symbol;
  final CommsClass currentClass;
  const _ReassignButton({required this.symbol, required this.currentClass});

  @override
  Widget build(
    BuildContext context,
    WidgetRef ref,
  ) => PopupMenuButton<CommsClass>(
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
              style: const TextStyle(color: AppTheme.textPrimary, fontSize: 12),
            ),
          ),
    ],
    onSelected: (newClass) {
      final current = ref
          .read(currentEmulatorProvider)
          ?.commsAssignments[symbol];
      if (current == null) return;
      // copyWith, not a fresh CommsAssignment: direction and the
      // empty-receive contract are claims about the function, not about
      // the bucket it sits in, and moving a symbol between buses must not
      // throw them away.
      _updateAssignment(
        ref,
        symbol,
        current.copyWith(protocol: newClass, provenance: CommsProvenance.user),
      );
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
    final configs = ref.watch(commsDeviceConfigProvider);
    final emulator = ref.watch(currentEmulatorProvider);
    final assignments = emulator?.commsAssignments ?? const {};
    final links = ref.watch(commsLinkServiceProvider);

    final symbolCount = assignments.values
        .where((a) => a.protocol == selected)
        .length;

    // Peripherals in the project's platform that speak this protocol, and
    // whether each actually has an endpoint Resect could connect to.
    final peripherals = <PeripheralInstance>[
      for (final p
          in emulator?.platform.peripherals ?? const <PeripheralInstance>[])
        if (protocolOfType(p.type) == selected) p,
    ];

    // Whether a host device can reach this bus at all.
    //
    // Only a peripheral with a socket endpoint has a far end to put a device
    // on, and `withEndpoint` gives one to UART peripherals and nothing else.
    // The switch and the device dropdown used to be offered on every bus
    // regardless, so on I2C and SPI they took a setting, kept it, and
    // connected nothing — while still telling the model that bus was served.
    // Asked of the platform rather than of the protocol, so these come back
    // on their own if a generic I2C or SPI controller ever lands.
    final reachable = peripherals.any(
      (p) => p.endpoint is SocketBridgeEndpoint,
    );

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
              color: AppTheme.textMuted,
              fontSize: 11,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 24),
          if (!reachable)
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                border: Border.all(color: AppTheme.border),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                peripherals.isEmpty
                    ? 'No ${_classLabel(selected)} peripheral in this '
                          'platform, so there is no endpoint and nothing to '
                          'attach a device to.'
                    : "This bus's peripherals take no socket endpoint, so "
                          'there is no far end to put a host device on. Only '
                          'UART has one today.',
                style: const TextStyle(
                  color: AppTheme.textMuted,
                  fontSize: 11,
                  height: 1.4,
                ),
              ),
            ),
          _StrategyCard(protocol: selected),
          if (reachable) ...[
            const SizedBox(height: 24),
            const Text(
              'HOST DEVICE',
              style: TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 2,
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'What sits on the far end of each endpoint. Independent per '
              'peripheral: a board with two UARTs can echo one and leave the '
              'other silent.',
              style: TextStyle(
                color: AppTheme.textMuted,
                fontSize: 11,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            // One block per peripheral, because that is what a device attaches
            // to. A board with uart0 and uart1 used to get a single Attach
            // decision and a single handler for both — and a separate panel
            // below repeated whether each of them was connected.
            for (final p in peripherals)
              if (p.endpoint is SocketBridgeEndpoint) ...[
                _PeripheralDeviceControls(
                  key: ValueKey('device-${p.name}'),
                  peripheral: p,
                  config: deviceConfigFor(configs, p.name),
                  connected: links.isAttached(p.name),
                ),
                const SizedBox(height: 12),
              ],
          ],
          const SizedBox(height: 24),
          const _OffBusFindings(),
          // The terminal that stood here rendered the Synthesize rail's own
          // buffer, and had nothing in it except during a run. A runtime view
          // belongs where the run is.
        ],
      ),
    );
  }
}

/// The one decision this pane exists for: how this bus is served.
///
/// Modelled and forwarded are alternatives, not peers in a list. Hooking a
/// driver function bypasses every peripheral on its bus, so a platform
/// carrying both is not doing both — the matched part is never reached. They
/// used to sit in two sections a user could act on independently, which is
/// how a project ended up with both and nothing saying so.
///
/// Discovery is not a section any more either. Its result is the evidence
/// under *Modelled*, which is the only thing it ever fed.
class _StrategyCard extends ConsumerStatefulWidget {
  const _StrategyCard({required this.protocol});

  final CommsClass protocol;

  @override
  ConsumerState<_StrategyCard> createState() => _StrategyCardState();
}

class _StrategyCardState extends ConsumerState<_StrategyCard> {
  bool _showEvidence = false;

  CommsClass get protocol => widget.protocol;

  @override
  Widget build(BuildContext context) {
    final emulator = ref.watch(currentEmulatorProvider);
    final platform = emulator?.platform ?? const PlatformSpec();
    final strategies = strategiesIn(platform, protocol);
    final discovery = ref.watch(peripheralDiscoveryProvider);
    final shared = ref.watch(commsMappingProvider);
    // One controller serves every bus, so a result has to say which bus it
    // was about. Without this an SPI failure stayed on screen after switching
    // to UART, where it read as a statement about UART.
    final state = shared.protocol == null || shared.protocol == protocol
        ? shared
        : const CommsMappingIdle();
    final busy = state is CommsMappingRunning || discovery is DiscoveryRunning;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Text(
              'HOW THIS BUS IS SERVED',
              style: TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 2,
              ),
            ),
            const Spacer(),
            if (busy)
              const SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            else
              TextButton(
                onPressed: ref.read(peripheralDiscoveryProvider.notifier).run,
                child: Text(
                  discovery is DiscoveryDone ? 'Re-scan' : 'Scan the firmware',
                  style: const TextStyle(fontSize: 11),
                ),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (strategies.conflicted)
          _Note(
            'Both are in place. The hooks win — a hooked function never '
            'reaches a peripheral — so '
            '${_names(strategies.modelled)} is in the platform but never '
            'used. Switch one of them away.',
            color: Colors.orange.shade300,
          ),
        if (strategies.conflicted) const SizedBox(height: 10),
        _ModelledOption(
          protocol: protocol,
          strategies: strategies,
          discovery: discovery,
          busy: busy,
          showEvidence: _showEvidence,
          onToggleEvidence: () =>
              setState(() => _showEvidence = !_showEvidence),
        ),
        const SizedBox(height: 10),
        _ForwardedOption(
          protocol: protocol,
          strategies: strategies,
          busy: busy,
        ),
        if (state is CommsMappingRunning) ...[
          const SizedBox(height: 10),
          _Note(
            state.total > 0
                ? '${state.message}  (${state.done} of ${state.total})'
                : state.message,
            color: AppTheme.textMuted,
          ),
        ],
        if (state is CommsMappingDone) ...[
          const SizedBox(height: 10),
          _Note(state.summary, color: AppTheme.textPrimary),
        ],
        if (state is CommsMappingFailed) ...[
          const SizedBox(height: 10),
          _Note(state.reason, color: Colors.orange.shade300),
        ],
      ],
    );
  }
}

/// A line of explanation under the card. Exists so the three states above
/// read the same.
class _Note extends StatelessWidget {
  const _Note(this.text, {required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TextStyle(color: color, fontSize: 11, height: 1.4));
}

String _names(List<PeripheralInstance> peripherals) =>
    peripherals.map((p) => p.name).join(', ');

String _typeNames(List<PeripheralInstance> peripherals) =>
    peripherals.map((p) => p.type.split('.').last).join(', ');

/// One of the two alternatives, with its evidence and its state.
class _Option extends StatelessWidget {
  const _Option({
    required this.selected,
    required this.title,
    required this.body,
    required this.caveat,
    required this.actions,
    this.extra,
  });

  final bool selected;
  final String title;
  final String body;
  final String? caveat;
  final List<Widget> actions;
  final Widget? extra;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      border: Border.all(
        color: selected ? const Color(0xFF6FCF97) : AppTheme.border,
      ),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              selected
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              size: 14,
              color: selected ? const Color(0xFF6FCF97) : AppTheme.textMuted,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                style: const TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          body,
          style: const TextStyle(
            color: AppTheme.textMuted,
            fontSize: 11,
            height: 1.4,
          ),
        ),
        if (caveat != null) ...[
          const SizedBox(height: 6),
          Text(
            caveat!,
            style: TextStyle(
              color: Colors.orange.shade200,
              fontSize: 10,
              height: 1.4,
            ),
          ),
        ],
        if (extra != null) ...[const SizedBox(height: 10), extra!],
        if (actions.isNotEmpty) ...[
          const SizedBox(height: 8),
          Row(mainAxisAlignment: MainAxisAlignment.end, children: actions),
        ],
      ],
    ),
  );
}

class _ModelledOption extends ConsumerWidget {
  const _ModelledOption({
    required this.protocol,
    required this.strategies,
    required this.discovery,
    required this.busy,
    required this.showEvidence,
    required this.onToggleEvidence,
  });

  final CommsClass protocol;
  final BusStrategies strategies;
  final DiscoveryState discovery;
  final bool busy;
  final bool showEvidence;
  final VoidCallback onToggleEvidence;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final inUse = strategies.modelled.isNotEmpty;
    final matches = switch (discovery) {
      DiscoveryDone(:final report) =>
        report.settled
            .where((p) => protocolOfType(p.peripheral.type) == protocol)
            .toList(),
      _ => null,
    };

    final body = inUse
        ? 'IN USE · ${_names(strategies.modelled)} '
              '(${_typeNames(strategies.modelled)}). '
              'The firmware\'s own driver runs against it untouched.'
        : switch (matches) {
            null =>
              'The firmware has not been scanned yet. Scanning reads '
                  'the driver and matches the registers it touches against the '
                  'peripheral types this Renode ships.',
            final m when m.isEmpty =>
              'Nothing in this Renode build matches the registers this '
                  'firmware touches on this bus.',
            final m =>
              '${_typeNames(m.map((p) => p.peripheral).toList())} '
                  'fits the registers the driver touches.',
          };

    return _Option(
      selected: inUse,
      title: 'Modelled — the driver runs against a real peripheral',
      body: body,
      caveat: inUse || (matches != null && matches.isNotEmpty)
          ? 'Matched on register offsets only. A part whose status bits mean '
                'the opposite — 1 for busy where the firmware reads 1 as free '
                '— matches confidently and then hangs, raising nothing.'
          : null,
      extra: switch (discovery) {
        DiscoveryFailed(:final message) => _Note(
          message,
          color: Colors.orange.shade300,
        ),
        DiscoveryDone(:final report) when showEvidence => _MatchEvidence(
          proposals: report.proposals
              .where((p) => protocolOfType(p.peripheral.type) == protocol)
              .toList(),
        ),
        _ => null,
      },
      actions: [
        if (discovery is DiscoveryDone)
          TextButton(
            onPressed: onToggleEvidence,
            child: Text(
              showEvidence ? 'Hide the evidence' : 'Show the evidence',
              style: const TextStyle(fontSize: 11),
            ),
          ),
        const SizedBox(width: 8),
        if (inUse)
          OutlinedButton(
            onPressed: busy
                ? null
                : () => _confirmSwitch(context, ref, protocol, strategies),
            child: const Text('Switch away', style: TextStyle(fontSize: 11)),
          )
        else
          OutlinedButton(
            onPressed: busy || (matches != null && matches.isEmpty)
                ? null
                : () => ref
                      .read(commsMappingProvider.notifier)
                      .modelled(protocol),
            child: const Text('Use this', style: TextStyle(fontSize: 11)),
          ),
      ],
    );
  }
}

class _ForwardedOption extends ConsumerWidget {
  const _ForwardedOption({
    required this.protocol,
    required this.strategies,
    required this.busy,
  });

  final CommsClass protocol;
  final BusStrategies strategies;
  final bool busy;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final emulator = ref.watch(currentEmulatorProvider);
    final target = strategies.forwarded;
    final inUse = target != null;
    final possible = protocol == CommsClass.uart;

    final symbols = <String>[
      for (final e in (emulator?.commsAssignments ?? const {}).entries)
        if (e.value.protocol == protocol) e.key,
    ];
    final mapped = <HookBinding>[
      if (target != null)
        for (final s in symbols)
          if (emulator?.hookBindings[s] case final b?)
            if (b.targetInstance == target.peripheralPath) b,
    ];
    final unmapped = symbols.length - mapped.length;
    final passed = mapped
        .where((b) => b.validation == MappingValidation.passed)
        .length;
    final failed = mapped
        .where((b) => b.validation == MappingValidation.failed)
        .length;

    final body = inUse
        ? 'IN USE · ${target.peripheralPath} (${target.peripheralType}) · '
              '${mapped.length} of ${symbols.length} functions mapped · '
              '$passed passed, $failed failed, '
              '${mapped.length - passed - failed} untested'
        : possible
        ? 'Writes a hook for each of the ${symbols.length} functions on this '
              'bus, carrying its payload to a Generic_UART. The driver does '
              'not run, so none of its register sequencing, interrupts or DMA '
              'has to work.'
        : 'There is no generic device for this bus in the Renode build. UART '
              'is the one that exists today.';

    return _Option(
      selected: inUse,
      title: 'Forwarded — hooks carry the payload to a generic device',
      body: body,
      caveat: possible
          ? 'Each hook is a model call and takes a while. Nothing is trusted '
                'until the round trip has run — a mapping reads as untested '
                'until then.'
          : null,
      actions: [
        if (inUse) ...[
          if (unmapped > 0)
            TextButton(
              onPressed: busy
                  ? null
                  : () => ref
                        .read(commsMappingProvider.notifier)
                        .forward(protocol),
              child: Text(
                'Map the remaining $unmapped',
                style: const TextStyle(fontSize: 11),
              ),
            ),
          if (mapped.isNotEmpty)
            TextButton(
              onPressed: busy
                  ? null
                  : () => ref
                        .read(commsMappingProvider.notifier)
                        .validate(protocol),
              child: const Text('Check', style: TextStyle(fontSize: 11)),
            ),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: busy
                ? null
                : () => _confirmSwitch(context, ref, protocol, strategies),
            child: const Text('Switch away', style: TextStyle(fontSize: 11)),
          ),
        ] else
          OutlinedButton(
            onPressed: busy || !possible || symbols.isEmpty
                ? null
                : () =>
                      ref.read(commsMappingProvider.notifier).forward(protocol),
            child: const Text('Use this', style: TextStyle(fontSize: 11)),
          ),
      ],
    );
  }
}

/// Switching away leaves the old strategy in the platform unless the user
/// says otherwise.
///
/// Defaulting to keep because an authored hook cost minutes of a model's
/// time, and a click should not be able to throw that away without naming
/// what it deletes.
Future<void> _confirmSwitch(
  BuildContext context,
  WidgetRef ref,
  CommsClass protocol,
  BusStrategies strategies,
) async {
  final leftovers = <String>[
    if (strategies.forwarded case final t?)
      '${t.peripheralPath.split('.').last} and the hooks pointing at it',
    for (final p in strategies.modelled) p.name,
  ];

  final remove = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      backgroundColor: AppTheme.bgPanel,
      title: const Text(
        'Switch away',
        style: TextStyle(color: AppTheme.textPrimary, fontSize: 14),
      ),
      content: SizedBox(
        width: 460,
        child: Text(
          'This bus stops being served the way it is now. '
          '${leftovers.join(', ')} can stay in the project, bypassed, or be '
          'removed.',
          style: const TextStyle(
            color: AppTheme.textMuted,
            fontSize: 12,
            height: 1.4,
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel', style: TextStyle(fontSize: 12)),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(
            'Remove ${leftovers.join(', ')}',
            style: TextStyle(fontSize: 12, color: Colors.orange.shade300),
          ),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text(
            'Keep it, bypassed',
            style: TextStyle(fontSize: 12),
          ),
        ),
      ],
    ),
  );
  if (remove == null) return;
  ref
      .read(commsMappingProvider.notifier)
      .switchAway(protocol, removeLeftovers: remove);
}

/// Port, host device and Attach for ONE peripheral.
///
/// Everything here used to be per protocol. The link service underneath has
/// always been per peripheral — its own comment says the unit of attachment
/// is a peripheral instance — so this is the controls catching up with what
/// was already true.
class _PeripheralDeviceControls extends ConsumerWidget {
  const _PeripheralDeviceControls({
    required this.peripheral,
    required this.config,
    required this.connected,
    super.key,
  });

  final PeripheralInstance peripheral;
  final CommsDeviceConfig config;

  /// Whether a host device is on the far end right now.
  ///
  /// Shown here rather than in a panel of its own: "uart_generic, tcp :1236,
  /// connected, Echo attached" is one fact about one peripheral, and it used
  /// to be two facts in two places.
  final bool connected;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      border: Border.all(color: AppTheme.border),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(
              connected ? Icons.circle : Icons.circle_outlined,
              size: 9,
              color: connected
                  ? const Color(0xFF66BB6A)
                  : AppTheme.textDisabled,
            ),
            const SizedBox(width: 8),
            Text(
              peripheral.name,
              style: const TextStyle(
                color: AppTheme.textPrimary,
                fontSize: 12,
                fontFamily: 'monospace',
              ),
            ),
            const SizedBox(width: 10),
            Text(
              _linkStatus(peripheral, config: config, connected: connected),
              style: const TextStyle(color: AppTheme.textMuted, fontSize: 11),
            ),
          ],
        ),
        const SizedBox(height: 12),
        _ConfigField(
          label: 'TCP port',
          child: _PortField(peripheral: peripheral),
        ),
        const SizedBox(height: 16),
        _ConfigField(
          label: 'Host device',
          child: DropdownButtonHideUnderline(
            child: DropdownButton<CommsDeviceHandlerKind>(
              value: config.handler,
              dropdownColor: AppTheme.bgPanel,
              style: const TextStyle(color: AppTheme.textPrimary, fontSize: 12),
              items: [
                for (final h in CommsDeviceHandlerKind.values)
                  DropdownMenuItem(value: h, child: Text(h.label)),
              ],
              onChanged: (v) {
                if (v == null) return;
                _updateDevice(
                  ref,
                  peripheral.name,
                  config.copyWith(handler: v),
                );
              },
            ),
          ),
        ),
        if (config.handler == CommsDeviceHandlerKind.scripted) ...[
          const SizedBox(height: 16),
          _RepliesEditor(
            key: ValueKey('replies-${peripheral.name}'),
            peripheral: peripheral.name,
            config: config,
          ),
        ],
        const SizedBox(height: 16),
        Row(
          children: [
            Switch(
              value: config.attached,
              onChanged: (v) => _updateDevice(
                ref,
                peripheral.name,
                config.copyWith(attached: v),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              'Attach a host device to ${peripheral.name}',
              style: const TextStyle(color: AppTheme.textPrimary, fontSize: 12),
            ),
          ],
        ),
      ],
    ),
  );
}

// `_DiscoverySection` stood here. Discovery is not a section any more:
// its result is the evidence under the Modelled option, which is the only
// thing it ever fed, and a second route to the same choice is what let a
// project end up both modelled and forwarded.

// `_DiscoveryResults` stood here, rendering every proposal with its own
// Add button. This bus's matches are now read-only evidence under the
// Modelled option, and what the scan found off-bus is listed separately.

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
                    fontFamily: 'monospace',
                  ),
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
                color: AppTheme.textMuted,
                fontSize: 11,
                height: 1.4,
              ),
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
                      child: Text(
                        m.entry.replName,
                        style: const TextStyle(fontSize: 10),
                      ),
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
// `_WiringPanel` stood here. Its one job was reporting whether each
// peripheral was connected, which now sits in that peripheral's own block
// — one fact about one peripheral, in one place.

class _RepliesEditor extends ConsumerStatefulWidget {
  final String peripheral;
  final CommsDeviceConfig config;

  const _RepliesEditor({
    required this.peripheral,
    required this.config,
    super.key,
  });

  @override
  ConsumerState<_RepliesEditor> createState() => _RepliesEditorState();
}

class _RepliesEditorState extends ConsumerState<_RepliesEditor> {
  late final _controller = TextEditingController(
    text: _format(widget.config.replies),
  );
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
        setState(
          () => _error =
              'Line $lineNo: expected "request => reply", found "$line".',
        );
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
    _updateDevice(
      ref,
      widget.peripheral,
      widget.config.copyWith(replies: parsed),
    );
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
        style: TextStyle(color: AppTheme.textMuted, fontSize: 11, height: 1.4),
      ),
      const SizedBox(height: 8),
      Container(
        decoration: BoxDecoration(
          color: AppTheme.bgCanvas,
          border: Border.all(
            color: _error == null ? AppTheme.border : Colors.redAccent,
          ),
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
            hintStyle: TextStyle(color: AppTheme.textDisabled, fontSize: 12),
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
  final PeripheralInstance peripheral;

  /// No key of its own: the block around it is already keyed by peripheral
  /// name, so a different peripheral gets a different State either way.
  const _PortField({required this.peripheral});

  int get port => switch (peripheral.endpoint) {
    final SocketBridgeEndpoint e => e.port,
    _ => 0,
  };

  @override
  ConsumerState<_PortField> createState() => _PortFieldState();
}

class _PortFieldState extends ConsumerState<_PortField> {
  late final _controller = TextEditingController(text: widget.port.toString());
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
      _controller.text = widget.port.toString();
      return;
    }
    if (port == widget.port) return;
    if (!_applyPort(ref, widget.peripheral.name, port)) {
      // Another peripheral already holds it. Two endpoints on one port makes
      // the whole platform unrenderable, so the edit is refused rather than
      // saved and discovered at boot.
      _controller.text = widget.port.toString();
    }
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
          color: AppTheme.textMuted,
          fontSize: 13,
          height: 1.5,
        ),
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
  ref.read(currentEmulatorProvider.notifier).state = emulator.copyWith(
    commsAssignments: updated,
  );
  ref.read(emulatorDirtyProvider.notifier).state = true;
}

/// Writes a device change to the session provider **and** to the project.
///
/// It only went to the provider before, so handler choices were lost on every
/// restart. The platform is the project artifact now, and what sits on each
/// endpoint is part of it.
void _updateDevice(WidgetRef ref, String peripheral, CommsDeviceConfig next) {
  final updated = Map<String, CommsDeviceConfig>.from(
    ref.read(commsDeviceConfigProvider),
  )..[peripheral] = next;
  ref.read(commsDeviceConfigProvider.notifier).state = updated;

  final emulator = ref.read(currentEmulatorProvider);
  if (emulator == null) return;
  ref.read(currentEmulatorProvider.notifier).state = emulator.copyWith(
    commsDevices: updated,
  );
  ref.read(emulatorDirtyProvider.notifier).state = true;
}

/// Moves ONE peripheral's endpoint onto [port]. False when something else
/// already holds it and nothing was changed.
///
/// The port lives on the endpoint and nowhere else. It used to be stored in
/// the protocol config as well, which made the box a number that described
/// nothing: it seeded the port a peripheral was given the first time
/// discovery proposed it, and after that the peripheral owned its port while
/// the box went on showing whatever had been typed.
///
/// The rendered `.repl` is deliberately not regenerated. Ports are not in it —
/// they reach Renode as Monitor commands derived from the platform at boot —
/// so moving one is a change to the peripheral list and nothing else. That
/// also keeps this path clear of the base-`.repl` read that
/// `PeripheralDiscoveryController.accept` needs.
bool _applyPort(WidgetRef ref, String peripheral, int port) {
  final emulator = ref.read(currentEmulatorProvider);
  if (emulator == null) return false;

  for (final p in emulator.platform.peripherals) {
    if (p.name == peripheral) continue;
    if (p.endpoint case final SocketBridgeEndpoint e) {
      if (e.port == port) return false;
    }
  }

  ref.read(currentEmulatorProvider.notifier).state = emulator.copyWith(
    platform: emulator.platform.copyWith(
      peripherals: [
        for (final p in emulator.platform.peripherals)
          if (p.name == peripheral && p.endpoint is SocketBridgeEndpoint)
            p.copyWith(
              endpoint: SocketBridgeEndpoint(
                port: port,
                bridgeName: (p.endpoint! as SocketBridgeEndpoint).bridgeName,
                flushOnConnect:
                    (p.endpoint! as SocketBridgeEndpoint).flushOnConnect,
              ),
            )
          else
            p,
      ],
    ),
  );
  ref.read(emulatorDirtyProvider.notifier).state = true;
  return true;
}

void _toggleCollapsed(WidgetRef ref, CommsClass cls, String symbol) {
  final current = ref.read(collapsedCommsSymbolsProvider);
  final classSet = Set<String>.from(current[cls] ?? const <String>{});
  if (!classSet.remove(symbol)) classSet.add(symbol);
  final updated = Map<CommsClass, Set<String>>.from(current);
  updated[cls] = classSet;
  ref.read(collapsedCommsSymbolsProvider.notifier).state = updated;
}

/// The one-line truth about a peripheral's link, in the block that configures
/// it.
///
/// Reports what is, not what was asked for: Attach says the user wants a
/// device, the link says whether one is there.
String _linkStatus(
  PeripheralInstance peripheral, {
  required CommsDeviceConfig config,
  required bool connected,
}) {
  final port = switch (peripheral.endpoint) {
    final SocketBridgeEndpoint e => 'tcp :${e.port}',
    _ => 'no endpoint',
  };
  if (connected) {
    return '$port · ${config.handler.label.toLowerCase()} device attached';
  }
  return config.attached
      ? '$port · attach is on; the link is made when a run starts'
      : '$port · nothing attached, the firmware still drives it';
}

/// Why discovery settled on what it did, for THIS bus.
///
/// Read-only. The evidence used to carry its own `Add` buttons, which made it
/// a second route to the modelled choice — and two routes to one choice is
/// how a project ended up both modelled and forwarded. *Use this* on the
/// option is the single way in now.
///
/// Scoped to this bus as well. The full scan also turns up peripherals that
/// drive no bus at all — a systick, a fault unit — and showing those under
/// "is this UART modelled?" answered a question nobody asked.
class _MatchEvidence extends StatelessWidget {
  const _MatchEvidence({required this.proposals});

  final List<PeripheralProposal> proposals;

  @override
  Widget build(BuildContext context) {
    if (proposals.isEmpty) {
      return const Text(
        'The scan found no region on this bus that any peripheral type in '
        'this Renode build fits.',
        style: TextStyle(color: AppTheme.textMuted, fontSize: 11, height: 1.4),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final p in proposals) ...[
          Text(
            '${p.peripheral.name}: ${p.peripheral.type}'
            '${_addressOf(p.peripheral)}',
            style: const TextStyle(
              color: AppTheme.textPrimary,
              fontSize: 11,
              fontFamily: 'monospace',
            ),
          ),
          const SizedBox(height: 4),
          Text(
            p.rationale,
            style: const TextStyle(
              color: AppTheme.textMuted,
              fontSize: 11,
              height: 1.4,
            ),
          ),
          if (p.ambiguous) ...[
            const SizedBox(height: 4),
            Text(
              'Ambiguous: the firmware evidence does not separate '
              '${[p.match, ...p.alternatives].nonNulls.map((m) => m.entry.replName).join(', ')}. '
              'Using this picks the first; the platform can be edited after.',
              style: TextStyle(
                color: Colors.orange.shade200,
                fontSize: 10,
                height: 1.4,
              ),
            ),
          ],
          const SizedBox(height: 10),
        ],
      ],
    );
  }
}

String _addressOf(PeripheralInstance p) {
  final addresses = p.attachment?.addresses ?? const <int>[];
  if (addresses.isEmpty) return '';
  return ' @ 0x${addresses.first.toRadixString(16)}';
}

/// Peripherals the scan found that drive no bus at all.
///
/// A systick, a fault unit, a DMA controller. They have nothing to do with
/// the decision above, and a Comms tab is the wrong place for them — but it
/// is the only place they surface today, and dropping the list would be the
/// only way to lose them. Kept, labelled for what it is, until the platform
/// gets a view of its own (TODO).
class _OffBusFindings extends ConsumerWidget {
  const _OffBusFindings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(peripheralDiscoveryProvider);
    if (state is! DiscoveryDone) return const SizedBox.shrink();

    final taken = {
      for (final p
          in ref.watch(currentEmulatorProvider)?.platform.peripherals ??
              const <PeripheralInstance>[])
        p.name,
    };
    final offBus = [
      for (final p in state.report.proposals)
        if (protocolOfType(p.peripheral.type) == null)
          if (!taken.contains(p.peripheral.name)) p,
    ];
    if (offBus.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'ALSO FOUND — NOT ON THIS BUS',
          style: TextStyle(
            color: AppTheme.textPrimary,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 2,
          ),
        ),
        const SizedBox(height: 4),
        const Text(
          'Regions the scan matched that drive no communication bus. They do '
          'not bear on the choice above; they are here because this is the '
          'only place they surface.',
          style: TextStyle(
            color: AppTheme.textMuted,
            fontSize: 11,
            height: 1.4,
          ),
        ),
        const SizedBox(height: 10),
        for (final p in offBus) ...[
          _ProposalRow(
            proposal: p,
            controller: ref.read(peripheralDiscoveryProvider.notifier),
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }
}
