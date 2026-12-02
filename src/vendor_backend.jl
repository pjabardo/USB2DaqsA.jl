# Backend using the manufacturer's USB2DaqsA.dll (Windows only, needs the vendor driver
# "M3F2xm_DRV_*_Setup.exe" installed). The DLL is not redistributed with this package:
# point to it with `open_daq(backend = :vendor, dll = "path/to/USB2DaqsA.dll")` or the
# environment variable USB2DAQSA_DLL. Use the 64-bit DLL with 64-bit Julia.

const _VENDOR_LIBS = Dict{String,Ptr{Cvoid}}()

"""
    bundled_dll() -> Union{String,Nothing}

Path of the manufacturer's `USB2DaqsA.dll` shipped with this package for Julia's word
size (`deps/vendor/win64` or `deps/vendor/win32`), or `nothing` if it isn't there.
"""
function bundled_dll()
    p = normpath(joinpath(@__DIR__, "..", "deps", "vendor", "win$(Sys.WORD_SIZE)", "USB2DaqsA.dll"))
    return isfile(p) ? p : nothing
end

# Which DLL to use when none is passed explicitly: ENV["USB2DAQSA_DLL"] if it can be
# loaded by this Julia, otherwise the bundled one, otherwise search the DLL path.
function _default_dll()
    bundled = bundled_dll()
    env = get(ENV, "USB2DAQSA_DLL", "")
    if !isempty(env)
        bits = dll_bits(env)
        if bits !== nothing && bits != Sys.WORD_SIZE && bundled !== nothing
            @warn "USB2DAQSA_DLL points to a $bits-bit DLL, which $(Sys.WORD_SIZE)-bit Julia can't load " *
                  "(\"$env\"); using the bundled $(Sys.WORD_SIZE)-bit DLL instead." maxlog = 1
            return bundled
        end
        return env
    end
    return something(bundled, "USB2DaqsA.dll")
end

"""
    dll_bits(path) -> Union{Int,Nothing}

Word size (32 or 64) a Windows DLL was built for, read from its PE header; `nothing` if
the file is missing or not a recognizable PE file.
"""
function dll_bits(path::AbstractString)
    isfile(path) || return nothing
    try
        open(path) do io
            read(io, UInt16) == 0x5a4d || return nothing            # "MZ"
            seek(io, 0x3c); pe = ltoh(read(io, UInt32))
            seek(io, pe); read(io, UInt32) == htol(0x00004550) || return nothing   # "PE\0\0"
            machine = ltoh(read(io, UInt16))
            machine == 0x014c ? 32 : machine in (0x8664, 0xaa64) ? 64 : nothing
        end
    catch
        nothing
    end
end

function _dll_load_error(path)
    hint = "Pass `dll = \"...\\64bit\\USB2DaqsA.dll\"` or set ENV[\"USB2DAQSA_DLL\"]."
    bits = dll_bits(path)
    if isabspath(path) && !isfile(path)
        return "Vendor DLL \"$path\" does not exist. $hint"
    elseif bits !== nothing && bits != Sys.WORD_SIZE
        return "Vendor DLL \"$path\" is a $bits-bit DLL and cannot be loaded by $(Sys.WORD_SIZE)-bit Julia. " *
               "The DLL installed with the USB2DaqsA app (Program Files (x86)) is 32-bit; use the " *
               "$(Sys.WORD_SIZE)-bit DLL from the manufacturer's VC.zip (folder VC/$(Sys.WORD_SIZE)bit). $hint"
    else
        return "Could not load the vendor DLL \"$path\". $hint It must match Julia's word size ($(Sys.WORD_SIZE)-bit)."
    end
end

_usb_notify(::UInt8, ::UInt32) = nothing
const USB_NOTIFY_CALLBACK = Ref{Ptr{Cvoid}}(C_NULL)

function _load_vendor_dll(path::AbstractString)
    Sys.iswindows() || error("The vendor DLL backend only works on Windows; use backend = :libusb")
    get!(_VENDOR_LIBS, path) do
        lib = Libdl.dlopen(path; throw_error = false)
        lib === nothing && error(_dll_load_error(path))
        # Required first call (manual, step 1): the DLL enumerates boards here. Without it
        # M3F20xm_OpenDevice finds nothing. Its return value is not meaningful.
        ccall(_fn(lib, :M3F20xm_SetUSBNotify), Bool, (Bool, Ptr{Cvoid}), false, USB_NOTIFY_CALLBACK[])
        # Enumeration completes asynchronously (~0.5 s): wait until a board shows up.
        buf = zeros(UInt8, 64)
        deadline = time() + 1.5
        while time() < deadline &&
              all(i -> ccall(_fn(lib, :M3F20xm_GetSerialNo), UInt8, (UInt8, Ptr{UInt8}), i, buf) == 0,
                  0:_VENDOR_MAX_DEVICES-1)
            sleep(0.05)
        end
        lib
    end
