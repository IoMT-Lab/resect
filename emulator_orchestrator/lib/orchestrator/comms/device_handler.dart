import 'dart:convert';
import 'dart:typed_data';

/// Models the host-side device on the far end of a peripheral's endpoint.
///
/// ## Why this is bytes now
///
/// The old interface took a `resect_hooks.RequestMessage` and returned a
/// `ResponseMessage`, because comms virtualization intercepted the firmware
/// *above* its driver: a Python hook scraped the arguments of `i2c_read` and
/// shipped them to a Dart handler over UDP, and the firmware's own driver
/// never ran.
///
/// Under the modeled-peripheral model the driver does run. It talks to a real
/// Renode peripheral, and the peripheral talks to the host over a byte stream
/// (a socket terminal for UART) — so the only thing a host-side device sees,
/// and the only thing it can say back, is bytes. There is no per-call request
/// to branch on and no transaction framing to honour.
///
/// [onBytes] is called with whatever the firmware has emitted since the last
/// call, and returns whatever the device wants to send back. Returning an
/// empty list means "nothing to say", which is the normal case for a device
/// that only answers certain commands.
// ignore: one_member_abstracts
abstract class DeviceHandler {
  Future<List<int>> onBytes(Uint8List fromFirmware);
}

/// Listens and never answers.
///
/// The closest thing to the old `ZeroDeviceHandler`. "All reads return zero"
/// does not carry over to a byte stream — there is no read to answer — so the
/// equivalent stand-in is a device that is present but silent. This is the
/// default: attaching a host device must not change what the firmware sees
/// unless someone asked it to.
class SilentDeviceHandler implements DeviceHandler {
  const SilentDeviceHandler();

  @override
  Future<List<int>> onBytes(Uint8List fromFirmware) async => const [];
}

/// Sends every byte straight back.
///
/// Useful for proving a link end to end: if the firmware's own echo of its
/// prompt comes back round, the peripheral, the endpoint and the handler are
/// all wired up.
class EchoDeviceHandler implements DeviceHandler {
  const EchoDeviceHandler();

  @override
  Future<List<int>> onBytes(Uint8List fromFirmware) async => fromFirmware;
}

/// Replies to whole lines according to a table.
///
/// This is the seam the peripheral-interaction UI plugs into: the user
/// describes "when the firmware says X, answer Y" and it becomes one of these
/// without any new transport. Matching is on the trimmed line, so the handler
/// does not care whether the firmware terminates with CR, LF or both.
class ScriptedDeviceHandler implements DeviceHandler {
  ScriptedDeviceHandler(this.replies, {this.lineEnding = '\r\n'});

  /// Trimmed line the firmware sent -> text to send back.
  final Map<String, String> replies;

  final String lineEnding;

  final StringBuffer _pending = StringBuffer();

  @override
  Future<List<int>> onBytes(Uint8List fromFirmware) async {
    _pending.write(utf8.decode(fromFirmware, allowMalformed: true));
    final text = _pending.toString();
    final lines = text.split('\n');
    // The last element is whatever has arrived since the final newline; it is
    // not a complete line yet, so hold it until the rest turns up.
    _pending
      ..clear()
      ..write(lines.removeLast());

    final out = StringBuffer();
    for (final line in lines) {
      final reply = replies[line.trim()];
      if (reply != null) out.write('$reply$lineEnding');
    }
    return utf8.encode(out.toString());
  }
}
