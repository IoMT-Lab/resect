/// Matches observed MMIO access patterns against the register maps the
/// running Renode actually ships, producing a peripheral proposal.
///
/// The naive match — "does this type's map contain the offsets the firmware
/// touched" — is useless on its own. Measured against renode 1.16.1-f47391a4,
/// **28 of 45** UART types contain `{0x00, 0x04, 0x08, 0x0c, 0x10}`, because a
/// 96-register EFR32 contains them just as surely as a 5-register CMSDK does.
///
/// Two things narrow it, both measured rather than assumed:
///
/// 1. **Can the type be declared at a bus address at all.** Renode answers
///    this through `IKnownSize`; see [CatalogEntry.knownSize]. Skipping this
///    check is what produced a false tie on the DispensingCabinet firmware —
///    `GaislerAPBUART` declares the same five registers as `CMSDK_APB_UART`
///    but expects Gaisler plug-and-play registration, and a platform naming it
///    at `sysbus 0x40004000` fails to load. It was never a candidate.
/// 2. **How tightly the map fits** — the count of registers a candidate
///    declares that the driver never touched. That count is a measurement, so
///    it is the whole ranking.
///
/// 3. **What the firmware calls its own routines.** `uart_init` and
///    `uart_putc` say the device is a UART; [namespaceForRegion] turns that
///    into a Renode namespace through the existing comms classifier. Without
///    it, offsets alone leave `CMSDK_APB_UART` level with
///    `STM32_IndependentWatchdog`, `PL050`, `LiteX_ControlAndStatus` and
///    `EOSS3_SystemDMABridge` — all five declare exactly those five
///    registers.
///
/// Candidates still level after all three are a genuine tie, and a tie is
/// reported rather than broken: nothing left in the evidence separates them,
/// and inventing a preference would be guessing dressed as a score.
library;

import '../../data/models/platform_spec.dart';
import '../comms/comms_classifier.dart';
import 'mmio_extractor.dart';
import 'peripheral_catalog.dart';
import 'repl_renderer.dart' show replReservedNames;

class PeripheralMatch {
  final CatalogEntry entry;

  final MatchExplain explain;

  const PeripheralMatch({required this.entry, required this.explain});

  /// Fewer unused registers is a tighter fit. This is the entire ordering.
  int get unusedRegisters => explain.unusedRegisters;

  @override
  String toString() => '${entry.replName} ${explain.summary}';
}

/// Why a candidate placed as it did — carried so a proposal can be shown to
/// someone rather than asserted at them.
class MatchExplain {
  /// Offsets the firmware touched that the type does not declare. Any at all
  /// disqualifies the candidate: the driver is using a register the type has
  /// no notion of.
  final Set<int> unknownOffsets;

  /// Declared registers the firmware never touched. Not disqualifying — a
  /// driver need not exercise every register — but a large excess means a
  /// much bigger peripheral than the firmware is actually driving.
  final int unusedRegisters;

  const MatchExplain({
    required this.unknownOffsets,
    required this.unusedRegisters,
  });

  bool get viable => unknownOffsets.isEmpty;

  String get summary => viable
      ? 'covers all offsets, $unusedRegisters unused'
      : 'missing ${unknownOffsets.map((o) => '0x${o.toRadixString(16)}').join(',')}';
}

/// The Renode namespace the firmware's own symbol names point at, or null when
/// they say nothing.
///
/// Requires agreement: symbols pointing at different protocols cancel out
/// rather than letting one of them win on ordering.
String? namespaceForRegion(MmioRegion region) {
  const classifier = NamePatternCommsClassifier();
  final seen = <String>{};
  for (final symbol in region.symbols) {
    final ns = classifier.namespaceFor(symbol);
    if (ns != null) seen.add(ns);
  }
  return seen.length == 1 ? seen.single : null;
}

/// Ranks catalog entries against one observed region, tightest fit first.
///
/// Candidates that do not declare every offset the firmware touched are
/// dropped outright rather than ranked low.
List<PeripheralMatch> rankCandidates(
  MmioRegion region,
  Iterable<CatalogEntry> catalog,
) {
  final observed = region.offsets;
  final namespace = namespaceForRegion(region);
  final out = <PeripheralMatch>[];

  for (final entry in catalog) {
    // A type Renode cannot register at a bare bus address is not a candidate
    // for a region discovered at one, however well its registers line up.
    if (!entry.knownSize || !entry.defaultConstructible) continue;
    // When the firmware names the device, believe it.
    if (namespace != null && entry.replName.split('.').first != namespace) {
      continue;
    }
    final explain = MatchExplain(
      unknownOffsets: observed.difference(entry.offsets),
      unusedRegisters: entry.offsets.difference(observed).length,
    );
    if (!explain.viable) continue;
    out.add(PeripheralMatch(entry: entry, explain: explain));
  }

  out.sort((a, b) => a.unusedRegisters.compareTo(b.unusedRegisters));
  return out;
}

/// A peripheral Resect proposes adding to the platform, with the reasoning
/// that produced it.
class PeripheralProposal {
  final PeripheralInstance peripheral;

  /// Null when nothing in the catalog fit and a `RegisterShim` was emitted.
  final PeripheralMatch? match;

  /// Runners-up, so a UI can offer them instead of hiding the ambiguity.
  final List<PeripheralMatch> alternatives;

  final String rationale;

  /// True when the leading registerable candidates fit equally tightly, so the
  /// choice between them is arbitrary. Firmware evidence cannot always
  /// separate two types, and a tie must be shown rather than hidden behind a
  /// sort.
  ///
  /// It is not, however, a licence to stop early. On DispensingCabinet the
  /// first implementation reported a two-way tie that was an artifact of its
  /// own incomplete check — one of the two cannot be registered at a bus
  /// address. Before reporting a tie, be sure the evidence is exhausted.
  final bool ambiguous;

