# CLAUDE.md

Notes for Claude Code (and humans) working on **USB2DaqsA.jl**, a Julia driver for the
Onyib USB2DaqsA acquisition card: AD7606, 8 simultaneous channels, 16 bit, ±5/±10 V,
up to 100 kS/s per channel over USB 2.0. Goal: one package that works on Windows and
Linux, including the Raspberry Pi.

## Current status (2026-12-02)

- **Vendor DLL backend (Windows): tested on hardware.** Board serial `AD004163`,
  firmware `UB4M05-AD16082_V04;Jul  8 2024`. Config read/write, `read_once`, `acquire`,
  `stream` and the example all work; 100 kHz streaming keeps up (200 000 frames in
  2.04 s, and the example writes 300 000 CSV rows in 3.01 s). All 81 tests pass,
  hardware tests included.
- **libusb backend: works on Linux x86_64** (2026-12-02): all 84 tests pass with the
  board, including the hardware tests, and the example runs at 10 kHz × 20 s and
  100 kHz × 5 s. Long run: `--rate 100000 --time 120` wrote all 12 000 000 rows
  (849 MB CSV) with no lockup. **Next step: Raspberry Pi**, see the test plan below.

## Layout

```
src/USB2DaqsA.jl       module, exports, AbstractDaq, DeviceEntry, __init__ (cfunction ptrs)
src/config.jl          ADCConfigRaw (20-byte firmware struct), DaqConfig (friendly view),
                       encode/decode/validate, period_from_rate, to_volts, bytes_to_frames
src/libusb.jl          module LibUSB: minimal hand-written ccall bindings (libusb_jll)
src/libusb_backend.jl  LibUSBDaq: protocol commands + async interrupt-transfer streaming
src/vendor_backend.jl  VendorDaq: ccalls into the manufacturer's USB2DaqsA.dll (Windows)
src/api.jl             backend-independent API: list_devices, open_daq, getconfig,
                       configure!, read_once, start!/readframes!/stop!, acquire, stream
deps/vendor/win{32,64}/USB2DaqsA.dll   bundled vendor SDK DLLs (library V04)
test/runtests.jl       offline tests + hardware tests when USB2DAQSA_HW=1
examples/acquire.jl    CLI: --rate HZ --time SEC --out FILE -> CSV
udev/99-usb2daqsa.rules  Linux permissions
```

Backend interface (each backend implements these, `api.jl` builds on them):
`_get_raw_config`, `_set_raw_config`, `_read_once_raw`, `_start_stream!`,
`_poll_bytes!(d, timeout)`, `_stop_stream!`, `firmware_version`, `serial`, `backend`,
`close`, `isopen`, plus mutable fields `range::Int` and `pending::Vector{UInt8}`.

## USB protocol (libusb backend)

Taken from the manufacturer's Linux demo (`ad7606.cpp`, `type.h`), public copy at
https://github.com/mnegrin1/Onyib-USB2DaqsA-to-RaspberryPi-on-Python
(`manufacturer_files/mutil/`). Not officially documented.

- VID `0x0483`, PID `0x8001`, interface 0.
- Commands: 64-byte packets on **bulk OUT 0x01**: `[device_id, opcode, 0×6, payload…]`.
  Payload starts at byte offset 8. Replies: 64 bytes on **bulk IN 0x81**, byte 0 echoes
  `device_id`.
- Device ids: `DEV_ADC = 0x86`, `DEV_ALL = 0x8F`. Opcodes: `OP_READ 0x10`,
  `OP_CONFIG 0x12`, `OP_QUERY 0x13`, `OP_VERSION 0x15`, `OP_START 0x20`, `OP_STOP 0x21`.
  - get config: send `[0x86, 0x13]`, reply `[0x86, ADC_CONFIG (20 bytes)…]`
  - set config: send `[0x86, 0x12, 0…, ADC_CONFIG at offset 8]`, **no reply**
  - firmware version: send `[0x8F, 0x15]`, reply `[0x8F, ascii…]`
  - start / stop streaming: `[0x86, 0x20]` / `[0x86, 0x21]`, no reply
  - single read: send `[0x86, 0x10]`, reply = 16 bytes of samples. The vendor code reads
    them from the start of the reply with **no header byte**; this is unverified (see
    test plan).
- Streaming: **interrupt IN 0x82**. The vendor keeps 3 transfers of 3072 bytes in
  flight; we keep 512 (`N_TRANSFERS`, `TRANSFER_SIZE`), see the gotcha below. Data = 16-byte frames, AN1..AN8
  as Int16 little endian, two's complement. Volts = `range * code / 32768`.
- The board stops by itself after `max_cycles` rounds (0 = forever); `acquire(n)` uses
  that.
- AD7606 reset, DFU pin and FIFO clearing have **no known USB command**, so they exist
  only in the vendor backend; `reset!` on libusb is a USB-level reset instead.

`ADC_CONFIG` (20 bytes, LE): `adc_options` (bit5 period unit µs/ms, bit4 range ±10/±5,
bits0-2 oversampling log2), `trig_options` (bit7 sampling, bit4 threshold ≤/≥, bits2-3
GPIO edge falling/rising/both, bits0-1 mode gpio/period/gpio+period/threshold),
`reserved1::u16`, `main_channel::u8`, `unused::u8`, `reserved2::u16`, `period::u16`,
`trig_mv::u16`, `cycle_count::u32`, `max_cycles::u32`. Limits from the manual: period
10 µs … 1000 ms; max rate 200 kHz / oversampling.

## Implementation notes and gotchas

