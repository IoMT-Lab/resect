# Bus Peripherals {#comms_virtualization}

Some firmware won't get anywhere with stub hooks alone: it *talks* to
devices — a sensor on I2C, a radio on SPI, a console on UART — and needs
answers, not just return codes.

Resect's answer is to give the firmware a real peripheral to talk to, inside
[Renode](@ref gloss_renode), and let its own driver run. This page covers the
pieces: how a peripheral gets into the platform, how the host reaches it, and
what the comms classification is still for.

## What changed

Resect used to intercept the firmware *above* its driver. A name-pattern
classifier bucketed symbols by protocol, a forwarding [hook](@ref gloss_hook)
scraped `HAL_I2C_Mem_Read`'s arguments out of CPU registers per an assumed
ABI, and a 41-byte UDP datagram carried the call to a Dart device handler. The
firmware's own driver never ran.

That whole path is gone — the UDP server, the wire format, the forwarding
hooks and the `i2c_*`/`uart_*` catalog descriptors. It was replaced because
the driver is the part that knows the hardware: reproducing its ABI by
inspection is work per firmware, per compiler and per SDK, and getting it
subtly wrong fails silently at runtime.

## The model

A peripheral is declared in the platform description and the firmware drives
it through memory-mapped registers, exactly as on hardware.

    firmware ──MMIO──▶ UART.CMSDK_APB_UART @ sysbus 0x40004000   (in Renode)
                            │ socket terminal
                            ▼ TCP, raw bytes
                    UartClient (Dart, in Resect)
                            ▼
                    DeviceHandler (silent / echo / scripted)

A `.repl` only *declares* a peripheral; it does not connect it to anything.
The connection is a runtime Monitor command, and Resect derives both from the
project's typed platform model:

    emulation CreateServerSocketTerminal 12345 "uart0_term" false false
    connector Connect sysbus.uart0 uart0_term

Two flags that are easy to get wrong, both established by experiment:
`telnetMode` must be false or the stream carries telnet negotiation bytes
instead of UART data, and `flushOnConnect` must usually stay false — despite
the name it *discards* output buffered before a client attached, which throws
away all of early boot.

## Not one mechanism, three

There is no uniform per-protocol injection contract, and the model does not
pretend otherwise.

| Bus | How the host reaches it |
|---|---|
| UART | TCP byte stream via a socket terminal |
| I2C  | a method on the peripheral instance, e.g. `i2c PushSample 100 -50 1000` |
| SPI  | nothing — a flash model is self-contained, backed by an image file |

`PushSample` is worth stating precisely because it shapes the design. It is
not a generic I2C API: `DA16200_I2C` models the DA16200's I2C master *and* one
specific slave on that bus, an MC3672 accelerometer. `PushSample` means "the
accelerometer took a reading" — it packs the axes into a 64-deep FIFO, raises
the interrupt, and the firmware's own driver then performs an ordinary I2C
transaction to collect it. So the general case Resect models is "invoke a
named method on a named peripheral instance with typed arguments."

## Host-side devices

`DeviceHandler` is typed over bytes, because bytes are all a socket terminal
carries. It is called with whatever the firmware has emitted and returns
whatever the device wants to say back.

- **Silent** — present but says nothing. The default: attaching a device must
  not change what the firmware sees unless someone asked it to.
- **Echo** — returns every byte. Useful for proving a link end to end.
- **Scripted** — answers whole lines from a table.

`ZeroDeviceHandler` and `RandomDeviceHandler` are gone: "all reads return
zero" has no meaning on a byte stream, where there is no read to answer.

Attaching is per protocol and off by default. A link that cannot be made is
reported, not thrown — the peripheral works whether or not anything is
listening, which is the point of moving the model into Renode. Under the old
scheme a missing server wedged the emulator on the first read.

## What the classification is for now

The name-pattern classifier survives, but it no longer drives hooks. Its
output is evidence:

- It corroborates which peripherals the firmware actually uses, and names the
  symbols that exercise them.
- It narrows peripheral discovery. Register offsets alone are weak — against
  renode 1.16.1, five shipped types declare exactly the five registers a
  CMSDK-style UART driver touches, among them a watchdog, a PS/2 controller
  and a DMA bridge. `uart_init`/`uart_putc` say the device is a UART, and that
  is what separates them.
- It keeps those symbols out of the object grouper, which would stub them and
  cut the driver off from its peripheral.

`CommsAssignment.role` is gone. Its only consumer was the forwarding-hook
lookup `'<protocol>_<role>'`, and it was unreliable anyway: it matched tokens
exactly against `{receive, recv, read, get}` / `{transmit, write, send, put}`,
so the C stdio convention (`putc`, `puts`, `getc`) and the universal `tx`/`rx`
both missed. Projects saved with a `role` still load; the field is discarded.

## Configuration

Per protocol: the endpoint's TCP port, which host device to attach, and
whether to attach at all. It is persisted with the project — it used to live
only in session state and was lost on every restart.

There is one definition of the defaults, in
`orchestrator/comms/comms_config.dart`. There used to be three that disagreed:
the CLI's helper forced every protocol virtualized, the UI's provider forced
none, and the constructor defaulted every protocol to port 1234 — so which
behaviour a run got depended on which surface started it. User settings now
merge over the defaults **per protocol**; they used to win wholesale, so
switching UART on silently moved the I2C port.

The Comms tab's wiring readout asks the link service whether each peripheral
is actually connected. Its predecessor reported "listening" whenever the
Virtualize checkbox was ticked — it never asked whether the bind had
succeeded, so a port conflict still showed green.
