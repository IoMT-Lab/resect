import '../../data/models/comms_assignment.dart';
import '../../data/models/platform_spec.dart';
import '../../orchestrator/comms/comms_session.dart' show protocolOfType;

/// The generic Renode device a forwarding hook hands its bytes to, plus the
/// anchored body the model starts from.
///
/// Forwarding is the alternative to modeling: instead of adding the matched
/// peripheral at its discovered address and letting the firmware's driver run,
/// the driver's entry points are hooked and their payload is handed to one of
/// the fork's register-less generic devices. The driver never runs, so none of
/// its register sequencing, interrupts or DMA has to be reproduced.
///
/// Everything here was checked against a running `renode:1.16.1-f47391a4`, not
/// read off the class declarations:
/// - `cpu.GetMachine()['sysbus.uart']` resolves the peripheral from inside a
///   hook.
/// - `ReceiveChar()` comes back as the tuple `(False, 0)` — IronPython turns
///   the C# `out` parameter into a second tuple member.
/// - `connector Connect sysbus.uart uart_term` binds an addressless generic to
///   a socket, which is what puts a host device on the far end.
/// - `Generic_UART @ sysbus 0x40005000` fails with `E21`: these devices
///   cannot be given an address, which is precisely why a hook, and not the
///   firmware's own driver, has to drive them.
class ForwardingTarget {
  /// Renode path of the device the hook forwards to, e.g. `sysbus.uart`.
  final String peripheralPath;

  /// Renode type of that device, e.g. `Generic_UART`.
  final String peripheralType;

  /// Which bus this serves.
  final CommsClass protocol;

  const ForwardingTarget({
    required this.peripheralPath,
    required this.peripheralType,
    required this.protocol,
  });

  /// The device's whole callable surface, one signature per line.
  ///
  /// Stated exhaustively in the prompt so the model has no reason to invent a
  /// method: these devices have no registers, so a wrong method name is the
  /// only way the hook can fail to compile.
  String get methodApi => switch (protocol) {
    CommsClass.uart =>
      '''
TransmitChar(byte)                 firmware -> host, one byte
TransmitBuffer(byte[])             firmware -> host, many bytes
ReceiveChar() -> (bool, byte)      host -> firmware, one byte
ReceiveBuffer(int) -> (bool, byte[])   host -> firmware, up to n bytes
CanReceive() -> bool               is anything waiting''',
    _ =>
      '''
Send(byte[], addCrc, minFrameSize)   firmware -> host, one frame
Receive() -> (bool, byte[])          host -> firmware, one frame
LinkUp                               is the link up''',
  };

  /// The body the model starts from. It is asked to fill in the register
  /// indices and the return contract, not to invent a hook.
  String get template => switch (protocol) {
    CommsClass.uart =>
      '''
import set_return_value
dev = cpu.GetMachine()['$peripheralPath']
# transmit: the byte to send is in one of the argument registers
chara = cpu.GetRegister(0).RawValue
dev.TransmitChar(chara)
setReturnValue(cpu, 0)''',
    _ =>
      '''
import set_return_value
import pointer
dev = cpu.GetMachine()['$peripheralPath']
# transmit: pointer and length come from the argument registers
buf = int(cpu.GetRegister(0).RawValue)
length = int(cpu.GetRegister(1).RawValue)
dev.Send(pointer.readData(cpu, buf, length), True, 0)
setReturnValue(cpu, 0)''',
  };

  /// Rendered as its own prompt section, after `## Target`.
  String promptSection() =>
      '''
## Forward to
Peripheral: $peripheralPath ($peripheralType)
Resolve it inside the hook with: cpu.GetMachine()['$peripheralPath']

This device has no registers. These are the only calls it answers:
$methodApi

Start from this body and change only what the target function requires:
```python
$template
```

Three mechanics, each measured on a running Renode rather than assumed:
- An `out` parameter comes back as a tuple member, not through a pointer:
  `got, ch = dev.ReceiveChar()`.
- `setReturnValue` is unsigned. A function whose C source returns `-1` is
  written `setReturnValue(cpu, 0xFFFFFFFF)`.
- `setReturnValue` is also what returns from the hook — it writes a Thumb
  `BX LR` at the function's entry on the loaded image. Do not write your own
  return sequence, and call it exactly once on every path.

End the body with your two claims about this function, in exactly this form,
as the last lines:
# resect-direction: transmit | receive | transfer
# resect-empty: <what the function gives back when no data is waiting, in
#   plain words — omit this line entirely for a transmit function>

The empty case is the one that fails silently. A receive function that answers
0 for "nothing waiting", where its caller treats 0 as a valid NUL byte,
corrupts the stream and raises no error. Read the decompilation for the branch
it takes when there is no data, and say what it returns there.
''';
}

