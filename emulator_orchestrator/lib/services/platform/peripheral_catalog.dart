/// The register maps of every peripheral type the running Renode actually
/// ships, read out of the build itself.
///
/// The alternative — a table of maps typed in from reading Renode's C# — would
/// be the same hand-work relocated into a data file, and would drift the
/// moment the engine was upgraded. Instead the Monitor's `python` command plus
/// .NET reflection reads each type's register enum from the loaded
/// `Infrastructure` assembly:
///
/// ```
/// t = asm.GetType('Antmicro.Renode.Peripherals.UART.CMSDK_APB_UART')
/// r = t.GetNestedType('Registers', BindingFlags.NonPublic)
/// -> [('Data', 0), ('Status', 4), ('Control', 8), ('Interrupts', 12), ('BaudRateDiv', 16)]
/// ```
///
/// Measured against renode 1.16.1-f47391a4: of 526 `IDoubleWordPeripheral`
/// types, 394 (75%) expose a `Registers` enum; of 57 UART types, 45 (79%).
/// Types without one are simply absent from the catalog — they cannot be
/// matched on offsets, and the caller falls back to `RegisterShim`.
library;

import 'dart:convert';

/// One peripheral type and the register map it declares.
class CatalogEntry {
  /// Full .NET type name, e.g. `Antmicro.Renode.Peripherals.UART.CMSDK_APB_UART`.
  final String fullName;

  /// The name as a `.repl` spells it, e.g. `UART.CMSDK_APB_UART` — the last
  /// namespace segment plus the type name.
  final String replName;

  /// Register name to offset.
  final Map<String, int> registers;

  /// Whether the type implements `Antmicro.Renode.Peripherals.IKnownSize`.
  ///
  /// This decides whether `name: Type @ sysbus 0xADDR` resolves at all. A type
  /// without it carries no size, so Renode cannot build a registration point
  /// from a bare address and rejects the platform with
  /// `E21: Could not find any suitable constructor for this registration
  /// point.` Such a type is usually bound to a vendor bus instead —
  /// `GaislerAPBUART` implements `IGaislerAPB` and expects plug-and-play
  /// registration, not a Cortex-M system bus.
  ///
  /// Matching on register offsets alone cannot see this, and does not: it
  /// ranked `GaislerAPBUART` level with `CMSDK_APB_UART` on the
  /// DispensingCabinet firmware, where the Gaisler platform does not load.
  final bool knownSize;

  /// Whether some constructor takes nothing but the machine (everything else
  /// optional).
  ///
  /// A declaration Resect writes supplies no constructor arguments, so a type
  /// with a required parameter cannot be used without knowing what to pass.
  /// `CRC.STM32_CRC` needs a `series`, and Renode rejects the platform with a
  /// constructor-selection report rather than a one-line error.
  final bool defaultConstructible;

  const CatalogEntry({
    required this.fullName,
    required this.replName,
    required this.registers,
    this.knownSize = false,
    this.defaultConstructible = true,
  });

  Set<int> get offsets => registers.values.toSet();

  factory CatalogEntry.fromJson(Map<String, dynamic> j) => CatalogEntry(
        fullName: j['fullName'] as String,
        replName: j['replName'] as String,
        registers: (j['registers'] as Map<String, dynamic>)
            .map((k, v) => MapEntry(k, (v as num).toInt())),
        knownSize: j['knownSize'] as bool? ?? false,
        defaultConstructible: j['defaultConstructible'] as bool? ?? true,
      );

  Map<String, dynamic> toJson() => {
        'fullName': fullName,
        'replName': replName,
        'registers': registers,
        'knownSize': knownSize,
        'defaultConstructible': defaultConstructible,
      };

  @override
  String toString() => 'CatalogEntry($replName, ${registers.length} regs)';
}

/// Builds the IronPython one-liner that dumps the catalog as JSON.
///
/// Run through the Monitor (`exec-monitor`, which Resect already uses for
/// every other command) and parse the printed JSON. Kept as a pure function so
/// it can be tested without a running engine.
String catalogQueryCommand({String? namespaceSuffix}) {
  final filter = namespaceSuffix == null
      ? ''
      : " and t.Namespace.endswith('.$namespaceSuffix')";
  // One expression, no exec() and no double quotes: the Monitor terminates
  // the python argument at the first unescaped '"', so an embedded
  // exec("...") silently truncates the command into a syntax error.
  const reg = "t.GetNestedType('Registers', R.NonPublic|R.Public)";
  // A declaration Resect writes supplies no constructor arguments, so a type
  // is only usable if some constructor needs nothing but the machine. Renode
  // reports the alternative as a constructor-selection report, e.g.
  // `STM32_CRC`'s required `series` parameter, and refuses the platform.
  const ctorOk = "any([all([p.IsOptional or p.ParameterType.Name.endswith"
      "('IMachine') for p in c.GetParameters()]) for c in t.GetConstructors()])";
  final py = 'import System,json;'
      'R=System.Reflection.BindingFlags;'
      'asm=[a for a in System.AppDomain.CurrentDomain.GetAssemblies() '
      "if a.GetName().Name=='Infrastructure'][0];"
      "I=asm.GetType('Antmicro.Renode.Peripherals.Bus.IDoubleWordPeripheral');"
      "K=asm.GetType('Antmicro.Renode.Peripherals.IKnownSize');"
      'ts=[t for t in asm.GetTypes() if I.IsAssignableFrom(t) '
      'and not t.IsAbstract and not t.IsInterface and t.Namespace$filter];'
      "out=[{'fullName':t.FullName,"
      "'replName':t.Namespace.split('.')[-1]+'.'+t.Name,"
      "'knownSize':K.IsAssignableFrom(t),"
      "'defaultConstructible':$ctorOk,"
      "'registers':dict(zip([str(n) for n in System.Enum.GetNames($reg)],"
      '[int(v) for v in System.Enum.GetValues($reg)]))} '
      'for t in ts if $reg is not None];'
      "print('CATALOG_JSON:'+json.dumps(out))";
  return 'python "$py"';
}

/// Pulls the JSON payload out of whatever the Monitor echoed back.
///
/// The Monitor replays the command and appends a prompt, so the payload is
/// found by its marker rather than by assuming the response is clean.
List<CatalogEntry> parseCatalogResponse(String monitorOutput) {
  const marker = 'CATALOG_JSON:';
  // Take the LAST occurrence: the first is the echoed command itself.
  final idx = monitorOutput.lastIndexOf(marker);
  if (idx < 0) {
    throw const FormatException(
        'No CATALOG_JSON marker in the Monitor response. The python command '
        'may have failed — check that the Infrastructure assembly is loaded.');
  }
  final tail = monitorOutput.substring(idx + marker.length);
  final start = tail.indexOf('[');
  if (start < 0) throw const FormatException('Catalog marker had no JSON array');
  var depth = 0;
  for (var i = start; i < tail.length; i++) {
    if (tail[i] == '[') depth++;
    if (tail[i] == ']') {
      depth--;
      if (depth == 0) {
        final raw = tail.substring(start, i + 1);
        return (jsonDecode(raw) as List<dynamic>)
            .map((e) => CatalogEntry.fromJson(e as Map<String, dynamic>))
            .toList();
      }
    }
  }
  throw const FormatException('Unterminated JSON array in catalog response');
}
