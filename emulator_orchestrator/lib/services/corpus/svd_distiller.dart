import 'package:xml/xml.dart';

/// One distilled peripheral: a compact, embeddable text block of its
/// register map. These are the highest-value corpus chunks for hook
/// synthesis — base address, register offsets/reset values, and field
/// bit ranges are exactly what a hook standing in for a peripheral
/// needs to return plausible values.
class SvdPeripheralChunk {
  const SvdPeripheralChunk({required this.name, required this.text});
  final String name;
  final String text;
}

/// One register of a peripheral, as the SVD declares it.
class SvdRegister {
  const SvdRegister({
    required this.name,
    required this.offset,
    this.resetValue,
    this.access,
  });

  final String name;

  /// Byte offset from the peripheral's base address.
  final int offset;

  /// Value the register holds out of reset.
  ///
  /// Covers most registers, but **not** the ones that matter most for a
  /// stalled boot: a status register the firmware spins on waiting for a
  /// ready or lock bit resets to "not ready", so seeding it from this value
  /// hangs the firmware exactly where hardware would not. Those need a
  /// value from a datasheet or from iteration; nothing here invents one.
  final int? resetValue;

  /// `read-only`, `write-only`, … as spelled in the SVD, or null.
  final String? access;
}

/// One peripheral of an SVD, as structure rather than prose.
class SvdPeripheral {
  const SvdPeripheral({
    required this.name,
    required this.baseAddress,
    required this.registers,
    this.description,
    this.derivedFrom,
    this.addressBlockSize,
  });

  final String name;
  final int baseAddress;
  final List<SvdRegister> registers;
  final String? description;
  final String? derivedFrom;

  /// Size of the peripheral's address block, when the SVD states one. This
  /// is what a `RegisterShim` should be sized to when no shipped Renode type
  /// matches.
  final int? addressBlockSize;

  Set<int> get offsets => registers.map((r) => r.offset).toSet();
}

/// Parse a CMSIS-SVD file into one text chunk per peripheral, or into
/// structure.
///
/// Handles `derivedFrom` (a peripheral inheriting another's registers)
/// and register-array `dim`. Uses `package:xml` — SVDs nest fields
/// several levels deep and a regex parse is a correctness trap.
///
/// [distill] produces the embedding text the corpus indexes. [parse] produces
/// the same information as data, for peripheral discovery to choose a Renode
/// type and a base address from. They walk the same elements; only [distill]
/// used to exist, which meant discovery could not reuse any of this and the
/// structure was flattened into prose and thrown away.
class SvdDistiller {
  const SvdDistiller();

  /// The device's peripherals as structure.
  List<SvdPeripheral> parse(String svdXml) {
    final doc = XmlDocument.parse(svdXml);
    final device = doc.rootElement;
    final periphs = device.findAllElements('peripheral').toList();
    final byName = <String, XmlElement>{
      for (final p in periphs)
        if (_text(p, 'name') != null) _text(p, 'name')!: p,
    };

    final out = <SvdPeripheral>[];
    for (final p in periphs) {
      final name = _text(p, 'name');
      final base = _int(_text(p, 'baseAddress'));
      if (name == null || base == null) continue;

      final derived = p.getAttribute('derivedFrom');
      final regHost = p.findElements('registers').isEmpty &&
              derived != null &&
              byName.containsKey(derived)
          ? byName[derived]!
          : p;

      final registers = <SvdRegister>[];
      for (final reg in regHost.findAllElements('register')) {
        final rName = _text(reg, 'name');
        final offset = _int(_text(reg, 'addressOffset'));
        if (rName == null || offset == null) continue;
        registers.add(SvdRegister(
          name: rName,
          offset: offset,
          resetValue: _int(_text(reg, 'resetValue')),
          access: _text(reg, 'access'),
        ));
      }

      final blocks = p.findElements('addressBlock');
      out.add(SvdPeripheral(
        name: name,
        baseAddress: base,
        registers: registers,
        description: _text(p, 'description'),
        derivedFrom: derived,
        addressBlockSize:
            blocks.isEmpty ? null : _int(_text(blocks.first, 'size')),
      ));
    }
    return out;
  }

