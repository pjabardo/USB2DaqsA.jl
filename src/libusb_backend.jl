# Backend talking to the board directly over libusb.
#
# Protocol (reverse engineered from the manufacturer's Linux sources):
#   * commands are 64-byte packets on bulk OUT 0x01: [device_id, opcode, 0..., payload@8]
#   * replies are 64-byte packets on bulk IN 0x81, first byte echoes device_id
#   * sampled data streams on interrupt IN 0x82 as 16-byte frames (AN1..AN8, Int16 LE)

const USB_VID = 0x0483
const USB_PID = 0x8001
const EP_BULK_OUT = 0x01
const EP_BULK_IN = 0x81
const EP_INT_IN = 0x82
const PACKET_SIZE = 64

const DEV_ADC = 0x86
const DEV_ALL = 0x8F
const OP_READ = 0x10
const OP_CONFIG = 0x12
const OP_QUERY = 0x13
const OP_VERSION = 0x15
const OP_START = 0x20
const OP_STOP = 0x21

# The host controller keeps reading EP 0x82 only while transfers are queued; between our
# calls to handle_events (JIT compilation, GC, a slow user callback) the queue is not
# refilled. If it runs dry for a few hundred ms the board's FIFO overflows and the
# firmware locks up (it then ignores all commands until a USB reset or replug). So queue
# a lot: 512 × 3072 bytes ≈ 1.5 MB ≈ 1 s at 100 kHz, 10 s at 10 kHz.
const N_TRANSFERS = 512        # interrupt transfers kept in flight
const TRANSFER_SIZE = 3072     # bytes per transfer (192 frames), as in the vendor code

"""
    command_packet(device_id, opcode, payload = UInt8[]; offset = 8) -> Vector{UInt8}

Build a 64-byte command packet.
"""
function command_packet(devid::Integer, op::Integer, payload::AbstractVector{UInt8} = UInt8[];
                        offset::Integer = 8)
    offset + length(payload) <= PACKET_SIZE || throw(ArgumentError("payload too long"))
    p = zeros(UInt8, PACKET_SIZE)
    p[1] = devid
    p[2] = op
    p[offset+1:offset+length(payload)] .= payload
    return p
end

mutable struct StreamState
    data::Vector{UInt8}
    transfers::Vector{Ptr{LibUSB.Transfer}}
    buffers::Vector{Vector{UInt8}}
    active::Int
    running::Bool
    status::Cint      # last abnormal transfer status, or 0
    submit_error::Cint
end
StreamState() = StreamState(UInt8[], Ptr{LibUSB.Transfer}[], Vector{UInt8}[], 0, true, 0, 0)

# Runs inside LibUSB.handle_events, i.e. in the Julia thread that polls. Must not throw.
function _transfer_callback(p::Ptr{LibUSB.Transfer})::Cvoid
    t = unsafe_load(p)
    st = unsafe_pointer_to_objref(t.user_data)::StreamState
    if t.status == LibUSB.TRANSFER_COMPLETED
        n = Int(t.actual_length)
        if n > 0
            old = length(st.data)
            resize!(st.data, old + n)
            GC.@preserve st unsafe_copyto!(pointer(st.data, old + 1), t.buffer, n)
        end
        if st.running
            r = LibUSB.submit_transfer(p)
            r == 0 && return nothing
            st.submit_error = r
        end
    elseif t.status != LibUSB.TRANSFER_CANCELLED
        st.status = t.status
    end
    st.active -= 1
    return nothing
end

const TRANSFER_CALLBACK = Ref{Ptr{Cvoid}}(C_NULL)

"""
    LibUSBDaq

USB2DaqsA board accessed through libusb (Linux, Raspberry Pi, macOS, and Windows when the
board is bound to the WinUSB driver). Create with [`open_daq`](@ref).
"""
mutable struct LibUSBDaq <: AbstractDaq
    handle::Ptr{Cvoid}
    serial::String
    bus::Int
    address::Int
    timeout_ms::Int
    range::Int
    stream::Union{Nothing,StreamState}
    pending::Vector{UInt8}
