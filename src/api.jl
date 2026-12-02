# Backend-independent user API.
#
# Each backend implements:
#   _get_raw_config(d), _set_raw_config(d, raw), _read_once_raw(d),
#   _start_stream!(d), _poll_bytes!(d, timeout), _stop_stream!(d),
#   firmware_version(d), serial(d), backend(d), close(d), isopen(d)
# and has mutable fields `range::Int` and `pending::Vector{UInt8}`.

"""
    list_devices(; backend = :auto, dll = ...) -> Vector{DeviceEntry}

List connected USB2DaqsA boards: named tuples with `backend`, `serial`, `accessible`
and `bus`/`address` (libusb) or `index` (vendor DLL).

- `backend = :libusb`: boards seen by libusb. `accessible = false` means the board was
  found but can't be opened (permissions on Linux, or on Windows the board uses the
  vendor driver instead of WinUSB); its serial is then unknown.
- `backend = :vendor` (Windows): boards seen by the vendor DLL. `accessible = false`
  means another program already has the board open.
- `backend = :auto` (default): the boards `open_daq()` could use. On Windows, boards
  that libusb can't open are looked up through the vendor DLL instead; if that fails
  too, a warning explains why.
"""
function list_devices(; backend::Symbol = :auto, dll::Union{Nothing,AbstractString} = nothing)
    backend === :libusb && return _libusb_matches()
    backend === :vendor && return _vendor_list(something(dll, _default_dll()))
    backend === :auto || throw(ArgumentError("backend must be :auto, :libusb or :vendor"))

    found = _libusb_matches()
    blocked = filter(d -> !d.accessible, found)
    (isempty(blocked) || !Sys.iswindows()) && return _warn_blocked(found)
    vendor = try
        _vendor_list(something(dll, _default_dll()))
    catch e
        @warn "$(length(blocked)) board(s) can't be opened with libusb (vendor driver installed) " *
              "and the vendor DLL couldn't be used: $(sprint(showerror, e))"
        return found
    end
    return vcat(filter(d -> d.accessible, found), vendor)
end

function _warn_blocked(found)
    n = count(d -> !d.accessible, found)
    n > 0 && @warn "$n board(s) found but not accessible. " * _no_access_hint()
    return found
end

"""
    open_daq(; backend = :auto, serial = nothing, dll = ..., timeout_ms = 1000) -> AbstractDaq
    open_daq(f; kwargs...)

Open a USB2DaqsA board. `serial` selects a specific board when several are connected.

Backends:
- `:libusb`: talk to the board directly with libusb (Linux, Raspberry Pi; Windows only if
  the board uses the WinUSB driver).
- `:vendor`: the manufacturer's `USB2DaqsA.dll` (Windows with the vendor driver). Give its
  path with `dll` or `ENV["USB2DAQSA_DLL"]`.
- `:auto` (default): `:libusb`; on Windows falls back to `:vendor` if libusb can't open it.

The do-block form closes the board when `f` returns.
"""
function open_daq(; backend::Symbol = :auto, serial::Union{Nothing,AbstractString} = nothing,
                  dll::Union{Nothing,AbstractString} = nothing, timeout_ms::Integer = 1000)
    if backend === :libusb
        return LibUSBDaq(; serial, timeout_ms)
    elseif backend === :vendor
        return VendorDaq(; serial, dll = something(dll, _default_dll()))
    elseif backend === :auto
        try
            return LibUSBDaq(; serial, timeout_ms)
        catch e
            Sys.iswindows() || rethrow()
            try
                return VendorDaq(; serial, dll = something(dll, _default_dll()))
            catch e2
                error("Could not open a USB2DaqsA board.\n  libusb: ", sprint(showerror, e),
                      "\n  vendor DLL: ", sprint(showerror, e2))
            end
        end
    else
        throw(ArgumentError("backend must be :auto, :libusb or :vendor"))
    end
end

function open_daq(f::Function; kwargs...)
    d = open_daq(; kwargs...)
    try
        return f(d)
    finally
        close(d)
    end
end

function Base.show(io::IO, d::AbstractDaq)
    print(io, "USB2DaqsA(", isopen(d) ? "serial=\"$(serial(d))\", backend=:$(backend(d))" : "closed", ")")
end

"""
    getconfig(daq) -> DaqConfig

Read the current acquisition settings (and status) from the board.
"""
function getconfig(d::AbstractDaq)
    c = DaqConfig(_get_raw_config(d))
    d.range = c.range
    return c
end

"""
    configure!(daq; samplerate = nothing, kwargs...) -> DaqConfig

Change acquisition settings. Unspecified settings keep their current value. Keyword
arguments are the fields of [`DaqConfig`](@ref); `samplerate` (Hz) is a shortcut that sets
`period` and `period_unit`. Returns the configuration read back from the board.

```julia
configure!(daq; samplerate = 10_000, range = 10, oversampling = 4, trigger = :period)
```
"""
function configure!(d::AbstractDaq; samplerate::Union{Nothing,Real} = nothing, kwargs...)
    raw = _get_raw_config(d)
    cur = DaqConfig(raw)
    names = fieldnames(DaqConfig)
    for k in keys(kwargs)
        k in names || throw(ArgumentError("unknown setting `$k`; valid settings are $(names)"))
        k in (:sampling, :cycle_count) && throw(ArgumentError("`$k` is read-only"))
    end
    vals = Dict{Symbol,Any}(n => getfield(cur, n) for n in names)
    cur.oversampling == 0 && (vals[:oversampling] = 1)          # invalid value on the board
    cur.edge === :unknown && (vals[:edge] = :falling)
    if samplerate !== nothing
        haskey(kwargs, :period) && throw(ArgumentError("give either `samplerate` or `period`, not both"))
        vals[:period], vals[:period_unit] = period_from_rate(samplerate)
    end
    merge!(vals, Dict{Symbol,Any}(kwargs))
    new = DaqConfig(; vals...)
    _set_raw_config(d, ADCConfigRaw(new, raw))
    return getconfig(d)