/// System prompt for forwarding authorship.
///
/// The default [LlmHookGenerator.systemPrompt] cannot be reused: it tells the
/// model that touching the peripheral is the failure mode and that the right
/// answer for a driver function is `setReturnValue(cpu, 0)`. For a forwarding
/// hook, moving the payload *is* the job, so it needs its own instructions.
const forwardingSystemPrompt = '''
You are writing IronPython 2.7 code for a Renode hook. Renode installs the
code at the function's entry address; the hook runs INSTEAD OF the function
body when the firmware calls it.

# Your job: carry this function's payload to a generic device

The function in `## Target` is a driver entry point for a communication bus.
Its hardware is not modeled, so its register writes, status polling, interrupts
and DMA have nowhere to land. Instead, the device named in `## Forward to`
stands in for the far end, and your hook is the only thing connecting them.

So, unlike an ordinary substitute hook, you DO move data:
1. Read the arguments out of the registers named in `## Target`. Ghidra
   resolved those — use them, do not work them out from a calling convention.
2. Hand the payload to the device with one of the calls listed in
   `## Forward to`, or take a payload from it.
3. Return what this function's own callers expect, read out of its
   decompilation.

Do NOT replicate the driver: no register writes, no status polling, no
interrupt setup, no DMA. Those exist to drive hardware that is not there.

# Grounding
- The registers in `## Target` are authoritative. `r0` is not a guess.
- The decompilation in `## Project context` is the function's real source.
  Read the return values out of it, especially the no-data branch.
- Cite what you relied on with a `# from: ...` comment.

# Output rules
- Emit ONLY the Python body. No `def`, no markdown fence, no prose. The body
  executes top-down when the firmware calls the function.
- `import set_return_value` before calling `setReturnValue`; `import pointer`
  before calling `pointer.readData` / `pointer.writeData`.
- IronPython 2.7: no f-strings, `print` is a statement, `bytes(5)` is the
  string `'5'` and not five NUL bytes.
- The last lines are the `# resect-direction:` and `# resect-empty:` claims
  described in `## Forward to`.
''';

/// The claims a forwarding hook states about the function it replaced.
///
/// The model emits them as the last two comment lines of the body, which
/// keeps the output a single Python body — valid to install as-is — while
/// making both claims visible to anyone reading the hook. They are lifted
/// onto the [CommsAssignment] so the Comms tab can show them in words and a
/// human can disagree without reading Python.
class ForwardingClaims {
  final CommsDirection? direction;
  final String? emptyContract;

  const ForwardingClaims({this.direction, this.emptyContract});

  bool get isEmpty => direction == null && emptyContract == null;

  /// Read `# resect-direction:` and `# resect-empty:` out of [body].
  ///
  /// Tolerant on purpose: a model that omits a line, misspells a direction or
  /// writes the lines somewhere other than the end gives back what it did
  /// say, and nothing is invented for what it did not. A missing direction is
  /// "not established", which the Comms tab shows as such — that is a prompt
  /// to look, not a default to act on.
  factory ForwardingClaims.parse(String body) {
    CommsDirection? direction;
    String? empty;
    for (final raw in body.split('\n')) {
      final line = raw.trim();
      if (!line.startsWith('#')) continue;
      final text = line.substring(1).trim();
      if (text.startsWith('resect-direction:')) {
        final value = text.substring('resect-direction:'.length).trim();
        for (final d in CommsDirection.values) {
          if (d.name == value.toLowerCase()) direction = d;
        }
      } else if (text.startsWith('resect-empty:')) {
        final value = text.substring('resect-empty:'.length).trim();
        if (value.isNotEmpty) empty = value;
      }
    }
    return ForwardingClaims(direction: direction, emptyContract: empty);
  }
}

/// The generic devices present in [platform], keyed by the bus each serves.
///
/// A generic device in the platform *is* the decision to forward that bus:
/// these types carry no registers and cannot be given an address, so the
/// firmware's driver has no way to reach one. Something has to hook the
/// driver, or the device sits there doing nothing. Phase 7 of the comms plan
/// turns this into an explicit choice shown next to the modeled alternative;
/// until then, presence is the signal.
///
/// Ethernet is deliberately absent. `Generic_Ethernet` exists in the fork and
/// its frame API is already described above, but `withEndpoint` is UART-only,
/// so an Ethernet instance has no socket and nothing on the far end to carry
/// frames to. It joins when that lands.
Map<CommsClass, ForwardingTarget> forwardingTargetsIn(PlatformSpec platform) {
  final out = <CommsClass, ForwardingTarget>{};
  for (final p in platform.peripherals) {
    final type = p.type.split('.').last;
    if (type != 'Generic_UART') continue;
    final bus = p.attachment?.bus ?? 'sysbus';
    out[CommsClass.uart] = ForwardingTarget(
      peripheralPath: '$bus.${p.name}',
      peripheralType: type,
      protocol: CommsClass.uart,
    );
  }
  return out;
}

/// How a bus is being served, read off the platform.
///
/// The two are alternatives, not peers: hooking a driver function bypasses
/// every peripheral on its bus, so a platform carrying both a generic device
/// and a matched part is not "doing both" — the matched part is dead weight.
/// Something has to say so, which is why this reports them together.
class BusStrategies {
  /// Peripherals of this bus the firmware's own driver can reach: everything
  /// that is not one of the register-less generics. Non-empty means the
  /// modelled option is in effect.
  final List<PeripheralInstance> modelled;

  /// The generic device forwarding hooks hand their payload to, if the
  /// platform has one for this bus.
  final ForwardingTarget? forwarded;

  const BusStrategies({this.modelled = const [], this.forwarded});

  /// True when the platform carries both. The forwarding hooks win and the
  /// modelled peripherals are never reached.
  bool get conflicted => modelled.isNotEmpty && forwarded != null;

  bool get isEmpty => modelled.isEmpty && forwarded == null;
}

/// What [platform] currently does for [protocol].
BusStrategies strategiesIn(PlatformSpec platform, CommsClass protocol) {
  final forwarded = forwardingTargetsIn(platform)[protocol];
  return BusStrategies(
    modelled: [
      for (final p in platform.peripherals)
        if (protocolOfType(p.type) == protocol)
          if (!_isGeneric(p.type)) p,
    ],
    forwarded: forwarded,
  );
}

/// A register-less generic from the fork, as opposed to a modelled part.
///
/// Matched on the leaf name rather than a list of known types: the fork adds
/// these over time, and a `Generic_SPI` that lands next month should be read
/// as a generic without an edit here.
bool _isGeneric(String replType) =>
    replType.split('.').last.startsWith('Generic_');
