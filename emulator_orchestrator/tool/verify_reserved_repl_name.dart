// Does Renode actually reject a peripheral named after a grammar keyword,
// and does the fix produce one it accepts?
//
// This reproduces the failure that took every run down before the machine
// loaded. Discovery derives a peripheral's name from the firmware's symbols,
// and `reset_handler` / `reset_vector` reduce to `reset` — which Renode's
// platform-description grammar reserves. The rendered .repl then fails with
//
//   Error E00: Syntax error, Unexpected reset.; expected entry
//
// so LoadPlatformDescription never succeeds and the run dies at restart.
//
// Needs a live Renode (RENODE_HOST / RENODE_PORT, default localhost:12345).
//
//   dart run tool/verify_reserved_repl_name.dart <base.repl> <firmware.elf>

import 'dart:io';

import 'package:emulator_orchestrator/orchestrator/engine/dart/dart_engine.dart';

var _failures = 0;

void _check(bool ok, String what) {
  stdout.writeln('${ok ? '  [ok]  ' : '  [XX]  '}$what');
  if (!ok) _failures++;
}

Future<String?> _loadPlatform(
    DartEngine engine, String elf, String repl) async {
  try {
    await engine.controller.load(elf, elf, replContent: repl);
    return null;
  } catch (e) {
    return '$e';
  }
}

Future<void> main(List<String> args) async {
  if (args.length < 2) {
    stderr.writeln('usage: dart run tool/verify_reserved_repl_name.dart '
        '<base.repl> <firmware.elf>');
    exit(2);
  }
  final base = File(args[0]).readAsStringSync();
  final elf = args[1];

  const line = 'Miscellaneous.OpenTitan_VerilatorSwTestStatus @ sysbus 0x1A00';
  final reserved = '$base\n\nreset: $line\n';
  final renamed = '$base\n\nreset0: $line\n';

  for (final (label, text, shouldLoad) in [
    ('a peripheral named "reset"', reserved, false),
    ('the same peripheral named "reset0"', renamed, true),
  ]) {
    stdout.writeln('\n== $label ==');
    final engine = DartEngine();
    await engine.lifecycle.start();
    await engine.controller.connect();
    final err = await _loadPlatform(engine, elf, text);
    if (shouldLoad) {
      _check(err == null, 'Renode loads it${err == null ? '' : ' — $err'}');
    } else {
      _check(err != null, 'Renode rejects it');
      _check(err != null && err.contains('Unexpected reset'),
          'and says so as a syntax error at the keyword');
    }
    await engine.lifecycle.stop();
  }

  stdout.writeln(_failures == 0 ? '\nPASS' : '\n$_failures FAILED');
  exit(_failures == 0 ? 0 : 1);
}