end

"""
    read_once(daq; raw = false) -> Vector

Trigger a single conversion and return the 8 channel values (volts, or raw `Int16`
codes with `raw = true`).
"""
function read_once(d::AbstractDaq; raw::Bool = false)
    v = _read_once_raw(d)
    return raw ? v : to_volts(v, d.range)
end

"""
    start!(daq)

Start continuous acquisition with the current settings. Fetch data with
[`readframes!`](@ref) and finish with [`stop!`](@ref). For most uses [`acquire`](@ref) or
[`stream`](@ref) are simpler.
"""
function start!(d::AbstractDaq)
    empty!(d.pending)
    _start_stream!(d)
    return d
end

"""
    stop!(daq)

Stop the acquisition started with [`start!`](@ref).
"""
function stop!(d::AbstractDaq)
    _stop_stream!(d)
    empty!(d.pending)
    return d
end

"""
    readframes!(daq; timeout = 0.1, raw = false) -> Matrix

Return the frames received since the last call as an `n × 8` matrix (rows = samples,
columns = AN1..AN8), waiting up to `timeout` seconds for data. `n` may be 0.
"""
function readframes!(d::AbstractDaq; timeout::Real = 0.1, raw::Bool = false)
    append!(d.pending, _poll_bytes!(d, timeout))
    n = length(d.pending) ÷ FRAME_BYTES
    frames = bytes_to_frames(d.pending, n)
    deleteat!(d.pending, 1:n*FRAME_BYTES)
    return raw ? frames : to_volts(frames, d.range)
end

_triggered(c::DaqConfig) = c.trigger !== :period

"""
    acquire(daq, n; raw = false, timeout = nothing, kwargs...) -> Matrix

Acquire `n` samples per channel and return them as an `n × 8` matrix (volts, or `Int16`
codes with `raw = true`). Extra keyword arguments are passed to [`configure!`](@ref) first.

The board's `max_cycles` is set to `n`, so the board itself stops after exactly `n`
rounds. `timeout` (seconds) defaults to 1.5× the expected duration + 2 s for periodic
sampling, and to no timeout for externally triggered modes. On timeout the frames
received so far are returned with a warning.

```julia
data = acquire(daq, 10_000; samplerate = 50_000, range = 5)
```
"""
function acquire(d::AbstractDaq, n::Integer; raw::Bool = false,
                 timeout::Union{Nothing,Real} = nothing, kwargs...)
    n > 0 || throw(ArgumentError("n must be positive"))
    haskey(kwargs, :max_cycles) && throw(ArgumentError("acquire sets max_cycles = n itself"))
    cfg = configure!(d; kwargs..., max_cycles = n)
    if timeout === nothing
        timeout = _triggered(cfg) ? Inf : 1.5 * n * period_seconds(cfg) + 2.0
    end
    buf = sizehint!(UInt8[], n * FRAME_BYTES)
    start!(d)
    try
        t0 = time()
        while length(buf) < n * FRAME_BYTES
            append!(buf, _poll_bytes!(d, 0.05))
            if time() - t0 > timeout
                @warn "acquire timed out after $(round(time() - t0; digits = 2)) s with $(length(buf) ÷ FRAME_BYTES) of $n frames"
                break
            end
        end
    finally
        stop!(d)
    end
    frames = bytes_to_frames(buf, min(n, length(buf) ÷ FRAME_BYTES))
    return raw ? frames : to_volts(frames, cfg.range)
end

"""
    stream(f, daq; raw = false, timeout = 0.1, kwargs...) -> Int

Continuous acquisition: call `f(block)` with each new `k × 8` block of samples until `f`
returns `false`, the board reaches its `max_cycles`, or the task is interrupted (Ctrl-C).
Extra keyword arguments are passed to [`configure!`](@ref) first. Returns the number of
samples delivered.

```julia
stream(daq; samplerate = 1000, max_cycles = 0) do block
    println(sum(block; dims = 1) ./ size(block, 1))   # mean of each channel
    true                                              # keep going
end
```

`f` runs in the acquisition loop: keep it fast (push to a `Channel` for heavy work) or
the USB buffers may overflow at high sample rates.
"""
function stream(f, d::AbstractDaq; raw::Bool = false, timeout::Real = 0.1, kwargs...)
    cfg = isempty(kwargs) ? getconfig(d) : configure!(d; kwargs...)
    total = 0
    # With periodic sampling data must keep coming; if it doesn't, the board has stopped
    # (e.g. its firmware locked up after a FIFO overflow), so fail instead of waiting forever.
    stall = _triggered(cfg) ? Inf : 2.0 + 20 * period_seconds(cfg)
    start!(d)
    try
        last = time()
        while true
            block = readframes!(d; timeout, raw)
            if size(block, 1) > 0
                last = time()
            elseif time() - last > stall
                error("no data from the board for $(round(time() - last; digits = 1)) s after $total samples. " *
                      "It may have stopped after a buffer overflow; if it no longer answers, call reset!(daq) or replug it.")
            end
            if cfg.max_cycles > 0 && total + size(block, 1) > cfg.max_cycles
                block = block[1:cfg.max_cycles-total, :]
            end
            if size(block, 1) > 0
                total += size(block, 1)
                f(block) === false && break
            end
            cfg.max_cycles > 0 && total >= cfg.max_cycles && break
        end
    finally
        stop!(d)
    end
    return total
end