- libusb async: transfers call `_transfer_callback` (a `@cfunction`, pointer set in
  `__init__`), which runs **inside `LibUSB.handle_events`** in the polling Julia thread.
  It appends to `StreamState.data` and resubmits. It must never throw. `user_data` is
  `pointer_from_objref(StreamState)`; the state is kept alive by `d.stream`.
- **Firmware lockup on overflow** (found on Linux, 2026-12-02): if nobody reads EP 0x82
  for a few hundred ms (only 4 transfers queued + a JIT/GC/slow-callback pause), the
  board's FIFO overflows and the firmware hangs: streaming stops, and even bulk OUT
  commands time out. `reset!(::LibUSBDaq)` (`libusb_reset_device` + reopen) or a replug
  recovers it, and `open_daq` does that by itself when the board doesn't answer. A USB
  reset does **not** stop the MCU: a board reset while streaming keeps sampling and
  locks up again, so `reset!` sends STOP first and resets again if needed, and opening
  always sends STOP first. Hence 512 queued
  transfers (~1.5 MB: ~1 s at 100 kHz), and `stream` errors after 2 s + 20 periods
  without data in periodic mode instead of waiting forever.
- `handle_events` is called with ≤ 10 ms timeouts and is not `gc_safe` (kept simple
  for Julia 1.10 compat).
- `_stop_stream!` sends STOP, cancels, waits up to 2 s for the callbacks, then frees.
  Transfers that never finish are **leaked on purpose** (freeing them would crash).
- `LibUSB.Transfer` mirrors the public part of `struct libusb_transfer`; the tests check
  the field offsets for both 32- and 64-bit.
- Finalizers only do plain ccalls (no task switches).
- Vendor DLL: `M3F20xm_SetUSBNotify` **must be called first**, and the DLL then enumerates
  asynchronously (~0.5 s). `_load_vendor_dll` waits for that. `M3F20xm_GetMaxNumofDev`
  is in the header but not exported. `GetSerialNo` status: 0 none, 1 free, 2 in use.
- The DLL installed with the vendor app (`Program Files (x86)`) is 32-bit. `_default_dll`
  prefers the bundled DLL for Julia's bitness, and falls back to it with a warning if
  `USB2DAQSA_DLL` has the wrong bitness.
- Unconnected inputs read about 1.9–2.0 V. That's normal, not a bug.
- `threshold_channel` assumes the firmware numbers channels from 0 (AN1 = 0); unverified.
- The vendor DLL writes a `USB2DaqsA.log` into the current folder (`*.log` is ignored).

## Linux / Raspberry Pi test plan

Setup:
```sh
curl -fsSL https://install.julialang.org | sh        # 64-bit OS on the Pi
git clone https://github.com/pjabardo/USB2DaqsA.jl && cd USB2DaqsA.jl
julia --project=. -e 'using Pkg; Pkg.instantiate()'
sudo cp udev/99-usb2daqsa.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules && sudo udevadm trigger
sudo usermod -aG plugdev $USER      # log out/in, replug the board
lsusb | grep 0483:8001
```

Then, in order (stop and fix at the first failure):
1. Offline tests: `julia --project=. -e 'using Pkg; Pkg.test()'`.
2. `using USB2DaqsA; list_devices()` shows the board **with its serial** and
   `available`. If it says "not accessible", check the udev rule / group, or try `sudo`.
3. `d = open_daq(backend = :libusb); firmware_version(d); getconfig(d)`. Exercises bulk
   OUT/IN. The version should match the one above, and the config should decode sensibly.
4. `configure!(d; samplerate = 10_000, range = 10)`; check `getconfig(d)` reads it back.
5. `read_once(d)`: **check the reply format.** Log `_recv` length and bytes. If byte 0 is
   `0x86` (a header), the samples start at byte 2 and `_read_once_raw` must skip it.
   Floating inputs should give about +2 V on all channels.
6. `acquire(d, 1000; samplerate = 1000)`: first streaming test. Check the shape is
   1000×8, values ≈ 2 V, and that it ends in ~1 s, not by timeout.
7. Stream edge cases: `stream` with `max_cycles = 0` and returning `false` after a few
   blocks; then `read_once` right after; then `acquire` again. Watch for stale frames
   left in the interrupt pipe after STOP (the first values of the next run would be old).
   If so, drain EP 0x82 in `_start_stream!`.
8. Rates: `acquire(d, 200_000; samplerate = 100_000)` should take ~2 s with no timeout
   warning; check `length(buf)` is a multiple of 16 (frames aligned across transfers).
9. Example: `julia --project=. examples/acquire.jl --rate 100000 --time 5 --out x.csv`.
10. Full hardware tests: `USB2DAQSA_HW=1 julia --project=. -e 'using Pkg; Pkg.test()'`.
11. Close/reopen, unplug during streaming (should error, not hang or segfault), Ctrl-C
    during `stream`.

Useful debugging: `ENV["LIBUSB_DEBUG"] = 4` before loading the package shows libusb's
log. The board at a Windows PC with the vendor driver can be compared against: run the
same calls with `backend = :vendor`.

## Conventions

- Julia ≥ 1.10, only dependencies `libusb_jll` and `Libdl`. Keep it that way.
- Run the offline tests after every change; with a board, also `USB2DAQSA_HW=1`
  (add `USB2DAQSA_BACKEND=vendor` or `libusb` to force a backend).
- Public repo: https://github.com/pjabardo/USB2DaqsA.jl, branch `main`.
- The original vendor material (manuals, SDK zips, Windows driver installers) is on the
  home Windows PC under `Documents\ad76060-onyib\onyib\`, not in this repo.