  List<SvdPeripheralChunk> distill(String svdXml, {required String part}) {
    final doc = XmlDocument.parse(svdXml);
    final device = doc.rootElement;
    final deviceName = _text(device, 'name') ?? part;

    // Index peripherals by name for derivedFrom resolution.
    final periphs = device.findAllElements('peripheral').toList();
    final byName = <String, XmlElement>{
      for (final p in periphs)
        if (_text(p, 'name') != null) _text(p, 'name')!: p,
    };

    final chunks = <SvdPeripheralChunk>[];
    for (final p in periphs) {
      final name = _text(p, 'name');
      if (name == null) continue;
      final base = _text(p, 'baseAddress') ?? '';
      final desc = _text(p, 'description');

      // Registers come from this peripheral, or the one it derives from.
      var regHost = p;
      final derived = p.getAttribute('derivedFrom');
      if (p.findElements('registers').isEmpty &&
          derived != null &&
          byName.containsKey(derived)) {
        regHost = byName[derived]!;
      }

      final buf = StringBuffer()
        ..writeln('Peripheral: $name'
            '${derived != null ? ' (derived from $derived)' : ''} '
            '@ $base  [$deviceName]');
      if (desc != null && desc != name) buf.writeln('  $desc');

      for (final reg in regHost.findAllElements('register')) {
        final rName = _text(reg, 'name') ?? '?';
        final offset = _text(reg, 'addressOffset') ?? '';
        final reset = _text(reg, 'resetValue');
        final access = _text(reg, 'access');
        buf.write('  $rName  offset $offset');
        if (reset != null) buf.write('  reset $reset');
        if (access != null) buf.write('  ($access)');
        buf.writeln();
        final fields = reg.findAllElements('field').toList();
        if (fields.isNotEmpty) {
          final parts = <String>[];
          for (final f in fields.take(32)) {
            final fName = _text(f, 'name') ?? '?';
            final bit = _bitRange(f);
            parts.add(bit == null ? fName : '$fName$bit');
          }
          buf.writeln('    fields: ${parts.join(', ')}');
        }
      }
      chunks.add(SvdPeripheralChunk(name: name, text: buf.toString().trim()));
    }
    return chunks;
  }

  /// SVD numbers come as `0x40004000`, `0X...`, `#1010` (binary) or plain
  /// decimal, sometimes with a `UL`/`U` suffix.
  static int? _int(String? raw) {
    if (raw == null) return null;
    var t = raw.trim().replaceAll(RegExp(r'[uUlL]+$'), '');
    if (t.isEmpty) return null;
    if (t.startsWith('#')) return int.tryParse(t.substring(1), radix: 2);
    if (t.startsWith('0x') || t.startsWith('0X')) {
      return int.tryParse(t.substring(2), radix: 16);
    }
    return int.tryParse(t);
  }

  static String? _text(XmlElement e, String tag) {
    final els = e.findElements(tag);
    if (els.isEmpty) return null;
    final t = els.first.innerText.trim();
    return t.isEmpty ? null : t;
  }

  /// `[hi:lo]` from either bitRange, or offset+width, or lsb/msb.
  static String? _bitRange(XmlElement field) {
    final range = _text(field, 'bitRange');
    if (range != null) return range; // already like [7:0]
    final offset = _text(field, 'bitOffset');
    final width = _text(field, 'bitWidth');
    if (offset != null && width != null) {
      final o = int.tryParse(offset);
      final w = int.tryParse(width);
      if (o != null && w != null) {
        return w == 1 ? '[$o]' : '[${o + w - 1}:$o]';
      }
    }
    final lsb = _text(field, 'lsb');
    final msb = _text(field, 'msb');
    if (lsb != null && msb != null) return '[$msb:$lsb]';
    return null;
  }
}
