# USB2DaqsA.jl

Julia driver for the **Onyib USB2DaqsA** acquisition card: 8 simultaneously sampled
channels, AD7606 16-bit ADC, ±5 V / ±10 V, up to 100 kS/s per channel over USB 2.0.

Works on **Windows** and **Linux**, including the **Raspberry Pi**.

```julia
using USB2DaqsA

open_daq() do daq
    configure!(daq; range = 10, samplerate = 10_000)
    v = read_once(daq)            # 8 voltages
    x = acquire(daq, 50_000)      # 50 000 × 8 matrix (volts), rows = time, cols = AN1..AN8
end
```

## Backends

The board can be reached in two ways:

| backend   | platforms                                     | driver needed                             |
|-----------|-----------------------------------------------|-------------------------------------------|
| `:libusb` | Linux, Raspberry Pi, (macOS), Windows         | none on Linux; **WinUSB** on Windows      |
| `:vendor` | Windows                                       | Onyib driver `M3F2xm_DRV_*_Setup.exe` + `USB2DaqsA.dll` |

`open_daq()` uses `backend = :auto`, which tries libusb first and, on Windows, falls back
to the vendor DLL.

The libusb backend speaks the board's USB protocol directly. The protocol was taken from
the manufacturer's Linux source: commands go out as 64-byte bulk packets and data arrives
as an interrupt stream of 16-byte frames. `libusb` comes with the package through
`libusb_jll`, so you don't install it separately.

### Linux / Raspberry Pi

1. Install Julia (`curl -fsSL https://install.julialang.org | sh`). On the Pi use a
   **64-bit** Raspberry Pi OS: 32-bit ARM is only a tier-3 Julia platform.
2. Allow non-root USB access (otherwise run as root):
   ```sh
   sudo cp udev/99-usb2daqsa.rules /etc/udev/rules.d/
   sudo udevadm control --reload-rules && sudo udevadm trigger
   sudo usermod -aG plugdev $USER   # log out/in, then replug the board
   ```
3. `list_devices()` should show the board with `accessible = true`.

Full-rate (100 kHz) streaming needs about 1.6 MB/s. A Pi 4 or 5 (xHCI USB controller) is
recommended for that.

### Windows

