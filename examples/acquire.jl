# Acquire the 8 channels of a USB2DaqsA board into a CSV file.
#
#   julia --project=. examples/acquire.jl --rate 10000 --time 2 --out data.csv
#
# Options (also accepted as --rate=10000 etc.):
#   --rate HZ     sample rate per channel in Hz (1 to 100000)   [default 1000]
#   --time SEC    acquisition time in seconds                    [default 5]
#   --out FILE    output CSV file                                [default data.csv]
#   --help        show this help
#
# The CSV has a header "t,AN1,...,AN8": time in seconds, then the voltages. Data is
# written while it is acquired, so long acquisitions don't need to fit in memory.
# Ctrl-C stops early and keeps what was written.
using USB2DaqsA

const USAGE = """
    usage: julia --project=. examples/acquire.jl [--rate HZ] [--time SEC] [--out FILE]

      --rate HZ    sample rate per channel in Hz, 1 to 100000 (default 1000)
      --time SEC   acquisition time in seconds (default 5)
      --out FILE   output CSV file (default data.csv)
    """

function parse_args(args)
    opts = Dict("rate" => "1000", "time" => "5", "out" => "data.csv")
    i = 1
    while i <= length(args)
        a = args[i]
        a in ("-h", "--help") && (print(USAGE); exit(0))
        startswith(a, "--") || usage_error("unexpected argument \"$a\"")
        name, value = occursin('=', a) ? split(a[3:end], '='; limit = 2) : (a[3:end], nothing)
        haskey(opts, name) || usage_error("unknown option --$name")
        if value === nothing
            i += 1
            i <= length(args) || usage_error("--$name needs a value")
            value = args[i]
        end
        opts[name] = value
        i += 1
    end
    rate = tryparse(Float64, opts["rate"])
    (rate === nothing || !(1 <= rate <= 100_000)) && usage_error("--rate must be a number from 1 to 100000 Hz")
    time = tryparse(Float64, opts["time"])
    (time === nothing || !(time > 0)) && usage_error("--time must be a positive number of seconds")
    return (; rate, time, out = opts["out"])
end

function usage_error(msg)
    println(stderr, "error: ", msg, "\n\n", USAGE)
    exit(1)
end

# Formatting a whole block into a buffer and writing it at once is fast enough to keep
# up with 100 kHz × 8 channels.
function write_block(io, buf, block, k0, rate)
    for i in axes(block, 1)
        print(buf, round((k0 + i - 1) / rate; digits = 9))
        for ch in axes(block, 2)
            print(buf, ',', round(block[i, ch]; digits = 5))
        end
        print(buf, '\n')
    end
    write(io, take!(buf))
end

function main(args)
    (; rate, time, out) = parse_args(args)
    n = round(Int, rate * time)
    n >= 1 || usage_error("--rate × --time gives no samples")

    open_daq() do daq
        cfg = configure!(daq; samplerate = rate, trigger = :period)
        actual = samplerate(cfg)
        println("Board ", serial(daq), " (", backend(daq), "), range ±", cfg.range, " V, ",
                actual, " Hz, ", n, " samples (", round(n / actual; digits = 3), " s) -> ", out)

        k = 0
        t0 = Base.time()
        open(out, "w") do io
            println(io, "t,", join(("AN$i" for i in 1:8), ","))
            buf = IOBuffer()
            try
                stream(daq; max_cycles = n) do block
                    write_block(io, buf, block, k, actual)
                    k += size(block, 1)
                    true
                end
            catch e
                e isa InterruptException || rethrow()
                println("\nInterrupted.")
            end
        end
        elapsed = Base.time() - t0
        println("Wrote ", k, " samples to ", out, " in ", round(elapsed; digits = 2), " s",
                k < n ? " (stopped early)" : "")
    end
end

main(ARGS)
