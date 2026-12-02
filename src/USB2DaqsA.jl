"""
    USB2DaqsA

Julia driver for the Onyib USB2DaqsA acquisition card (AD7606, 8 channels, 16 bit,
up to 100 kS/s per channel over USB).

```julia
using USB2DaqsA
open_daq() do daq
    configure!(daq; range = 10, samplerate = 10_000)
    data = acquire(daq, 5_000)        # 5000 × 8 matrix in volts
end
```

See [`open_daq`](@ref), [`configure!`](@ref), [`read_once`](@ref), [`acquire`](@ref),
[`stream`](@ref).
"""
module USB2DaqsA

using Libdl

export open_daq, list_devices, getconfig, configure!, read_once, acquire, stream,
       start!, stop!, readframes!, firmware_version, serial, backend,
       DaqConfig, ADCConfigRaw, DeviceEntry, to_volts, samplerate, period_seconds,
       reset!, dfu_pin, dfu_pin!

"""
Abstract supertype of open USB2DaqsA boards ([`LibUSBDaq`](@ref), [`VendorDaq`](@ref)).
"""
abstract type AbstractDaq end

"""
    DeviceEntry

One board found by [`list_devices`](@ref). Fields: `backend` (`:libusb` or `:vendor`),
`serial`, `accessible`, plus `bus`/`address` (libusb) or `index` (vendor DLL); fields
that don't apply are `nothing`.
"""
struct DeviceEntry
    backend::Symbol
    serial::String
    accessible::Bool
    bus::Union{Int,Nothing}
    address::Union{Int,Nothing}
    index::Union{Int,Nothing}
end

_device_entry(backend, serial, accessible; bus = nothing, address = nothing, index = nothing) =
    DeviceEntry(backend, serial, accessible, bus, address, index)

function Base.show(io::IO, d::DeviceEntry)
    print(io, "USB2DaqsA board ", isempty(d.serial) ? "(serial unknown)" : repr(d.serial), " via ")
    if d.backend === :libusb
        print(io, "libusb (bus $(d.bus), address $(d.address))")
    else
        print(io, "vendor DLL (index $(d.index))")
    end
    print(io, d.accessible ? ", available" :
              d.backend === :vendor ? ", in use by another program" : ", not accessible")
end

function serial end
function backend end
function firmware_version end

include("config.jl")
include("libusb.jl")
include("libusb_backend.jl")
include("vendor_backend.jl")
include("api.jl")

function __init__()
    TRANSFER_CALLBACK[] = @cfunction(_transfer_callback, Cvoid, (Ptr{LibUSB.Transfer},))
    USB_NOTIFY_CALLBACK[] = @cfunction(_usb_notify, Cvoid, (UInt8, UInt32))
end

end # module
