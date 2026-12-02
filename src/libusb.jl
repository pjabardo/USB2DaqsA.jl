# Minimal libusb-1.0 bindings (only what this package needs).
module LibUSB

using libusb_jll: libusb

const SUCCESS = Cint(0)
const ERROR_TIMEOUT = Cint(-7)
const ERROR_NOT_SUPPORTED = Cint(-12)

const TRANSFER_COMPLETED = Cint(0)
const TRANSFER_ERROR = Cint(1)
const TRANSFER_TIMED_OUT = Cint(2)
const TRANSFER_CANCELLED = Cint(3)
const TRANSFER_STALL = Cint(4)
const TRANSFER_NO_DEVICE = Cint(5)
const TRANSFER_OVERFLOW = Cint(6)

const TRANSFER_TYPE_INTERRUPT = UInt8(3)

const TRANSFER_STATUS_NAMES = Dict(
    TRANSFER_COMPLETED => "completed", TRANSFER_ERROR => "error",
    TRANSFER_TIMED_OUT => "timed out", TRANSFER_CANCELLED => "cancelled",
    TRANSFER_STALL => "stall", TRANSFER_NO_DEVICE => "device disconnected",
    TRANSFER_OVERFLOW => "overflow")

struct DeviceDescriptor
    bLength::UInt8
    bDescriptorType::UInt8
    bcdUSB::UInt16
    bDeviceClass::UInt8
    bDeviceSubClass::UInt8
    bDeviceProtocol::UInt8
    bMaxPacketSize0::UInt8
    idVendor::UInt16
    idProduct::UInt16
    bcdDevice::UInt16
    iManufacturer::UInt8
    iProduct::UInt8
    iSerialNumber::UInt8
    bNumConfigurations::UInt8
end
DeviceDescriptor() = DeviceDescriptor(ntuple(_ -> 0, 14)...)

# Public part of `struct libusb_transfer` (no iso packets). Julia's layout rules match C's
# on all supported platforms (32- and 64-bit), so field offsets line up.
struct Transfer
    dev_handle::Ptr{Cvoid}
    flags::UInt8
    endpoint::UInt8
    type::UInt8
    timeout::Cuint
    status::Cint
    length::Cint
    actual_length::Cint
    callback::Ptr{Cvoid}
    user_data::Ptr{Cvoid}
    buffer::Ptr{UInt8}
    num_iso_packets::Cint
end

struct Timeval
    tv_sec::Clong
    tv_usec::Clong
end

struct LibUSBError <: Exception
    func::String
    code::Cint
end
function Base.showerror(io::IO, e::LibUSBError)
    name = unsafe_string(@ccall libusb.libusb_error_name(e.code::Cint)::Cstring)
    print(io, "libusb error in $(e.func): $name ($(e.code))")
end

check(r, func) = r < 0 ? throw(LibUSBError(func, Cint(r))) : r

# --- context ---------------------------------------------------------------

const CONTEXT = Ref{Ptr{Cvoid}}(C_NULL)
const CONTEXT_LOCK = ReentrantLock()

"""Return the package-wide libusb context, initializing it on first use."""
function context()
    lock(CONTEXT_LOCK) do
        if CONTEXT[] == C_NULL
            ctx = Ref{Ptr{Cvoid}}(C_NULL)
            check(@ccall(libusb.libusb_init(ctx::Ptr{Ptr{Cvoid}})::Cint), "libusb_init")
            CONTEXT[] = ctx[]
            atexit(exit_context)
        end
        CONTEXT[]
    end
end

function exit_context()
    lock(CONTEXT_LOCK) do
        if CONTEXT[] != C_NULL
            @ccall libusb.libusb_exit(CONTEXT[]::Ptr{Cvoid})::Cvoid
            CONTEXT[] = C_NULL
        end
    end
end

# --- enumeration -------------------------------------------------------------

"""
    foreach_device(f)

Call `f(dev::Ptr{Cvoid}, desc::DeviceDescriptor)` for every USB device. The device
pointers are only valid inside `f` (unless referenced with `ref_device`).
"""
function foreach_device(f)
    list = Ref{Ptr{Ptr{Cvoid}}}(C_NULL)
    n = check(@ccall(libusb.libusb_get_device_list(context()::Ptr{Cvoid},
                                                   list::Ptr{Ptr{Ptr{Cvoid}}})::Cssize_t),
              "libusb_get_device_list")
    try
        for i in 1:n
            dev = unsafe_load(list[], i)
            desc = Ref(DeviceDescriptor())
            r = @ccall libusb.libusb_get_device_descriptor(dev::Ptr{Cvoid},
                                                           desc::Ptr{DeviceDescriptor})::Cint
            r == 0 && f(dev, desc[])
        end
    finally
        @ccall libusb.libusb_free_device_list(list[]::Ptr{Ptr{Cvoid}}, 1::Cint)::Cvoid
    end
    return nothing
