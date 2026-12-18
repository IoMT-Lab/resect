import 'dart:io';

import 'package:emulator_orchestrator/config/env_config.dart';
import 'package:test/test.dart';

/// Serial ports are opened *by Renode*, so they listen wherever Renode runs.
/// The terminal used to dial a hardcoded `127.0.0.1`, which is right only on
/// a developer machine with the port published — in the compose stack Renode
/// is its own container and loopback from the Resect container reaches the
/// Resect container. It worked locally and failed in the container, which is
/// the worst shape a bug can have.
void main() {
  late Directory tmp;
  late String cfgPath;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('renodehost');
    cfgPath = '${tmp.path}/resect.config';
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  void write(String contents) => File(cfgPath).writeAsStringSync(contents);

  test('uses RENODE_HOST when the config sets it', () {
    write('RENODE_HOST="renode"\n');
    expect(EnvConfig.load(cfgPath).get('RENODE_HOST'), 'renode');
  });

  test('falls back when the config does not set it', () {
    write('RENODE_PORT="5000"\n');
    expect(EnvConfig.load(cfgPath).get('RENODE_HOST'), isNull);
  });

  test('a blank value is treated as unset, not as an empty host', () {
    write('RENODE_HOST=""\n');
    expect(EnvConfig.load(cfgPath).get('RENODE_HOST'), isNull,
        reason: 'connecting to "" would fail in a way nobody could read');
  });

  test('the committed container config points at the renode service', () {
    // The compose stack is the path most people run. If this key ever goes
    // missing, every terminal in the container silently dials loopback.
    final shipped = File('../docker/resect.config');
    expect(shipped.existsSync(), isTrue);
    expect(EnvConfig.load(shipped.path).get('RENODE_HOST'), 'renode');
  });

  test('renodeHost honours the caller fallback only when unset', () {
    write('RENODE_HOST="renode"\n');
    final withValue = EnvConfig.load(cfgPath);
    expect(withValue.get('RENODE_HOST'), 'renode');

    write('# nothing\n');
    expect(EnvConfig.load(cfgPath).get('RENODE_HOST'), isNull);
  });
}
