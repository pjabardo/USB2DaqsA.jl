# Example: acquire a block of data, then stream to a CSV file.
#
#   julia --project=. examples/acquire.jl
#
# On Windows with the vendor driver, first point to the DLL, e.g.
#   ENV["USB2DAQSA_DLL"] = raw"C:\path\to\VC\64bit\USB2DaqsA.dll"
using USB2DaqsA
using Printf

println("Boards: ", list_devices())

open_daq() do daq
    println("Opened ", daq, ", firmware ", firmware_version(daq))

    # Single reading of the 8 channels (volts)
    println("read_once: ", round.(read_once(daq); digits = 4))

    # 10 000 samples per channel at 20 kHz, ±10 V range
    x = acquire(daq, 10_000; samplerate = 20_000, range = 10, oversampling = 1, trigger = :period)
    println("acquired ", size(x), "; channel means = ", round.(vec(sum(x; dims = 1)) ./ size(x, 1); digits = 4))

    # Stream 5 s at 1 kHz into a CSV file
    open("stream.csv", "w") do io
        println(io, "t,", join(("AN$i" for i in 1:8), ","))
        k = 0
        stream(daq; samplerate = 1000, max_cycles = 5000) do block
            for row in eachrow(block)
                @printf(io, "%.4f", k / 1000)
                foreach(v -> @printf(io, ",%.5f", v), row)
                println(io)
                k += 1
            end
            true   # return false to stop early
        end
    end
    println("wrote stream.csv")
end