end

backend(::LibUSBDaq) = :libusb
serial(d::LibUSBDaq) = d.serial
Base.isopen(d::LibUSBDaq) = d.handle != C_NULL

function _libusb_matches()
    found = DeviceEntry[]
    LibUSB.foreach_device() do dev, desc
        if desc.idVendor == USB_VID && desc.idProduct == USB_PID
            serial, accessible = "", true
            try
                h = LibUSB.open(dev)
                serial = LibUSB.string_descriptor(h, desc.iSerialNumber)
                LibUSB.close(h)
            catch
                accessible = false
            end
            push!(found, _device_entry(:libusb, serial, accessible;
                                       bus = LibUSB.bus_number(dev), address = LibUSB.device_address(dev)))
        end
    end
    return found
end

function _no_access_hint()
    if Sys.iswindows()
        "On Windows libusb needs the board bound to WinUSB (e.g. with Zadig), or use backend = :vendor with the manufacturer's driver and DLL."
    elseif Sys.islinux()
        "On Linux install the udev rule shipped with the package (udev/99-usb2daqsa.rules) or run as root."
    else
        "Check USB permissions."
    end
end

# Find the board (by serial if given), open it and claim interface 0.
function _open_handle(serial::Union{Nothing,AbstractString})
    handle, info = C_NULL, nothing
    errors = String[]
    LibUSB.foreach_device() do dev, desc
        (handle == C_NULL && desc.idVendor == USB_VID && desc.idProduct == USB_PID) || return
        h = try
            LibUSB.open(dev)
        catch e
            push!(errors, sprint(showerror, e))
            return
        end
        s = LibUSB.string_descriptor(h, desc.iSerialNumber)
        if serial === nothing || s == serial
            handle = h
            info = (serial = s, bus = LibUSB.bus_number(dev), address = LibUSB.device_address(dev))
        else
            LibUSB.close(h)
        end
    end
    if handle == C_NULL
        msg = serial === nothing ? "No USB2DaqsA board (VID 0x0483, PID 0x8001) found" :
              "No USB2DaqsA board with serial \"$serial\" found"
        isempty(errors) || (msg *= ". Found boards that could not be opened: " * join(errors, "; ") *
                                  ". " * _no_access_hint())
        error(msg)
    end
    try
        LibUSB.set_auto_detach_kernel_driver(handle, true)
        LibUSB.claim_interface(handle, 0)
    catch e
        LibUSB.close(handle)
        rethrow(e)
    end
    return handle, info
end

# First commands after opening. Stops a stream left running by a crashed session or kept
# going over a USB reset (which doesn't restart the board's MCU): unread, it would
# overflow the board's FIFO.
function _init!(d::LibUSBDaq)
    _send(d, command_packet(DEV_ADC, OP_STOP))
    _drain_bulk_in(d)
    d.range = DaqConfig(_get_raw_config(d)).range
    return d
end

_is_timeout(e) = e isa LibUSB.LibUSBError && e.code == LibUSB.ERROR_TIMEOUT

function LibUSBDaq(; serial::Union{Nothing,AbstractString} = nothing, timeout_ms::Integer = 1000)
    handle, info = _open_handle(serial)
    d = LibUSBDaq(handle, info.serial, info.bus, info.address, timeout_ms, 10, nothing, UInt8[])
    finalizer(d) do d
        # Plain ccalls only (no task switches allowed in finalizers). If a stream is still
        # active its transfers reference the handle, so leave it alone. At exit libusb may
        # already be shut down (atexit runs before the finalizers): then do nothing.
        if d.handle != C_NULL && d.stream === nothing && LibUSB.CONTEXT[] != C_NULL
            LibUSB.release_interface(d.handle, 0)
            LibUSB.close(d.handle)
            d.handle = C_NULL
        end
    end
    try
        _init!(d)
    catch e
        if _is_timeout(e)    # firmware locked up (see reset!)
            @warn "USB2DaqsA board $(repr(d.serial)) does not respond; resetting it"
            try
                reset!(d)
            catch
                close(d)
                rethrow()
            end
        else
            close(d)
            rethrow()
        end
    end
    return d
