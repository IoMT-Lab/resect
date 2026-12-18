import 'dart:async';
import 'dart:convert';

import 'package:emulator_orchestrator/orchestrator/comms/comms_link_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/theme.dart';

/// Live view of one peripheral's byte traffic, with a line to type into.
///
/// This is the half of comms that was missing: the project could declare a
/// UART and Renode could open a terminal for it, but nothing in Resect was in
/// the byte path, so there was no way to see what the firmware printed or to
/// answer it. Output is whatever the firmware emits; input goes straight back
/// down the same socket.
///
/// Decoding is permissive on purpose. A UART carries bytes, not text, and
/// firmware emits partial lines, control characters and occasional garbage
/// during boot — a strict decode would throw on exactly the output a person
/// most wants to see.
class PeripheralTerminal extends StatefulWidget {
  const PeripheralTerminal({
    required this.link,
    super.key,
    this.maxLines = 500,
  });

  final PeripheralLink link;

  /// Lines retained. The view is a window on a stream, not a log.
  final int maxLines;

  @override
  State<PeripheralTerminal> createState() => _PeripheralTerminalState();
}

class _PeripheralTerminalState extends State<PeripheralTerminal> {
  final _lines = <_TerminalLine>[];
  final _scroll = ScrollController();
  final _input = TextEditingController();
  final _focus = FocusNode();
  final _partial = StringBuffer();

  StreamSubscription<List<int>>? _rx;
  StreamSubscription<List<int>>? _tx;

  @override
  void initState() {
    super.initState();
    _subscribe();
  }

  @override
  void didUpdateWidget(PeripheralTerminal old) {
    super.didUpdateWidget(old);
    if (old.link != widget.link) {
      _rx?.cancel();
      _tx?.cancel();
      _lines.clear();
      _partial.clear();
      _subscribe();
    }
  }

  void _subscribe() {
    _rx = widget.link.bytes.listen(_onOutput);
    _tx = widget.link.sent.listen((data) {
      // The firmware's driver decides whether to echo; most do not. Showing
      // what was sent is what makes the exchange readable.
      final text = utf8.decode(data, allowMalformed: true).trim();
      if (text.isNotEmpty) _append(_TerminalLine(text, sent: true));
    });
  }

  void _onOutput(List<int> data) {
    _partial.write(utf8.decode(data, allowMalformed: true));
    final text = _partial.toString();
    final parts = text.split('\n');
    // The tail is whatever has arrived since the last newline — not a
    // complete line yet, so hold it rather than rendering a torn one.
    _partial
      ..clear()
      ..write(parts.removeLast());
    for (final p in parts) {
      _append(_TerminalLine(p.replaceAll('\r', '')));
    }
  }

  void _append(_TerminalLine line) {
    if (!mounted) return;
    setState(() {
      _lines.add(line);
      if (_lines.length > widget.maxLines) {
        _lines.removeRange(0, _lines.length - widget.maxLines);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  void _send() {
    final text = _input.text;
    if (text.isEmpty) return;
    // CRLF: the common firmware line reader accepts either, and sending both
    // avoids a command sitting unterminated on a reader that wants CR.
    widget.link.writeString('$text\r\n');
    _input.clear();
    _focus.requestFocus();
  }

  @override
  void dispose() {
    _rx?.cancel();
    _tx?.cancel();
    _scroll.dispose();
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final connected = widget.link.isConnected;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(
                color: connected
                    ? const Color(0xFF66BB6A)
                    : AppTheme.textDisabled,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '${widget.link.peripheral} · tcp :${widget.link.port}',
              style: const TextStyle(
                  color: AppTheme.textPrimary, fontSize: 11, letterSpacing: 1),
            ),
            const Spacer(),
            if (_lines.isNotEmpty)
              TextButton(
                onPressed: () => setState(_lines.clear),
                child: const Text('Clear',
                    style: TextStyle(color: AppTheme.textMuted, fontSize: 11)),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Container(
          height: 220,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: AppTheme.bgCanvas,
            borderRadius: BorderRadius.circular(4),
            border: Border.all(color: AppTheme.border),
          ),
          child: _lines.isEmpty
              ? const Center(
                  child: Text(
                    'No traffic yet.',
                    style:
                        TextStyle(color: AppTheme.textMuted, fontSize: 11),
                  ),
                )
              : ListView.builder(
                  controller: _scroll,
                  itemCount: _lines.length,
                  itemBuilder: (context, i) {
                    final line = _lines[i];
                    return Text(
                      line.sent ? '> ${line.text}' : line.text,
                      style: TextStyle(
                        color: line.sent
                            ? const Color(0xFF7FB3FF)
                            : AppTheme.textPrimary,
                        fontSize: 11,
                        fontFamily: 'monospace',
                        height: 1.5,
                      ),
                    );
                  },
                ),
        ),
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
                    hintText: connected
                        ? 'Type and press Enter'
                        : 'Not connected',
                    hintStyle: const TextStyle(
                        color: AppTheme.textMuted, fontSize: 12),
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

class _TerminalLine {
  const _TerminalLine(this.text, {this.sent = false});
  final String text;
  final bool sent;
}