end

const _VENDOR_MAX_DEVICES = 10

function _vendor_list(dll::AbstractString)
    lib = _load_vendor_dll(dll)
    out = DeviceEntry[]
    buf = zeros(UInt8, 64)
    for i in 0:_VENDOR_MAX_DEVICES-1
        fill!(buf, 0)
        st = ccall(_fn(lib, :M3F20xm_GetSerialNo), UInt8, (UInt8, Ptr{UInt8}), i, buf)
        st == 0 && continue                 # 0 = no device, 1 = free, 2 = in use
        s = String(buf[1:something(findfirst(==(0x00), buf), length(buf) + 1)-1])
        push!(out, _device_entry(:vendor, s, st == 1; index = i))
    end
    return out
end

"""
    VendorDaq

USB2DaqsA board accessed through the manufacturer's Windows DLL. Create with
[`open_daq`](@ref)`(backend = :vendor)`.
"""
mutable struct VendorDaq <: AbstractDaq
    lib::Ptr{Cvoid}
    index::UInt8
    serial::String
    range::Int
    streaming::Bool
    pending::Vector{UInt8}
    readbuf::Vector{UInt8}
end

backend(::VendorDaq) = :vendor
serial(d::VendorDaq) = d.serial
Base.isopen(d::VendorDaq) = d.index != 0xFF

_fn(lib::Ptr{Cvoid}, name::Symbol) = Libdl.dlsym(lib, name)
_fn(d::VendorDaq, name::Symbol) = _fn(d.lib, name)

function _vcheck(ok::Bool, name)
    ok || error("$name failed")
    return nothing
end

function VendorDaq(; serial::Union{Nothing,AbstractString} = nothing,
                   dll::AbstractString = _default_dll())
    lib = _load_vendor_dll(dll)
    idx = if serial === nothing
        ccall(_fn(lib, :M3F20xm_OpenDevice), UInt8, ())
    else
        ccall(_fn(lib, :M3F20xm_OpenDeviceByNumber), UInt8, (Cstring,), serial)
    end
    idx == 0xFF && error(serial === nothing ? "M3F20xm_OpenDevice: no board found (is the vendor driver installed?)" :
                                              "M3F20xm_OpenDeviceByNumber: board \"$serial\" not found")
    ccall(_fn(lib, :M3F20xm_Verify), Bool, (UInt8,), idx) ||
        @warn "M3F20xm_Verify reported that board $idx is not authorized"
    sbuf = zeros(UInt8, 64)
    ccall(_fn(lib, :M3F20xm_GetSerialNo), UInt8, (UInt8, Ptr{UInt8}), idx, sbuf)
    k = something(findfirst(==(0x00), sbuf), length(sbuf) + 1)
    d = VendorDaq(lib, idx, String(sbuf[1:k-1]), 10, false, UInt8[], Vector{UInt8}(undef, 64 * 1024))
    d.range = DaqConfig(_get_raw_config(d)).range
    return d
end

function Base.close(d::VendorDaq)
    isopen(d) || return nothing
    d.streaming && try _stop_stream!(d) catch end
    ccall(_fn(d, :M3F20xm_CloseDevice), Bool, (UInt8,), d.index)
    d.index = 0xFF
    return nothing
end

function _check_open(d::VendorDaq)
    isopen(d) || throw(ArgumentError("device is closed"))
end

function _get_raw_config(d::VendorDaq)
    _check_open(d)
    r = Ref(ADCConfigRaw())
    _vcheck(ccall(_fn(d, :M3F20xm_ADCGetConfig), Bool, (UInt8, Ref{ADCConfigRaw}), d.index, r),
            "M3F20xm_ADCGetConfig")
    return r[]
end

function _set_raw_config(d::VendorDaq, raw::ADCConfigRaw)
    _check_open(d)
    _vcheck(ccall(_fn(d, :M3F20xm_ADCSetConfig), Bool, (UInt8, Ref{ADCConfigRaw}), d.index, Ref(raw)),
            "M3F20xm_ADCSetConfig")
