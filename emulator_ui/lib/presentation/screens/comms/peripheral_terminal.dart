import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/theme.dart';
import '../../../providers/uart_terminal_buffer.dart';

/// Live view of one peripheral's byte traffic, with a line to type into.
///
/// This is the half of comms that was missing: the project could declare a
/// UART and Renode could open a terminal for it, but nothing in Resect was in
/// the byte path, so there was no way to see what the firmware printed or to
/// answer it.
///
/// The widget is a view over a [UartTerminalBuffer] and owns no scrollback of
/// its own. That split exists because the buffer has to outlive the
/// connection — the synthesizer resets Renode every iteration, which takes the
/// socket terminal with it — and because it makes the terminal renderable
/// without real IO, which a widget test's fake clock cannot drive.
class PeripheralTerminal extends StatefulWidget {
  const PeripheralTerminal({
    required this.buffer,
    super.key,
    this.outputHeight,
  });

  final UartTerminalBuffer buffer;

  /// Fixed height for the output area, for callers that place this inside an
  /// unbounded scroller — the Comms tab puts one per peripheral in a
  /// `ListView`, where filling is meaningless. Null means fill the space the
  /// parent gives, which is what a full-height rail wants.
  final double? outputHeight;

  @override
  State<PeripheralTerminal> createState() => _PeripheralTerminalState();
}

class _PeripheralTerminalState extends State<PeripheralTerminal> {
  final _scroll = ScrollController();
  final _input = TextEditingController();
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    widget.buffer.addListener(_onBuffer);
  }

  @override
  void didUpdateWidget(PeripheralTerminal old) {
    super.didUpdateWidget(old);
    if (old.buffer != widget.buffer) {
      old.buffer.removeListener(_onBuffer);
      widget.buffer.addListener(_onBuffer);
    }
  }

  void _onBuffer() {
    if (!mounted) return;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  void _send() {
    final text = _input.text;
    if (text.isEmpty) return;
    widget.buffer.send(text);
    _input.clear();
    _focus.requestFocus();
  }

  @override
  void dispose() {
    widget.buffer.removeListener(_onBuffer);
    _scroll.dispose();
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  Widget _sized(Widget child) => widget.outputHeight == null
      ? Expanded(child: child)
      : SizedBox(height: widget.outputHeight, child: child);

  @override
  Widget build(BuildContext context) {
    final buffer = widget.buffer;
    final connected = buffer.isConnected;
    final lines = buffer.lines;
    final port = buffer.port;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color:
                    connected ? const Color(0xFF66BB6A) : AppTheme.textDisabled,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                port == null
                    ? buffer.peripheral
                    : '${buffer.peripheral} · tcp :${port.port}',
                style: const TextStyle(
                    color: AppTheme.textPrimary,
                    fontSize: 11,
                    letterSpacing: 1),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (lines.isNotEmpty)
              TextButton(
                onPressed: buffer.clear,
                child: const Text('Clear',
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 11)),
              ),
          ],
        ),
        const SizedBox(height: 6),
        _sized(Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: AppTheme.bgCanvas,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: AppTheme.border),
          ),
          child: lines.isEmpty
              ? Center(
                  child: Text(
                    connected
                        ? 'No traffic yet.'
                        : 'Not connected. The terminal opens when a run '
                            'starts — the endpoint only exists while the '
                            'machine is up.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: AppTheme.textMuted, fontSize: 11, height: 1.4),
                  ),
                )
              : ListView.builder(
                  controller: _scroll,
                  itemCount: lines.length,
                  itemBuilder: (context, i) {
                    final line = lines[i];
                    return Text(
                      line.sent ? '> ${line.text}' : line.text,
                      style: TextStyle(
                        color: line.notice
                            ? AppTheme.textMuted
                            : line.sent
                                ? const Color(0xFF7FB3FF)
                                : AppTheme.textPrimary,
                        fontSize: 11,
                        fontFamily: 'monospace',
                        fontStyle:
                            line.notice ? FontStyle.italic : FontStyle.normal,
                        height: 1.5,
                      ),
                    );
                  },
                ),
        )),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: Focus(
                onKeyEvent: (node, event) {
                  if (event is KeyDownEvent &&
                      event.logicalKey == LogicalKeyboardKey.enter) {
                    _send();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: TextField(
                  controller: _input,
                  focusNode: _focus,
                  enabled: connected,
                  style: const TextStyle(
                      color: AppTheme.textPrimary,
                      fontSize: 12,
                      fontFamily: 'monospace'),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText:
                        connected ? 'Type and press Enter' : 'Not connected',
                    hintStyle:
                        const TextStyle(color: AppTheme.textMuted, fontSize: 12),
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 10),
                    border: const OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => _send(),
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: connected ? _send : null,
              child: const Text('Send'),
            ),
          ],
        ),
      ],
    );
  }
}
