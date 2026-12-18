import 'dart:convert';
import 'dart:io';

import 'package:emulator_orchestrator/services/platform/mmio_extractor.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_catalog.dart';
import 'package:emulator_orchestrator/services/platform/peripheral_matcher.dart';
import 'package:test/test.dart';

/// Verbatim Ghidra 12.2 output for the DispensingCabinet firmware. Same source
/// as mmio_extractor_test.dart — the point of this file is what the matcher
/// does with it, so the input must be the real thing.
const _uartInit = '''
void uart_init(void)

{
  _DAT_40004008 = 0;
  _DAT_40004010 = 0xd9;
  _DAT_4000400c = 0xf;
  _DAT_40004008 = 3;
  return;
}
''';

const _uartPutc = '''
void uart_putc(undefined4 param_1)

{
  do {
  } while (_DAT_40004004 << 0x1f < 0);
  _DAT_40004000 = param_1;
  return;
}
''';

const _uartRxGetc = '''
uint uart_rx_getc(void)

{
  uint uVar1;

  if (_DAT_40004004 << 0x1e < 0) {
    uVar1 = _DAT_40004000 & 0xff;
  }
  else {
    uVar1 = 0xffffffff;
  }
  return uVar1;
}
''';

/// The register maps of every UART type the pinned Renode actually ships,
/// captured from a live `renode:1.16.1-f47391a4` by the reflection query in
/// [catalogQueryCommand]. Not hand-written, and not a curated subset: all 45
/// types that expose a `Registers` enum are here, so the ranking is exercised
/// against the real field of candidates.
List<CatalogEntry> get _catalog {
  final raw = File('test/fixtures/renode_uart_catalog.json').readAsStringSync();
  return (jsonDecode(raw) as List<dynamic>)
      .map((e) => CatalogEntry.fromJson(e as Map<String, dynamic>))
      .toList();
}

MmioRegion get _uartRegion => extractRegions(const {
      'uart_init': _uartInit,
      'uart_putc': _uartPutc,
      'uart_rx_getc': _uartRxGetc,
    }).single;

void main() {
  test('the fixture is the live catalog, not a trimmed-down one', () {
    expect(_catalog, hasLength(45));
    // Both answers are present in the field, so the filter is doing work.
    expect(_catalog.where((e) => e.knownSize).length, 41);
  });

  group('rankCandidates', () {
    test('a type missing any touched offset is dropped, not ranked low', () {
      final ranked = rankCandidates(_uartRegion, _catalog);
      for (final m in ranked) {
        expect(m.explain.unknownOffsets, isEmpty);
      }
      // Covering the offsets is not rare — the ranking has real work to do.
      expect(ranked.length, greaterThan(10));
    });

    test('ranking is by unused registers alone, tightest first', () {
      final ranked = rankCandidates(_uartRegion, _catalog);
      final counts = ranked.map((m) => m.unusedRegisters).toList();
      expect(counts, orderedEquals(List.of(counts)..sort()));
      expect(counts.first, 0, reason: 'some type declares exactly these five');
    });

    test('every candidate offered can be declared at a bus address', () {
      // The region was found at an address, so a type that cannot be
      // registered at one is not an answer to it — whatever its registers say.
      final ranked = rankCandidates(_uartRegion, _catalog);
      expect(ranked, isNotEmpty);
      for (final m in ranked) {
        expect(m.entry.knownSize, isTrue, reason: m.entry.replName);
      }
    });

    test('the registerability filter is what removes the false tie', () {
      // Without it the catalog offers two tightest-fitting types; one of them
      // produces a platform Renode refuses to load.
      final unfiltered = _catalog
          .where((e) => _uartRegion.offsets.difference(e.offsets).isEmpty)
          .where((e) =>
              e.offsets.difference(_uartRegion.offsets).isEmpty)
          .toList();
      expect(unfiltered.length, 2);
      expect(unfiltered.where((e) => e.knownSize).length, 1);
    });
  });

  group('proposeFor', () {
    test('the evidence settles on a single type', () {
      final p = proposeFor(_uartRegion, _catalog);
      expect(p.ambiguous, isFalse);
      expect(p.tied, hasLength(1));
      expect(p.match!.unusedRegisters, 0,
          reason: 'it declares these five registers and nothing else');
      expect(p.match!.entry.knownSize, isTrue);
    });

    test('a genuine tie is reported rather than broken', () {
      // Two registerable types with identical maps: nothing in the evidence
      // separates them, and the proposal must say so instead of sorting one
      // to the top and calling it an answer.
      final twins = [
        const CatalogEntry(
          fullName: 'X.AlphaUart',
          replName: 'UART.AlphaUart',
          registers: {'Data': 0, 'Status': 4},
          knownSize: true,
        ),
        const CatalogEntry(
          fullName: 'X.BetaUart',
          replName: 'UART.BetaUart',
          registers: {'Rx': 0, 'Flags': 4},
          knownSize: true,
        ),
      ];
      final region = extractRegions(const {
        'adc_read': 'void f(){ _DAT_50000000 = 1; x = _DAT_50000004; }',
      }).single;
      final p = proposeFor(region, twins);
      expect(p.ambiguous, isTrue);
      expect(p.tied, hasLength(2));
      expect(p.rationale, contains('does not separate them'));
    });

    test('the instance is named after the firmware, not the type', () {
      final p = proposeFor(_uartRegion, _catalog);
      expect(p.peripheral.name, 'uart');
    });

    test('the peripheral lands at the observed base', () {
      final p = proposeFor(_uartRegion, _catalog);
      expect(p.peripheral.attachment?.addresses, [0x40004000]);
      expect(p.isShim, isFalse);
    });

    test('a lone symbol still names the device, not the routine', () {
      final region = extractRegions(const {
        'spi_transfer': 'void f(){ _DAT_40005000 = 1; }',
      }).single;
      final p = proposeFor(region, const []);
      expect(p.peripheral.name, 'spi');
    });

    test('symbols sharing no prefix fall back to the type name', () {
      final region = extractRegions(const {
        'main': 'void main(){ _DAT_40004000 = 1; '
            'x = _DAT_40004004; _DAT_40004008 = 3; '
            '_DAT_4000400c = 0; _DAT_40004010 = 1; }',
      }).single;
      final p = proposeFor(region, _catalog);
      expect(p.peripheral.name, isNot(contains('.')));
      expect(p.peripheral.name, anyOf(matches(RegExp(r'^[a-z0-9_]+$'))));
      expect(p.peripheral.name, isNot('main'));
    });

    test('no catalog fit yields a shim sized to what the firmware touched',
        () {
      final region = extractRegions(const {
        'adc_read': 'void f(){ _DAT_50000000 = 1; x = _DAT_50000004; }',
      }).single;
      final p = proposeFor(region, const []);
      expect(p.isShim, isTrue);
      expect(p.peripheral.type, 'RegisterShim');
      // Offsets 0x00 and 0x04 touched -> 0x08 bytes, not a 4K page.
      expect(p.peripheral.params['size'], '0x8');
    });
  });
}