end

function firmware_version(d::VendorDaq)
    _check_open(d)
    buf = zeros(UInt8, 128)
    _vcheck(ccall(_fn(d, :M3F20xm_GetVersion), Bool, (UInt8, UInt8, Ptr{UInt8}), d.index, 2, buf),
            "M3F20xm_GetVersion")
    return String(buf[1:something(findfirst(==(0x00), buf), length(buf) + 1)-1])
end

function _read_once_raw(d::VendorDaq)
    _check_open(d)
    d.streaming && throw(ArgumentError("cannot read_once while streaming; call stop! first"))
    v = zeros(UInt16, NCHANNELS)
    _vcheck(ccall(_fn(d, :M3F20xm_ADCRead), Bool, (UInt8, Ptr{UInt16}), d.index, v), "M3F20xm_ADCRead")
    return reinterpret(Int16, v)
end

function _start_stream!(d::VendorDaq)
    _check_open(d)
    d.streaming && throw(ArgumentError("already streaming"))
    _vcheck(ccall(_fn(d, :M3F20xm_InitFIFO), Bool, (UInt8,), d.index), "M3F20xm_InitFIFO")
    _vcheck(ccall(_fn(d, :M3F20xm_ADCStart), Bool, (UInt8,), d.index), "M3F20xm_ADCStart")
    d.streaming = true
    return nothing
end

function _poll_bytes!(d::VendorDaq, timeout::Real)
    d.streaming || throw(ArgumentError("not streaming; call start! first"))
    deadline = time() + timeout
    left = Ref{UInt32}(0)
    while true
        _vcheck(ccall(_fn(d, :M3F20xm_GetFIFOLeft), Bool, (UInt8, Ref{UInt32}), d.index, left),
                "M3F20xm_GetFIFOLeft")
        if left[] > 0
            n = min(Int(left[]), length(d.readbuf))
            got = Ref{UInt32}(0)
            _vcheck(ccall(_fn(d, :M3F20xm_ReadFIFO), Bool, (UInt8, Ptr{UInt8}, UInt32, Ref{UInt32}),
                          d.index, d.readbuf, n, got), "M3F20xm_ReadFIFO")
            return d.readbuf[1:Int(got[])]
        end
        time() >= deadline && return UInt8[]
        sleep(0.001)
    end
end

function _stop_stream!(d::VendorDaq)
    d.streaming || return nothing
    d.streaming = false
    _vcheck(ccall(_fn(d, :M3F20xm_ADCStop), Bool, (UInt8,), d.index), "M3F20xm_ADCStop")
end

"""
    reset!(daq::VendorDaq)

Reset the AD7606 through the vendor DLL. (With the libusb backend `reset!` resets the
board at the USB level instead, see [`reset!(::LibUSBDaq)`](@ref).)
"""
function reset!(d::VendorDaq)
    _check_open(d)
    _vcheck(ccall(_fn(d, :M3F20xm_ADCReset), Bool, (UInt8,), d.index), "M3F20xm_ADCReset")
end

"""
    dfu_pin(daq::VendorDaq) -> Bool

Read the level of the DFU pin, which doubles as a digital output (vendor backend only).
"""
function dfu_pin(d::VendorDaq)
    _check_open(d)
    lvl = Ref{UInt8}(0)
    _vcheck(ccall(_fn(d, :M3F20xm_DFUPinGet), Bool, (UInt8, Ref{UInt8}), d.index, lvl), "M3F20xm_DFUPinGet")
    return lvl[] != 0
end

"""
    dfu_pin!(daq::VendorDaq, high::Bool)

Drive the DFU pin high or low (vendor backend only).
"""
function dfu_pin!(d::VendorDaq, high::Bool)
    _check_open(d)
    _vcheck(ccall(_fn(d, :M3F20xm_DFUPinSet), Bool, (UInt8, UInt8), d.index, high), "M3F20xm_DFUPinSet")
end

dfu_pin(d::AbstractDaq) =
    throw(ArgumentError("dfu_pin is only available with the vendor DLL backend (its USB command is undocumented)"))
dfu_pin!(d::AbstractDaq, ::Bool) =
    throw(ArgumentError("dfu_pin! is only available with the vendor DLL backend (its USB command is undocumented)"))