  const PeripheralProposal({
    required this.peripheral,
    required this.rationale,
    this.match,
    this.alternatives = const [],
    this.ambiguous = false,
  });

  bool get isShim => match == null;

  /// Every candidate that fits as tightly as the leader.
  List<PeripheralMatch> get tied => match == null
      ? const []
      : [
          match!,
          ...alternatives
              .where((a) => a.unusedRegisters == match!.unusedRegisters),
        ];
}

/// Proposes a peripheral for one observed region.
///
/// Falls back to `RegisterShim` sized to what the firmware actually touches
/// when no catalog entry covers the offsets — which is honest about not
/// knowing, and still gets the firmware past the unhandled access.
/// [taken] is the set of names already in use — the base `.repl`'s own
/// declarations plus anything proposed for earlier regions. A `.repl` name is
/// a label with no meaning attached, so a clash is resolved by suffixing
/// rather than by deciding anything about the hardware.
PeripheralProposal proposeFor(
  MmioRegion region,
  Iterable<CatalogEntry> catalog, {
  String? name,
  Set<String> taken = const {},
}) {
  final ranked = rankCandidates(region, catalog);
  final hex = region.base.toRadixString(16);

  if (ranked.isEmpty) {
    return PeripheralProposal(
      peripheral: PeripheralInstance(
        name: _unique(name ?? _nameFromSymbols(region) ?? 'periph_$hex', taken),
        type: 'RegisterShim',
        attachment: PeripheralAttachment(addresses: [region.base]),
        params: {'size': '0x${region.span.toRadixString(16)}'},
        origin: PeripheralOrigin.generated,
      ),
      rationale: 'No shipped peripheral type declares all of '
          '${_fmt(region.offsets)}; emitting a RegisterShim so the firmware '
          'gets past the unhandled access. Touched by '
          '${region.symbols.join(', ')}.',
    );
  }

  final best = ranked.first;
  final tied =
      ranked.where((r) => r.unusedRegisters == best.unusedRegisters).toList();
  return PeripheralProposal(
    ambiguous: tied.length > 1,
    peripheral: PeripheralInstance(
      name: _unique(
          name ?? _nameFromSymbols(region) ?? _nameFromType(best.entry), taken),
      type: best.entry.replName,
      attachment: PeripheralAttachment(addresses: [region.base]),
      origin: PeripheralOrigin.discovered,
    ),
    match: best,
    alternatives: ranked.skip(1).take(4).toList(),
    rationale: tied.length > 1
        ? '${tied.length} types declare exactly the offsets '
            '${_fmt(region.offsets)} and nothing more '
            '(${tied.map((r) => r.entry.replName).join(', ')}). '
            'The firmware evidence does not separate them — pick one.'
        : '${best.entry.replName} is the tightest fit for '
            '${_fmt(region.offsets)} used by ${region.symbols.join(', ')}: '
            '${best.unusedRegisters} declared register(s) left unused.',
  );
}

String _fmt(Set<int> offs) =>
    (offs.toList()..sort()).map((o) => '0x${o.toRadixString(16)}').join(', ');

/// The firmware's own name for the device, taken as the longest common prefix
/// of the symbols that touch the region: `uart_init`, `uart_putc` and
/// `uart_rx_getc` give `uart`.
///
/// Returns null when the symbols share nothing, which is the only case where
/// the caller has to fall back to naming the instance after its type.
String? _nameFromSymbols(MmioRegion region) {
  final symbols = region.symbols.toList()..sort();
  if (symbols.isEmpty) return null;
  var prefix = symbols.first;
  for (final s in symbols.skip(1)) {
    var i = 0;
    while (i < prefix.length && i < s.length && prefix[i] == s[i]) {
      i++;
    }
    prefix = prefix.substring(0, i);
  }
  // Drop the trailing routine word: the shared prefix of `uart_putc` and
  // `uart_puts` is `uart_put`, which names what the driver does rather than
  // what it drives. A lone symbol gets the same treatment, so `uart_putc`
  // alone still yields `uart`.
  final cut = prefix.lastIndexOf('_');
  prefix = cut <= 0 ? '' : prefix.substring(0, cut);
  prefix = prefix.replaceAll(RegExp(r'^_+|_+$'), '');
  return prefix.isEmpty ? null : prefix.toLowerCase();
}

/// Renode requires declaration names to be unique within a platform, and a
/// clash is fatal: `E02: Variable 'uart' was already declared` rejects the
/// whole `.repl`. Discovery names devices after the firmware's own symbols, so
/// `uart_init`/`uart_putc` give `uart` — which is exactly what a base `.repl`
/// tends to call its UART already.
///
/// The suffix carries no meaning. The name is a label used to refer to the
/// device in Monitor commands; nothing about the hardware is being asserted by
/// calling it `uart0` instead of `uart`.
String _unique(String name, Set<String> taken) {
  // A name the grammar reserves is not a clash — it is a syntax error that
  // rejects the entire platform. Discovery derives names from the firmware's
  // symbols, and `reset_handler`/`reset_vector` reduce to exactly `reset`.
  if (replReservedNames.contains(name.toLowerCase())) {
    return _unique('${name}0', taken);
  }
  if (!taken.contains(name)) return name;
  for (var i = 0;; i++) {
    final candidate = '$name$i';
    if (!taken.contains(candidate)) return candidate;
  }
}

/// `UART.CMSDK_APB_UART` -> `cmsdk_apb_uart`.
String _nameFromType(CatalogEntry entry) =>
    entry.replName.split('.').last.toLowerCase();