**Option A: vendor driver (default install).** Install `M3F2xm_DRV_64bit_R4_Setup.exe`.
That's all: the package ships the manufacturer's `USB2DaqsA.dll` (library V04, from
the SDK's `VC.zip`) in `deps/vendor/win64` and `deps/vendor/win32`, and picks the one
matching your Julia.

```julia
daq = open_daq()                     # or open_daq(backend = :vendor)
```

To use a different DLL, set `ENV["USB2DAQSA_DLL"]` or pass `open_daq(dll = ...)`. The
DLL installed with the app (`C:\Program Files (x86)\ONYIB\USB2DaqsA\bin`) is 32-bit.
If `USB2DAQSA_DLL` points to a DLL that doesn't match Julia's bitness, the package warns
and uses the bundled one.

The manufacturer's `USB2DaqsA` app keeps working with this option. Only one program can
have the board open at a time.

**Option B: WinUSB.** Use [Zadig](https://zadig.akeo.ie/) to replace the driver of
"M3F20xm Device" (USB ID `0483:8001`) with **WinUSB**. The libusb backend then behaves
exactly as on Linux, and you don't need the DLL. The manufacturer's app stops working
until you reinstall its driver.

## API

| function | description |
|---|---|
| `list_devices(; backend = :auto)` | connected boards (serial, accessibility); on Windows also via the vendor DLL |
| `open_daq(; backend, serial, dll)` / `open_daq(f; ...)` | open a board (do-block closes it) |
| `getconfig(daq)` | current settings and status as a `DaqConfig` |
| `configure!(daq; kwargs...)` | change settings, returns the new `DaqConfig` |
| `read_once(daq; raw = false)` | one conversion of the 8 channels |
| `acquire(daq, n; raw = false, kwargs...)` | `n × 8` block; the board stops itself after `n` rounds |
| `stream(f, daq; kwargs...)` | continuous acquisition, `f(block)` per block until it returns `false` |
| `start!`, `readframes!`, `stop!` | low-level streaming primitives |
| `firmware_version(daq)`, `serial(daq)`, `backend(daq)` | info |
| `reset!(daq)` | reset the board: USB reset + reopen (libusb), AD7606 reset (vendor) |
| `dfu_pin`, `dfu_pin!` | DFU/IO pin (vendor backend only) |
| `to_volts(codes, range)` | raw codes → volts (`range * code / 32768`) |

`raw = true` returns the `Int16` ADC codes instead of volts.

### Settings (`configure!` keywords / `DaqConfig` fields)

| keyword | values |
|---|---|
| `range` | `5` or `10` (±V) |
| `samplerate` | Hz, shortcut for `period`/`period_unit` (10 µs … 1000 ms → 100 kHz … 1 Hz) |
| `period`, `period_unit` | integer period in `:us` or `:ms` |
| `oversampling` | `1, 2, 4, 8, 16, 32, 64` (max rate = 200 kHz / oversampling) |
| `trigger` | `:period`, `:gpio` (one round per TRIG edge), `:gpio_period` (TRIG edge starts periodic sampling), `:threshold` |
| `edge` | `:falling`, `:rising`, `:both` (GPIO modes) |
| `threshold_mv`, `threshold_below`, `threshold_channel` | threshold trigger: start when AN`threshold_channel` is ≥ (or ≤) `threshold_mv` mV |
| `max_cycles` | board stops after this many rounds, `0` = never |

### Streaming example

```julia
open_daq() do daq
    ch = Channel{Matrix{Float64}}(100)
    consumer = Threads.@spawn for block in ch
        # heavy processing / saving here
    end
    stream(daq; samplerate = 50_000, max_cycles = 0) do block
        put!(ch, block)
        true          # keep going; Ctrl-C or `false` stops
    end
    close(ch); wait(consumer)
end
```

Keep the `stream` callback fast. At high rates, hand the data to another task.

## Command-line example

[`examples/acquire.jl`](examples/acquire.jl) records all 8 channels to a CSV file
(`t,AN1,...,AN8`, time in seconds and voltages). It writes while acquiring, so long
recordings don't need to fit in memory, and it keeps up with 100 kHz.

```sh
julia --project=. examples/acquire.jl --rate 10000 --time 2 --out data.csv
```

| option | meaning | default |
|---|---|---|
| `--rate HZ` | sample rate per channel, 1 to 100000 Hz | 1000 |
| `--time SEC` | acquisition time in seconds | 5 |
| `--out FILE` | output CSV file | `data.csv` |

`--rate=10000` style also works, `--help` prints the usage, and Ctrl-C stops early but
keeps what was already written.

## Tests

```julia
] test USB2DaqsA                                  # offline tests
```
With a board connected: set `USB2DAQSA_HW=1`, plus `USB2DAQSA_BACKEND=vendor` and
`USB2DAQSA_DLL=...` for the vendor backend.

## Notes and limitations

- An unconnected input reads about 1.9–2.0 V. This is normal for the board's input buffer.
- `acquire` sets the board's `max_cycles` to `n` and leaves it at that value.
- Over libusb, the AD7606 reset, the DFU pin and FIFO clearing aren't available: their
  USB commands aren't in the manufacturer's Linux source. `reset!` does a USB reset there.
- If the board isn't read for too long while streaming, its FIFO overflows and the
  firmware locks up: data stops and commands time out. The libusb backend buffers about
  1 s at 100 kHz to avoid this, and `stream` raises an error when data stops. `reset!`
  (libusb) or replugging the board recovers it.
- `threshold_channel` assumes the firmware numbers channels from 0 (AN1 = 0). This
  hasn't been checked on hardware.
