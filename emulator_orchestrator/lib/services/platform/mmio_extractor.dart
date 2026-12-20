/// Recovers memory-mapped register accesses from Ghidra decompilation.
///
/// This is the identification half of peripheral discovery. An unhandled
/// access at runtime only says *something is missing at this address* — it
/// cannot say *what*, and reacting to it by stubbing the function destroys the
/// later accesses that would have disambiguated. The firmware's own driver, on
/// the other hand, spells the whole thing out, and Ghidra renders MMIO as
/// absolute globals:
///
/// ```c
/// uart_init:    _DAT_40004010 = 0xd9;  _DAT_4000400c = 0xf;  _DAT_40004008 = 3;
/// uart_putc:    do { } while (_DAT_40004004 << 0x1f < 0);  _DAT_40004000 = param_1;
/// uart_rx_getc: if (_DAT_40004004 << 0x1e < 0) { uVar1 = _DAT_40004000 & 0xff; }
/// ```
///
/// From that: which offsets a peripheral has, which are written and which are
/// read, the literal values written, and — from the shift-and-test-sign idiom
/// — exactly which status bit the driver polls before it acts. The polled bit
/// is what separates peripherals whose register *offsets* are identical.
library;

/// A range of addresses the ELF itself says is ordinary memory.
///
/// Ghidra renders every absolute global the same way — a `_DAT_<hex>` — so a
/// constant in `.text` and a counter in `.bss` are indistinguishable from a
/// peripheral register by shape alone. The ELF section table distinguishes
/// them: anything inside a loaded section is backed by flash or RAM, so it is
/// not MMIO. Without this filter, discovery against the real DispensingCabinet
/// firmware pulled in 43 "registers" spread from `0x1284` to `0xe000ed30` and
/// collapsed into a single meaningless region.
class MappedRange {
  final int start;

  /// Inclusive, matching the ELF section table Ghidra reports.
  final int end;

  const MappedRange(this.start, this.end);

  bool contains(int address) => address >= start && address <= end;
}

/// One access to a memory-mapped address.
class MmioAccess {
  /// Absolute address, e.g. `0x40004004`.
  final int address;

  /// The symbol the access was found in.
  final String symbol;

  final bool isWrite;

  /// The literal written, when the right-hand side was a constant.
  /// Null for writes of a variable or parameter.
  final int? writtenValue;

  /// Bit index tested by the `x << N < 0` sign-test idiom, when the access
  /// appeared in one. Null otherwise.
  final int? testedBit;

  /// True when the access sits in a loop condition — i.e. the driver spins on
  /// it. Strong evidence the register is a status register.
  final bool polled;

  const MmioAccess({
    required this.address,
    required this.symbol,
    required this.isWrite,
    this.writtenValue,
    this.testedBit,
    this.polled = false,
  });

  Map<String, dynamic> toJson() => {
    'address': address,
    'symbol': symbol,
    'is_write': isWrite,
    if (writtenValue != null) 'written_value': writtenValue,
    if (testedBit != null) 'tested_bit': testedBit,
    if (polled) 'polled': true,
  };

  /// Tolerant: a row this build cannot read degrades rather than making the
  /// whole project fail to open. Evidence is worth less than the project.
  factory MmioAccess.fromJson(Map<String, dynamic> json) => MmioAccess(
    address: (json['address'] as num?)?.toInt() ?? 0,
    symbol: json['symbol'] as String? ?? '',
    isWrite: json['is_write'] as bool? ?? false,
    writtenValue: (json['written_value'] as num?)?.toInt(),
    testedBit: (json['tested_bit'] as num?)?.toInt(),
    polled: json['polled'] as bool? ?? false,
  );

  @override
  String toString() =>
      'MmioAccess(0x${address.toRadixString(16)}, '
      '${isWrite ? 'W' : 'R'}'
      '${writtenValue != null ? '=0x${writtenValue!.toRadixString(16)}' : ''}'
      '${testedBit != null ? ', bit $testedBit' : ''}'
      '${polled ? ', polled' : ''})';
}

/// A contiguous block of MMIO accesses that look like one peripheral.
class MmioRegion {
  /// Lowest address in the cluster. Offsets are measured from here, so if the
  /// driver never touches the peripheral's register 0 this base sits above the
  /// real one and no catalog type will fit — which surfaces as a `RegisterShim`
  /// proposal rather than as a wrong answer.
  final int base;

