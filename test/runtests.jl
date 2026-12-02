using Test
using USB2DaqsA
using USB2DaqsA: ADCConfigRaw, tobytes, bytes_to_frames, command_packet, period_from_rate,
                 LibUSB, ADC_CONFIG_SIZE

@testset "USB2DaqsA" begin

    @testset "ADC_CONFIG layout" begin
        @test sizeof(ADCConfigRaw) == 20
        @test fieldoffset(ADCConfigRaw, 7) == 8    # period
        @test fieldoffset(ADCConfigRaw, 9) == 12   # cycle_count
        @test fieldoffset(ADCConfigRaw, 10) == 16  # max_cycles

        raw = ADCConfigRaw(0x10, 0x01, 0x0000, 0x00, 0x00, 0x0000, 0x000a, 0x0000, 0x00000000, 0x000aae60)
        b = tobytes(raw)
        # Same bytes the manufacturer's Linux demo sends (range ±10 V, period mode, 10 µs, 700000 cycles)
        @test b == UInt8[0x10, 0x01, 0, 0, 0, 0, 0, 0, 0x0a, 0, 0, 0, 0, 0, 0, 0, 0x60, 0xae, 0x0a, 0x00]
        @test ADCConfigRaw(b) == raw
        # Native memory layout matches (used by the vendor DLL backend)
        @test collect(reinterpret(UInt8, [raw])) == b
    end

    @testset "DaqConfig encode/decode" begin
        raw = ADCConfigRaw(0x10, 0x81, 0, 0, 0, 0, 10, 0, 1234, 700000)
        c = DaqConfig(raw)
        @test c.range == 10
        @test c.oversampling == 1
        @test c.period == 10 && c.period_unit === :us
        @test c.trigger === :period
        @test c.sampling
        @test c.cycle_count == 1234
        @test c.max_cycles == 700000
        @test samplerate(c) ≈ 100_000

        c2 = DaqConfig(range = 5, oversampling = 8, period = 2, period_unit = :ms,
                       trigger = :threshold, edge = :both, threshold_mv = 1500,
                       threshold_below = true, threshold_channel = 3, max_cycles = 42)
        base = ADCConfigRaw(0, 0, 0xBEEF, 0, 0x77, 0xCAFE, 0, 0, 0, 0)
        r2 = ADCConfigRaw(c2, base)
        @test r2.adc_options == 0x23           # ms unit | ±5 V | OS=8 (3)
        @test r2.trig_options == 0x1b          # below | both edges | threshold mode
        @test r2.main_channel == 2             # 0-based
        @test r2.reserved1 == 0xBEEF && r2.unused == 0x77 && r2.reserved2 == 0xCAFE
        c3 = DaqConfig(r2)
        for f in (:range, :oversampling, :period, :period_unit, :trigger, :edge,
                  :threshold_mv, :threshold_below, :threshold_channel, :max_cycles)
            @test getfield(c3, f) == getfield(c2, f)
        end
        @test period_seconds(c3) ≈ 2e-3

        @test_throws ArgumentError ADCConfigRaw(DaqConfig(range = 7))
        @test_throws ArgumentError ADCConfigRaw(DaqConfig(oversampling = 3))
        @test_throws ArgumentError ADCConfigRaw(DaqConfig(period = 5))           # 5 µs < 10 µs
        @test_throws ArgumentError ADCConfigRaw(DaqConfig(trigger = :foo))
        @test_throws ArgumentError ADCConfigRaw(DaqConfig(threshold_channel = 9))
        # GPIO trigger ignores the period limits
        @test ADCConfigRaw(DaqConfig(trigger = :gpio, period = 1)).trig_options == 0x00
        @test_logs (:warn,) ADCConfigRaw(DaqConfig(oversampling = 64, period = 10))
    end

    @testset "sample rate" begin
        @test period_from_rate(100_000) == (10, :us)
        @test period_from_rate(1000) == (1000, :us)
        @test period_from_rate(10) == (100, :ms)     # 100000 µs does not fit in UInt16
        @test period_from_rate(1) == (1000, :ms)
        @test (@test_logs (:warn,) period_from_rate(30_000)) == (33, :us)
    end

    @testset "data conversion" begin
        @test to_volts(Int16(0), 10) == 0
        @test to_volts(typemin(Int16), 10) == -10
        @test to_volts(Int16(16384), 5) == 2.5
        @test to_volts(0xFFFF, 10) ≈ -10 / 32768     # raw UInt16 codes work too
        @test to_volts(Int16[-16384, 16384], 10) == [-5.0, 5.0]

        codes = Int16[i * 100 + ch for i in 1:3, ch in 1:8]   # 3 frames × 8 channels
        bytes = collect(reinterpret(UInt8, vec(permutedims(codes))))  # AN1..AN8 per frame
        @test bytes_to_frames(bytes) == codes
        @test bytes_to_frames(vcat(bytes, UInt8[1, 2, 3])) == codes   # partial frame ignored
        @test size(bytes_to_frames(bytes, 2)) == (2, 8)
        @test_throws ArgumentError bytes_to_frames(bytes, 4)
    end

    @testset "command packets" begin
        p = command_packet(0x86, 0x13)
        @test length(p) == 64 && p[1] == 0x86 && p[2] == 0x13 && all(iszero, p[3:end])
        cfg = tobytes(ADCConfigRaw(0x10, 0x01, 0, 0, 0, 0, 10, 0, 0, 0))
        p = command_packet(0x86, 0x12, cfg)
        @test p[9:28] == cfg && all(iszero, p[3:8]) && all(iszero, p[29:end])
    end

    @testset "libusb bindings" begin
        @test sizeof(LibUSB.DeviceDescriptor) == 18
        P = sizeof(Ptr{Cvoid})
        @test fieldoffset(LibUSB.Transfer, 4) == P + 2      # type
        @test fieldoffset(LibUSB.Transfer, 5) == P + 4      # timeout
        @test fieldoffset(LibUSB.Transfer, 8) == P + 16     # actual_length
        @test fieldoffset(LibUSB.Transfer, 9) == 2P + 16    # callback (pointer aligned)
        @test fieldoffset(LibUSB.Transfer, 12) == 5P + 16   # num_iso_packets
        @test LibUSB.context() != C_NULL
        devs = list_devices(backend = :libusb)          # must not throw without hardware
        @test eltype(devs) == USB2DaqsA.DeviceEntry
        @test list_devices() isa Vector{USB2DaqsA.DeviceEntry}   # :auto, may warn
        @test devs isa Vector
        @info "Boards visible to libusb: $(length(devs))" devs
        @test_throws ArgumentError open_daq(backend = :nope)
    end

    @testset "DLL bitness" begin
        # Minimal fake PE headers
        function fakepe(machine)
            b = zeros(UInt8, 0x90)
            b[1:2] .= codeunits("MZ")
            b[0x3d] = 0x80                                  # e_lfanew = 0x80
            b[0x81:0x84] .= UInt8['P', 'E', 0, 0]
            b[0x85] = machine % UInt8; b[0x86] = (machine >> 8) % UInt8
            f = tempname() * ".dll"; write(f, b); f
        end
        f32, f64 = fakepe(0x014c), fakepe(0x8664)
        @test USB2DaqsA.dll_bits(f32) == 32
        @test USB2DaqsA.dll_bits(f64) == 64
        @test USB2DaqsA.dll_bits(@__FILE__) === nothing
        @test USB2DaqsA.dll_bits(tempname()) === nothing
        other = Sys.WORD_SIZE == 64 ? f32 : f64
        @test occursin("cannot be loaded", USB2DaqsA._dll_load_error(other))
        @test occursin("does not exist", USB2DaqsA._dll_load_error(tempname()))

        # Bundled DLLs: right bitness, and preferred over a wrong-bitness USB2DAQSA_DLL
        b = USB2DaqsA.bundled_dll()
        if b !== nothing
            @test USB2DaqsA.dll_bits(b) == Sys.WORD_SIZE
            withenv("USB2DAQSA_DLL" => nothing) do
                @test USB2DaqsA._default_dll() == b
            end
            withenv("USB2DAQSA_DLL" => other) do
                @test (@test_logs (:warn,) USB2DaqsA._default_dll()) == b
            end
            withenv("USB2DAQSA_DLL" => "C:/custom/USB2DaqsA.dll") do   # unknown file: respected
                @test USB2DaqsA._default_dll() == "C:/custom/USB2DaqsA.dll"
            end
        end
        rm(f32); rm(f64)
    end

    # Hardware tests: set USB2DAQSA_HW=1 (and optionally USB2DAQSA_BACKEND=vendor).
    if get(ENV, "USB2DAQSA_HW", "0") == "1"
        @testset "hardware" begin
            be = Symbol(get(ENV, "USB2DAQSA_BACKEND", "auto"))
            open_daq(backend = be) do daq
                @info "Opened" daq firmware_version(daq)
                cfg = configure!(daq; range = 10, oversampling = 1, trigger = :period,
                                 samplerate = 10_000, max_cycles = 0)
                @test cfg.range == 10 && cfg.period == 100 && cfg.trigger === :period
                v = read_once(daq)
                @test length(v) == 8 && all(abs.(v) .<= 10)
                x = acquire(daq, 2000)
                @test size(x) == (2000, 8)
                @test all(abs.(x) .<= 10)
                n = Ref(0)
                total = stream(daq; max_cycles = 3000) do block
                    n[] += size(block, 1)
                    true
                end
                @test total == 3000 == n[]
                if backend(daq) === :libusb
                    # USB reset in the middle of a stream, then the board must work again
                    configure!(daq; max_cycles = 0)
                    start!(daq)
                    readframes!(daq; timeout = 0.2)
                    reset!(daq)
                    @test isopen(daq)
                    @test !isempty(firmware_version(daq))
                    @test size(acquire(daq, 1000)) == (1000, 8)
                end
            end
        end
    end
end
