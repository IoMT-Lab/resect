import '../../data/models/platform_spec.dart';

/// Renders a project's [PlatformSpec] onto its base `.repl`, producing the
/// derived platform description that actually boots.
///
/// ## What this does and does not do
///
/// The base text is copied **verbatim and unparsed**. Resect's peripherals are
/// appended after it. Nothing here reads the base file's syntax, which is why
/// the renderer is safe against the parts of Renode's registration grammar it
/// cannot itself emit — bundled platforms use `@ none`, size ranges
/// (`sysbus <0xFF0000, +0x10000>`) and registration objects
/// (`sysbus new Bus.BusMultiRegistration { ... }`). Those forms survive because
/// they pass through as text; the renderer only ever *writes* the simple form
/// (a type, optionally on a bus, optionally at addresses), which is all Resect
/// authors. It is not a round-tripper: it never reads a declaration back in.
///
/// Endpoint wiring — `CreateServerSocketTerminal`, `connector Connect`,
/// `PushSample` — is deliberately **not** emitted here. Those are runtime
/// Monitor commands, not platform description content, and are derived
/// separately.
///
/// The base `.repl` file on disk is never written. See [PlatformSpec].
String renderRepl({
  required String baseRepl,
  required PlatformSpec platform,
}) {
  _validate(platform.peripherals, baseReplNames(baseRepl));

  final base = baseRepl.endsWith('\n') ? baseRepl : '$baseRepl\n';
  if (platform.peripherals.isEmpty) return base;

  final buf = StringBuffer(base)
    ..writeln()
    ..writeln('// ${'=' * 68}')
    ..writeln('// Added by Resect. Edit the project, not this file —')
    ..writeln('// it is regenerated from the project every time it loads.')
    ..writeln('// ${'=' * 68}');

  for (final p in platform.peripherals) {
    buf
      ..writeln()
      ..writeln('${p.name}: ${p.type}${_attachment(p.attachment)}');
    for (final e in p.params.entries) {
      buf.writeln('    ${e.key}: ${e.value}');
    }
    for (final e in p.connections.entries) {
      buf.writeln('    ${e.key} -> ${e.value}');
    }
  }
  return buf.toString();
}

/// The clause after the type name.
///
/// - no attachment      → `` (declared, not registered)
/// - no addresses       → ` @ sysbus`
/// - one address        → ` @ sysbus 0x40012000`
/// - several addresses  → a braced block, one registration per line
String _attachment(PeripheralAttachment? a) {
  if (a == null) return '';
  if (a.addresses.isEmpty) return ' @ ${a.bus}';
  if (a.addresses.length == 1) return ' @ ${a.bus} ${_hex(a.addresses.single)}';
  final entries =
      a.addresses.map((addr) => '        ${a.bus} ${_hex(addr)}').join(';\n');
  return ' @ {\n$entries\n    }';
}

/// `0x` followed by uppercase hex, unpadded. Hand-written platforms are
/// inconsistent here (`0x40012000`, `0x00080000`, `0x0` all appear); the
/// renderer picks one spelling and holds it so output is deterministic and
/// diffable. The golden test pins it.
String _hex(int value) => '0x${value.toRadixString(16).toUpperCase()}';

/// The declaration labels already present in a base `.repl`.
///
/// This reads labels, not grammar: a declaration starts at column 0 with
/// `name:`, so the names can be collected without parsing any of the
/// registration forms the renderer deliberately leaves alone. Comment lines
/// and indented property lines are skipped.
///
/// It exists because the base is otherwise copied verbatim, so a peripheral
/// Resect appends under a name the base already uses produces
/// `E02: Variable 'uart' was already declared` and an unloadable platform.
/// Discovery hits this immediately: it names a device after the firmware's own
/// symbols, and `uart_putc`/`uart_init` give `uart`, which the DispensingCabinet
/// base `.repl` already uses for its `Generic_UART`.
Set<String> baseReplNames(String baseRepl) {
  final names = <String>{};
  for (final line in baseRepl.split('\n')) {
    if (line.isEmpty || line.startsWith(RegExp(r'[\s/]'))) continue;
    final m = RegExp(r'^([A-Za-z_][A-Za-z0-9_]*)\s*:').firstMatch(line);
    if (m != null) names.add(m.group(1)!);
  }
  return names;
}


/// Words the `.repl` grammar claims for itself, so none of them can be an
/// entry name.
///
/// Taken from Renode's own platform-description parser: `Renode.dll` carries
/// the grammar's keyword fields `<usingKeyword>`, `<localKeyword>`,
/// `<resetKeyword>`, `<initKeyword>`, `<preinitKeyword>`, `<newKeyword>` and
/// `<noneKeyword>`. Rendering one as a name produces
/// `Error E00: Syntax error, Unexpected reset.; expected entry`, and the whole
/// platform is rejected — which is how a discovered peripheral named after the
/// firmware's `reset_*` symbols took every run down before the machine loaded.
const replReservedNames = {
  'using',
  'local',
  'reset',
  'init',
  'preinit',
  'new',
  'none',
};

void _validate(List<PeripheralInstance> peripherals, Set<String> baseNames) {
  final seen = <String>{};
  for (final p in peripherals) {
    if (p.name.trim().isEmpty) {
      throw ArgumentError('Peripheral has an empty name; cannot render it.');
    }
    if (replReservedNames.contains(p.name.trim().toLowerCase())) {
      throw ArgumentError(
          'Peripheral "${p.name}" uses a name the .repl grammar reserves '
          '(${replReservedNames.join(', ')}). Renode rejects the whole '
          'platform with a syntax error before anything loads, so the name '
          'has to be resolved before rendering.');
    }
    if (p.type.trim().isEmpty) {
      throw ArgumentError(
          'Peripheral "${p.name}" has an empty type; cannot render it.');
    }
    if (baseNames.contains(p.name)) {
      throw ArgumentError(
          'Peripheral "${p.name}" clashes with a declaration already in the '
          'base .repl. Renode rejects the whole platform with E02, so the '
          'name has to be resolved before rendering — Resect will not pick a '
          'different one on its own.');
    }
    if (!seen.add(p.name)) {
      // Renode would take the last declaration and the project would boot a
      // machine the user did not describe. Refuse rather than emit it.
      throw ArgumentError(
          'Duplicate peripheral name "${p.name}" — a .repl cannot declare the '
          'same instance twice.');
    }
  }
}