end

bus_number(dev) = Int(@ccall libusb.libusb_get_bus_number(dev::Ptr{Cvoid})::UInt8)
device_address(dev) = Int(@ccall libusb.libusb_get_device_address(dev::Ptr{Cvoid})::UInt8)

function open(dev::Ptr{Cvoid})
    h = Ref{Ptr{Cvoid}}(C_NULL)
    check(@ccall(libusb.libusb_open(dev::Ptr{Cvoid}, h::Ptr{Ptr{Cvoid}})::Cint), "libusb_open")
    return h[]
end

close(h::Ptr{Cvoid}) = @ccall libusb.libusb_close(h::Ptr{Cvoid})::Cvoid

function string_descriptor(h::Ptr{Cvoid}, index::Integer)
    index == 0 && return ""
    buf = zeros(UInt8, 256)
    n = @ccall libusb.libusb_get_string_descriptor_ascii(h::Ptr{Cvoid}, UInt8(index)::UInt8,
                                                         buf::Ptr{UInt8}, length(buf)::Cint)::Cint
    n < 0 && return ""
    return String(buf[1:n])
end

# Not supported on Windows/macOS: ignore the error there.
set_auto_detach_kernel_driver(h, on::Bool) =
    @ccall libusb.libusb_set_auto_detach_kernel_driver(h::Ptr{Cvoid}, Cint(on)::Cint)::Cint

claim_interface(h, iface) =
    check(@ccall(libusb.libusb_claim_interface(h::Ptr{Cvoid}, iface::Cint)::Cint),
          "libusb_claim_interface")

release_interface(h, iface) =
    @ccall libusb.libusb_release_interface(h::Ptr{Cvoid}, iface::Cint)::Cint

"""Reset the device at the USB level. Returns the libusb code: 0 if the handle is still
valid, `ERROR_NOT_FOUND` (-5) if the device re-enumerated and must be reopened."""
reset_device(h) = @ccall libusb.libusb_reset_device(h::Ptr{Cvoid})::Cint

clear_halt(h, ep) = @ccall libusb.libusb_clear_halt(h::Ptr{Cvoid}, ep::UInt8)::Cint

# --- synchronous I/O -------------------------------------------------------

"""
    bulk_transfer(h, endpoint, buf, timeout_ms) -> Int

Bulk transfer on `endpoint` (direction from bit 7). Returns bytes transferred.
"""
function bulk_transfer(h::Ptr{Cvoid}, ep::UInt8, buf::Vector{UInt8}, timeout_ms::Integer)
    n = Ref{Cint}(0)
    r = GC.@preserve buf @ccall libusb.libusb_bulk_transfer(
        h::Ptr{Cvoid}, ep::UInt8, buf::Ptr{UInt8}, length(buf)::Cint,
        n::Ptr{Cint}, Cuint(timeout_ms)::Cuint)::Cint
    check(r, "libusb_bulk_transfer(0x$(string(ep; base = 16)))")
    return Int(n[])
end

# --- asynchronous I/O ------------------------------------------------------

alloc_transfer() = @ccall libusb.libusb_alloc_transfer(0::Cint)::Ptr{Transfer}
free_transfer(t::Ptr{Transfer}) = @ccall libusb.libusb_free_transfer(t::Ptr{Transfer})::Cvoid
submit_transfer(t::Ptr{Transfer}) = @ccall libusb.libusb_submit_transfer(t::Ptr{Transfer})::Cint
cancel_transfer(t::Ptr{Transfer}) = @ccall libusb.libusb_cancel_transfer(t::Ptr{Transfer})::Cint

"""Equivalent of the C inline `libusb_fill_interrupt_transfer`."""
function fill_interrupt_transfer!(t::Ptr{Transfer}, h, ep, buf::Ptr{UInt8}, len, cb, user, timeout_ms)
    old = unsafe_load(t)
    unsafe_store!(t, Transfer(h, old.flags, ep, TRANSFER_TYPE_INTERRUPT, Cuint(timeout_ms),
                              old.status, Cint(len), Cint(0), cb, user, buf, Cint(0)))
    return t
end

"""
    handle_events(timeout_s)

Process pending libusb events (runs transfer callbacks in the calling thread),
waiting at most `timeout_s` seconds.
"""
function handle_events(timeout_s::Real)
    us = max(0, round(Int, timeout_s * 1e6))
    tv = Ref(Timeval(us ÷ 1_000_000, us % 1_000_000))
    r = @ccall libusb.libusb_handle_events_timeout(context()::Ptr{Cvoid}, tv::Ptr{Timeval})::Cint
    check(r, "libusb_handle_events_timeout")
end

end # module LibUSB
