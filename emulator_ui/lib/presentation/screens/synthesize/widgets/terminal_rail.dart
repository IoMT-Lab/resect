import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/theme.dart';
import '../../../../providers/uart_terminal_provider.dart';
import '../../comms/peripheral_terminal.dart';

/// Which UART the rail is showing, when the platform has more than one.
final selectedTerminalProvider = StateProvider<String?>((ref) => null);

/// Whether the rail is expanded. Mirrors the trace sidebar's toggle — a
/// per-session answer, distinct from the persisted "do I ever want this"
/// preference.
final terminalRailExpandedProvider = StateProvider<bool>((ref) => true);

/// Live view of the firmware's console during a run, with a line to type into.
///
/// Renders only when the project's platform exposes a UART through a socket
/// endpoint, which is read off `PlatformSpec` — so it appears for any firmware
/// with a discovered UART and stays out of the way for firmware without one.
/// Nothing here knows which firmware is loaded.
class TerminalRail extends ConsumerWidget {
  const TerminalRail({super.key});

  static const double width = 340;
  static const double collapsedWidth = 36;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final endpoints = ref.watch(terminalEndpointsProvider);
    if (endpoints.isEmpty) return const SizedBox.shrink();

    final expanded = ref.watch(terminalRailExpandedProvider);
    return SizedBox(
      width: expanded ? width : collapsedWidth,
      child: DecoratedBox(
        decoration: const BoxDecoration(
          border: Border(left: BorderSide(color: AppTheme.border)),
        ),
        child: expanded
            ? _Expanded(endpoints: endpoints)
            : _Collapsed(connected: endpoints.any((e) => e.isConnected)),
      ),
    );
  }
}

class _Collapsed extends ConsumerWidget {
  const _Collapsed({required this.connected});

  final bool connected;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Column(
        children: [
          IconButton(
            tooltip: 'Show terminal',
            icon: const Icon(Icons.chevron_left,
                size: 18, color: AppTheme.textMuted),
            onPressed: () =>
                ref.read(terminalRailExpandedProvider.notifier).state = true,
          ),
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color:
                  connected ? const Color(0xFF66BB6A) : AppTheme.textDisabled,
              shape: BoxShape.circle,
            ),
          ),
        ],
      );
}

class _Expanded extends ConsumerWidget {
  const _Expanded({required this.endpoints});

  final List<TerminalEndpoint> endpoints;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final selectedName = ref.watch(selectedTerminalProvider);
    final selected = endpoints.firstWhere(
      (e) => e.peripheral == selectedName,
      orElse: () => endpoints.first,
    );

    return Padding(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Text(
                'TERMINAL',
                style: TextStyle(
                  color: AppTheme.textPrimary,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 2,
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: 'Hide terminal',
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.chevron_right,
                    size: 18, color: AppTheme.textMuted),
                onPressed: () => ref
                    .read(terminalRailExpandedProvider.notifier)
                    .state = false,
              ),
            ],
          ),
          // A selector only when there is a choice to make.
          if (endpoints.length > 1) ...[
            const SizedBox(height: 4),
            DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: selected.peripheral,
                isDense: true,
                isExpanded: true,
                dropdownColor: AppTheme.bgPanel,
                style: const TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 11,
                    fontFamily: 'monospace'),
                items: [
                  for (final e in endpoints)
                    DropdownMenuItem(
                      value: e.peripheral,
                      child: Text('${e.peripheral} · tcp :${e.port}'),
                    ),
                ],
                onChanged: (v) => ref
                    .read(selectedTerminalProvider.notifier)
                    .state = v,
              ),
            ),
          ],
          const SizedBox(height: 8),
          Expanded(
            child: PeripheralTerminal(
              key: ValueKey(selected.peripheral),
              buffer: ref
                  .read(uartTerminalControllerProvider)
                  .bufferFor(selected.peripheral),
            ),
          ),
        ],
      ),
    );
  }
}