  final List<MmioAccess> accesses;

  const MmioRegion({required this.base, required this.accesses});

  Map<String, dynamic> toJson() => {
    'base': base,
    'accesses': accesses.map((a) => a.toJson()).toList(),
  };

  factory MmioRegion.fromJson(Map<String, dynamic> json) => MmioRegion(
    base: (json['base'] as num?)?.toInt() ?? 0,
    accesses: ((json['accesses'] as List<dynamic>?) ?? const [])
        .map((e) => MmioAccess.fromJson(e as Map<String, dynamic>))
        .toList(),
  );

  /// Offsets from [base], which is what a register map is matched against.
  Set<int> get offsets => accesses.map((a) => a.address - base).toSet();

  Set<String> get symbols => accesses.map((a) => a.symbol).toSet();

  /// Offsets the driver only ever reads — candidate status/data-in registers.
  Set<int> get readOnlyOffsets {
    final written = accesses
        .where((a) => a.isWrite)
        .map((a) => a.address - base)
        .toSet();
    return offsets.difference(written);
  }

  /// How far the touched registers reach past [base], in bytes. Used to size
  /// a `RegisterShim` to what the firmware actually uses rather than to an
  /// assumed page.
  int get span => offsets.reduce((a, b) => a > b ? a : b) + _accessWidth;

  /// Bits the driver polls, keyed by offset. The discriminator between
  /// peripherals with identical offsets.
  Map<int, Set<int>> get polledBits {
    final out = <int, Set<int>>{};
    for (final a in accesses) {
      if (a.testedBit == null) continue;
      (out[a.address - base] ??= <int>{}).add(a.testedBit!);
    }
    return out;
  }

  @override
  String toString() =>
      'MmioRegion(0x${base.toRadixString(16)}, offsets: '
      '${(offsets.toList()..sort()).map((o) => '0x${o.toRadixString(16)}').join(',')}, '
      'symbols: ${symbols.length})';
}

/// Ghidra writes MMIO globals as `DAT_40004004` or `_DAT_40004004`, and
/// occasionally with a type prefix such as `(*(uint *)0x40004004)`.
final _datRef = RegExp(r'\b_?DAT_([0-9a-fA-F]{6,8})\b');
final _castRef = RegExp(r'\*\s*\(\s*\w+\s*\*\s*\)\s*0x([0-9a-fA-F]{6,8})');

/// `_DAT_x << 0x1f < 0` — shift a bit into the sign position and test it.
/// On 32-bit values a shift of N tests bit `31 - N`.
final _shiftTest = RegExp(
  r'_?DAT_([0-9a-fA-F]{6,8})\s*<<\s*(0x[0-9a-fA-F]+|\d+)\s*<\s*0',
);

/// A write: the reference is the assignment target.
final _write = RegExp(r'\b_?DAT_([0-9a-fA-F]{6,8})\s*=\s*([^=;][^;]*);');

int? _parseInt(String s) {
  final t = s.trim();
  if (t.startsWith('0x') || t.startsWith('0X')) {
    return int.tryParse(t.substring(2), radix: 16);
  }
  return int.tryParse(t);
}

/// Extracts every MMIO access from one function's decompiled source.
List<MmioAccess> extractAccesses({
  required String symbol,
  required String source,
  Iterable<MappedRange> mapped = const [],
}) {
  final out = <MmioAccess>[];
  final seenWrite = <int>{};
  bool isMemory(int address) => mapped.any((m) => m.contains(address));

  // Writes first, so the same line is not also counted as a read.
  for (final m in _write.allMatches(source)) {
    final addr = int.parse(m.group(1)!, radix: 16);
    if (isMemory(addr)) continue;
    final rhs = m.group(2)!.trim();
    seenWrite.add(addr);
    out.add(
      MmioAccess(
        address: addr,
        symbol: symbol,
        isWrite: true,
        writtenValue: _parseInt(rhs),
      ),
    );
  }

  // Bit tests — these are reads, and they carry the polled-bit evidence.
  final lines = source.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    for (final m in _shiftTest.allMatches(line)) {
      final addr = int.parse(m.group(1)!, radix: 16);
      if (isMemory(addr)) continue;
      final shift = _parseInt(m.group(2)!) ?? 0;
      // A `do { } while (...)` or `while (...)` spins on the register.
      final looped =
          line.contains('while') || (i > 0 && lines[i - 1].contains('do'));
      out.add(
        MmioAccess(
          address: addr,
          symbol: symbol,
          isWrite: false,
          testedBit: 31 - shift,
          polled: looped,
        ),
      );
    }
  }

  // Remaining reads: any reference not already accounted for.
  for (final m in [
    ..._datRef.allMatches(source),
    ..._castRef.allMatches(source),
  ]) {
    final addr = int.parse(m.group(1)!, radix: 16);
    if (isMemory(addr)) continue;
    final already = out.any((a) => a.address == addr);
    if (already) continue;
    out.add(MmioAccess(address: addr, symbol: symbol, isWrite: false));
  }
  return out;
}

