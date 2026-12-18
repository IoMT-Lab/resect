import 'package:emulator_orchestrator/core/symbol_tokens.dart';
import 'package:test/test.dart';

void main() {
  group('tokenize', () {
    test('snake_case splits on underscores', () {
      expect(tokenize('foo_bar_baz'), ['foo', 'bar', 'baz']);
    });

    test('CamelCase splits on lower→Upper boundaries', () {
      expect(tokenize('LcdSpiInit'), ['Lcd', 'Spi', 'Init']);
    });

    test('all-caps acronym followed by CamelCase: split before the new word', () {
      expect(tokenize('LPSPIMasterTransmit'), ['LPSPI', 'Master', 'Transmit']);
    });

    test('mixed snake + CamelCase', () {
      expect(
        tokenize('HAL_I2C_MasterTransmit'),
        ['HAL', 'I2C', 'Master', 'Transmit'],
      );
    });

    test('runs of all-caps without a trailing lowercase stay intact', () {
      expect(tokenize('LPSPI'), ['LPSPI']);
      expect(tokenize('USART1'), ['USART1']);
    });
  });
}
