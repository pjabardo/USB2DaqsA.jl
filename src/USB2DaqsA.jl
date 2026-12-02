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
       DaqConfig, ADCConfigRaw, to_volts, samplerate, period_seconds,
       reset!, dfu_pin, dfu_pin!

"""
Abstract supertype of open USB2DaqsA boards ([`LibUSBDaq`](@ref), [`VendorDaq`](@ref)).
"""
abstract type AbstractDaq end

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