end

function Base.close(d::LibUSBDaq)
    d.handle == C_NULL && return nothing
    d.stream === nothing || try _stop_stream!(d) catch end
    LibUSB.release_interface(d.handle, 0)
    LibUSB.close(d.handle)
    d.handle = C_NULL
    return nothing
end

"""
    reset!(daq::LibUSBDaq; timeout = 5.0)

Reset the board at the USB level and reopen it. This recovers a board whose firmware has
locked up (e.g. after a FIFO overflow while streaming: no more data, commands time out)
without unplugging it. Any acquisition in progress is abandoned. The board keeps its
settings, but `cycle_count` is not cleared. Gives up after `timeout` seconds.

`open_daq` does this by itself when a board doesn't respond.
"""
function reset!(d::LibUSBDaq; timeout::Real = 5.0)
    _check_open(d)
    # A USB reset doesn't stop the MCU: a board that is still streaming keeps sampling and
    # locks up again while we reopen it. So try to stop it first.
    d.stream === nothing || try _send(d, command_packet(DEV_ADC, OP_STOP); timeout_ms = 200) catch end
    deadline = time() + timeout
    err = nothing
    while time() < deadline
        LibUSB.reset_device(d.handle)    # also kills in-flight transfers; NOT_FOUND is fine
        d.stream === nothing || _stop_stream!(d; send_stop = false)
        empty!(d.pending)
        LibUSB.release_interface(d.handle, 0)
        LibUSB.close(d.handle)
        d.handle = C_NULL
        while d.handle == C_NULL         # wait for the board to (re)enumerate
            try
                d.handle, info = _open_handle(isempty(d.serial) ? nothing : d.serial)
                d.bus, d.address = info.bus, info.address
            catch e
                time() < deadline || error("board did not come back after USB reset: ", sprint(showerror, e))
                sleep(0.2)
            end
        end
        try
            return _init!(d)
        catch e
            _is_timeout(e) || rethrow()
            err = e                      # still locked up (or locked again): reset again
        end
    end
    error("board does not respond after USB reset: ", sprint(showerror, err))
end

function _check_open(d::LibUSBDaq)
    isopen(d) || throw(ArgumentError("device is closed"))
end

function _send(d::LibUSBDaq, packet::Vector{UInt8}; timeout_ms = d.timeout_ms)
    _check_open(d)
    LibUSB.bulk_transfer(d.handle, EP_BULK_OUT, packet, timeout_ms)
end

function _recv(d::LibUSBDaq; timeout_ms = d.timeout_ms)
    _check_open(d)
    buf = zeros(UInt8, PACKET_SIZE)
    n = LibUSB.bulk_transfer(d.handle, EP_BULK_IN, buf, timeout_ms)
    return resize!(buf, n)
end

# Discard stale replies left in the bulk IN pipe (e.g. after an aborted session).
function _drain_bulk_in(d::LibUSBDaq)
    for _ in 1:16
        try
            _recv(d; timeout_ms = 20)
        catch e
            e isa LibUSB.LibUSBError && return
            rethrow(e)
        end
    end
end

function _get_raw_config(d::LibUSBDaq)
    _send(d, command_packet(DEV_ADC, OP_QUERY))
    r = _recv(d)
    (length(r) >= 1 + ADC_CONFIG_SIZE && r[1] == DEV_ADC) ||
        error("Unexpected reply to ADC config query: $(bytes2hex(r))")
    return ADCConfigRaw(@view r[2:1+ADC_CONFIG_SIZE])
