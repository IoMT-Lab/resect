import 'package:emulator_orchestrator/services/platform/mmio_extractor.dart';
import 'package:test/test.dart';

/// Verbatim Ghidra 12.2 output for the DispensingCabinet firmware, taken from
/// the artifact DB after a real headless extraction. Not hand-written: the
/// whole point is that the extractor copes with what Ghidra actually emits.
const _uartInit = '''
/* WARNING: Globals starting with '_' overlap smaller symbols at the same address */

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
/* WARNING: Globals starting with '_' overlap smaller symbols at the same address */

void uart_putc(undefined4 param_1)

{
  do {
  } while (_DAT_40004004 << 0x1f < 0);
  _DAT_40004000 = param_1;
  return;
}
''';

const _uartRxGetc = '''
/* WARNING: Globals starting with '_' overlap smaller symbols at the same address */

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

Map<String, String> get _dispensingCabinet => const {
      'uart_init': _uartInit,
      'uart_putc': _uartPutc,
      'uart_rx_getc': _uartRxGetc,
    };

void main() {
  group('extractAccesses', () {
    test('writes carry their literal value', () {
      final a = extractAccesses(symbol: 'uart_init', source: _uartInit);
      final writes = a.where((x) => x.isWrite).toList();
      expect(writes.map((w) => w.address).toSet(),
          {0x40004008, 0x40004010, 0x4000400c});
      final baud = writes.firstWhere((w) => w.address == 0x40004010);
      expect(baud.writtenValue, 0xd9);
      // CTRL is written twice — 0 to disable, then 3 to enable TX+RX.
      final ctrl = writes.where((w) => w.address == 0x40004008).toList();
      expect(ctrl.map((w) => w.writtenValue).toSet(), {0, 3});
    });

    test('a write of a parameter has no literal value', () {
      final a = extractAccesses(symbol: 'uart_putc', source: _uartPutc);
      final w = a.firstWhere((x) => x.isWrite);
      expect(w.address, 0x40004000);
      expect(w.writtenValue, isNull);
    });

    test('the shift-and-test-sign idiom recovers the polled bit', () {
      // `<< 0x1f` then `< 0` puts bit 0 in the sign position.
      final tx = extractAccesses(symbol: 'uart_putc', source: _uartPutc)
          .firstWhere((x) => x.testedBit != null);
      expect(tx.address, 0x40004004);
      expect(tx.testedBit, 0);
      expect(tx.isWrite, isFalse);
      expect(tx.polled, isTrue, reason: 'it sits in a do/while spin');

      // `<< 0x1e` is bit 1, and it is a plain if, not a spin.
      final rx = extractAccesses(symbol: 'uart_rx_getc', source: _uartRxGetc)
          .firstWhere((x) => x.testedBit != null);
      expect(rx.address, 0x40004004);
      expect(rx.testedBit, 1);
      expect(rx.polled, isFalse);
    });

    test('a plain read is recorded', () {
      final a = extractAccesses(symbol: 'uart_rx_getc', source: _uartRxGetc);
      final data = a.where((x) => x.address == 0x40004000).toList();
      expect(data, isNotEmpty);
      expect(data.every((x) => !x.isWrite), isTrue);
    });

    test('source with no MMIO yields nothing', () {
      expect(
        extractAccesses(
            symbol: 'add', source: 'int add(int a,int b){ return a+b; }'),
        isEmpty,
      );
    });
  });

  group('grouping into regions', () {
    test('the DispensingCabinet UART forms one region', () {
      final regions = extractRegions(_dispensingCabinet);
      expect(regions, hasLength(1));
      final r = regions.single;
      expect(r.base, 0x40004000);
      expect(r.offsets, {0x00, 0x04, 0x08, 0x0c, 0x10});
      expect(r.symbols, {'uart_init', 'uart_putc', 'uart_rx_getc'});
    });

    test('status register is read-only and carries both polled bits', () {
      final r = extractRegions(_dispensingCabinet).single;
      // 0x04 is never written — that is what makes it a status register.
      expect(r.readOnlyOffsets, contains(0x04));
      expect(r.polledBits[0x04], {0, 1});
    });

    test('separate peripherals land in separate regions', () {
      final regions = extractRegions(const {
        'uart_putc': 'void f(){ _DAT_40004000 = 1; }',
        'timer_start': 'void g(){ _DAT_40000000 = 1; }',
      });
      expect(regions.map((r) => r.base).toList(), [0x40000000, 0x40004000]);
    });

    test('clustering follows the firmware, not a 4K page boundary', () {
      // One driver whose registers straddle 0x40001000. Page-based clustering
      // split this in two; the gap between the accesses is 4, the same stride
      // the driver uses everywhere else, so it is one device.
      final regions = extractRegions(const {
        'eth_init': 'void f(){ _DAT_40000ff8 = 1; _DAT_40000ffc = 2; '
            '_DAT_40001000 = 3; }',
      });
      expect(regions, hasLength(1));
      expect(regions.single.base, 0x40000ff8);
      expect(regions.single.offsets, {0x00, 0x04, 0x08});
    });

    test('two devices inside one page are still two regions', () {
      // Page-based clustering merged these. The 0x100 gap is far wider than
      // the 4-byte stride the firmware itself demonstrates.
      final regions = extractRegions(const {
        'uart_init': 'void f(){ _DAT_40004000 = 1; _DAT_40004004 = 2; }',
        'gpio_init': 'void g(){ _DAT_40004100 = 1; _DAT_40004104 = 2; }',
      });
      expect(regions.map((r) => r.base).toList(),
          [0x40004000, 0x40004100]);
    });

    test('the region spans only what the firmware touched', () {
      final r = extractRegions(_dispensingCabinet).single;
      expect(r.span, 0x14, reason: 'offsets reach 0x10, plus one access width');
    });

    test('flash constants and RAM globals are not registers', () {
      // Ghidra renders every absolute global as _DAT_<hex>, so without the
      // ELF section table a .text constant and a .bss counter look exactly
      // like peripheral registers. Against the real DispensingCabinet
      // firmware that pulled 43 "registers" spanning 0x1284..0xe000ed30 into
      // a single region.
      const sources = {
        'cmd_stat': 'void f(){ x = _DAT_000007f8; _DAT_20000094 = 1; '
            '_DAT_40004000 = 2; }',
      };
      // Unfiltered it is worse than scattered: one function touching a
      // constant and a register makes the clustering scale enormous, so
      // everything collapses into a single region with a meaningless base.
      final unfiltered = extractRegions(sources);
      expect(unfiltered, hasLength(1));
      expect(unfiltered.single.base, 0x7f8);
      expect(unfiltered.single.offsets, contains(0x40004000 - 0x7f8));

      final filtered = extractRegions(sources, mapped: const [
        MappedRange(0x80, 0x19f8), // .text
        MappedRange(0x20000008, 0x2000039f), // .bss
      ]);
      expect(filtered, hasLength(1));
      expect(filtered.single.base, 0x40004000);
    });

    test('casts to an absolute address are picked up too', () {
      // Ghidra uses this form when it has no DAT_ symbol for the address.
      final a = extractAccesses(
          symbol: 'f', source: 'void f(){ x = *(uint *)0x40004004; }');
      expect(a.single.address, 0x40004004);
      expect(a.single.isWrite, isFalse);
    });
  });
}