/// The width of one `IDoubleWordPeripheral` access, and the fallback cohesion
/// when the firmware gives no other evidence of its register stride.
const _accessWidth = 4;

/// The scale at which this firmware's own driver spaces its registers.
///
/// Taken as the largest gap between consecutive addresses *inside a single
/// function*: a routine that touches `0x40004008`, `0x4000400c` and
/// `0x40004010` demonstrates that registers 4 bytes apart belong to one
/// device. Nothing is assumed about the memory map; when no function touches
/// two distinct addresses there is no evidence at all and the bus access width
/// stands in.
///
/// The known failure mode is a single function that drives two devices — a
/// board-init routine poking a UART and a GPIO block — which inflates the
/// cohesion and merges them. That shows up downstream as a region no catalog
/// type covers.
int _cohesion(Iterable<MmioAccess> accesses) {
  final bySymbol = <String, Set<int>>{};
  for (final a in accesses) {
    (bySymbol[a.symbol] ??= <int>{}).add(a.address);
  }
  var widest = 0;
  for (final addrs in bySymbol.values) {
    if (addrs.length < 2) continue;
    final sorted = addrs.toList()..sort();
    for (var i = 1; i < sorted.length; i++) {
      final gap = sorted[i] - sorted[i - 1];
      if (gap > widest) widest = gap;
    }
  }
  return widest == 0 ? _accessWidth : widest;
}

/// Groups accesses into per-peripheral regions.
///
/// Clustering is by gaps in the addresses the firmware actually touched: a gap
/// wider than [_cohesion] starts a new region. An earlier version assumed one
/// peripheral per 4K page, which is an ARM convention rather than a
/// measurement. Asking Renode for a bound instead does not work either — of
/// the 394 shipped types that declare a register map, the largest declares a
/// register at offset 0x4004000 (`OpenTitan_PlatformLevelInterruptController`),
/// so a catalog-wide span would swallow an entire SoC into one region.
List<MmioRegion> groupIntoRegions(Iterable<MmioAccess> accesses) {
  final all = accesses.toList();
  if (all.isEmpty) return const [];

  final cohesion = _cohesion(all);
  final addresses = all.map((a) => a.address).toSet().toList()..sort();

  // Cluster boundaries: the lowest address of each run.
  final bases = <int>[addresses.first];
  for (var i = 1; i < addresses.length; i++) {
    if (addresses[i] - addresses[i - 1] > cohesion) bases.add(addresses[i]);
  }

  int baseFor(int address) {
    var chosen = bases.first;
    for (final b in bases) {
      if (b <= address) chosen = b;
    }
    return chosen;
  }

  final byBase = <int, List<MmioAccess>>{};
  for (final a in all) {
    (byBase[baseFor(a.address)] ??= []).add(a);
  }
  return byBase.entries
      .map((e) => MmioRegion(base: e.key, accesses: e.value))
      .toList()
    ..sort((a, b) => a.base.compareTo(b.base));
}

/// Convenience: run both passes over a whole decompilation set.
///
/// [mapped] comes from the ELF section table — pass it, or flash constants and
/// RAM globals are mistaken for registers.
List<MmioRegion> extractRegions(
  Map<String, String> decompilationsBySymbol, {
  Iterable<MappedRange> mapped = const [],
}) {
  final all = <MmioAccess>[];
  for (final e in decompilationsBySymbol.entries) {
    all.addAll(extractAccesses(symbol: e.key, source: e.value, mapped: mapped));
  }
  return groupIntoRegions(all);
}