end

function _set_raw_config(d::LibUSBDaq, raw::ADCConfigRaw)
    _send(d, command_packet(DEV_ADC, OP_CONFIG, tobytes(raw)))
    return nothing
end

function firmware_version(d::LibUSBDaq)
    _send(d, command_packet(DEV_ALL, OP_VERSION))
    r = _recv(d)
    (length(r) >= 2 && r[1] == DEV_ALL) || error("Unexpected reply to version query: $(bytes2hex(r))")
    s = r[2:min(end, 51)]
    k = findfirst(==(0x00), s)
    return String(k === nothing ? s : s[1:k-1])
end

function _read_once_raw(d::LibUSBDaq)
    d.stream === nothing || throw(ArgumentError("cannot read_once while streaming; call stop! first"))
    _send(d, command_packet(DEV_ADC, OP_READ))
    r = _recv(d)
    length(r) >= FRAME_BYTES || error("Short reply to single read ($(length(r)) bytes)")
    return vec(bytes_to_frames(r, 1))
end

function _start_stream!(d::LibUSBDaq)
    _check_open(d)
    d.stream === nothing || throw(ArgumentError("already streaming"))
    st = StreamState()
    sizehint!(st.data, 64 * TRANSFER_SIZE)
    d.stream = st
    try
        for _ in 1:N_TRANSFERS
            t = LibUSB.alloc_transfer()
            t == C_NULL && error("libusb_alloc_transfer failed")
            buf = Vector{UInt8}(undef, TRANSFER_SIZE)
            push!(st.transfers, t)
            push!(st.buffers, buf)
            LibUSB.fill_interrupt_transfer!(t, d.handle, EP_INT_IN, pointer(buf), TRANSFER_SIZE,
                                            TRANSFER_CALLBACK[], pointer_from_objref(st), 0)
            LibUSB.check(LibUSB.submit_transfer(t), "libusb_submit_transfer")
            st.active += 1
        end
        _send(d, command_packet(DEV_ADC, OP_START))
    catch
        try _stop_stream!(d; send_stop = false) catch end
        rethrow()
    end
    return nothing
end

function _poll_bytes!(d::LibUSBDaq, timeout::Real)
    st = d.stream
    st === nothing && throw(ArgumentError("not streaming; call start! first"))
    deadline = time() + timeout
    while isempty(st.data) && st.active > 0
        LibUSB.handle_events(clamp(deadline - time(), 0.0, 0.01))
        time() >= deadline && break
    end
    if isempty(st.data) && st.active == 0
        st.status != 0 && error("USB stream stopped: ", get(LibUSB.TRANSFER_STATUS_NAMES, st.status, "status $(st.status)"))
        st.submit_error != 0 && throw(LibUSB.LibUSBError("libusb_submit_transfer", st.submit_error))
    end
    out = st.data
    st.data = sizehint!(UInt8[], max(length(out), TRANSFER_SIZE))
    return out
end

function _stop_stream!(d::LibUSBDaq; send_stop::Bool = true)
    st = d.stream
    st === nothing && return nothing
    if send_stop && isopen(d)
        try _send(d, command_packet(DEV_ADC, OP_STOP)) catch end
    end
    st.running = false
    foreach(LibUSB.cancel_transfer, st.transfers)
    deadline = time() + 2.0
    while st.active > 0 && time() < deadline
        LibUSB.handle_events(0.01)
    end
    if st.active == 0
        foreach(LibUSB.free_transfer, st.transfers)
    else
        # Freeing in-flight transfers would crash libusb: leak them instead.
        @warn "$(st.active) USB transfers did not finish cancelling; leaking them"
        push!(_LEAKED_STREAMS, st)
    end
    d.stream = nothing
    return nothing
end

const _LEAKED_STREAMS = StreamState[]   # keeps buffers of leaked transfers alive
