# ADC configuration: the raw firmware struct and a friendly Julia view of it.

"""
    ADCConfigRaw

Bit-exact mirror of the firmware's `ADC_CONFIG` struct (20 bytes, little endian).

| offset | field          | meaning                                                         |
|-------:|----------------|-----------------------------------------------------------------|
| 0      | `adc_options`  | bit5 period unit (0 µs, 1 ms); bit4 range (1 ±10 V, 0 ±5 V); bits0-2 AD7606 OS |
| 1      | `trig_options` | bit7 sampling active; bit4 threshold compare (0 ≥, 1 ≤); bits2-3 GPIO edge; bits0-1 trigger mode |
| 2      | `reserved1`    | unused                                                          |
| 4      | `main_channel` | channel used for threshold triggering                           |
| 5      | `unused`       | unused (`byCheckCnt` in some firmware headers)                  |
| 6      | `reserved2`    | unused                                                          |
| 8      | `period`       | sampling period, unit given by `adc_options` bit5               |
| 10     | `trig_mv`      | threshold voltage in mV (non-negative)                          |
| 12     | `cycle_count`  | current number of sampled rounds (read only)                    |
| 16     | `max_cycles`   | stop after this many rounds; 0 = sample forever                 |
"""
struct ADCConfigRaw
    adc_options::UInt8
    trig_options::UInt8
    reserved1::UInt16
    main_channel::UInt8
    unused::UInt8
    reserved2::UInt16
    period::UInt16
    trig_mv::UInt16
    cycle_count::UInt32
    max_cycles::UInt32
end

const ADC_CONFIG_SIZE = 20
@assert sizeof(ADCConfigRaw) == ADC_CONFIG_SIZE

ADCConfigRaw() = ADCConfigRaw(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

_le16(b, i) = UInt16(b[i]) | (UInt16(b[i+1]) << 8)
_le32(b, i) = UInt32(_le16(b, i)) | (UInt32(_le16(b, i + 2)) << 16)
function _put16!(b, i, v)
    b[i] = v % UInt8; b[i+1] = (v >> 8) % UInt8
    return b
end
function _put32!(b, i, v)
    _put16!(b, i, v % UInt16); _put16!(b, i + 2, (v >> 16) % UInt16)
    return b
end

"""
    ADCConfigRaw(bytes::AbstractVector{UInt8})

Decode the 20-byte little-endian firmware representation.
"""
function ADCConfigRaw(b::AbstractVector{UInt8})
    length(b) >= ADC_CONFIG_SIZE ||
        throw(ArgumentError("ADC_CONFIG needs $ADC_CONFIG_SIZE bytes, got $(length(b))"))
    o = firstindex(b) - 1
    return ADCConfigRaw(b[o+1], b[o+2], _le16(b, o + 3), b[o+5], b[o+6], _le16(b, o + 7),
                        _le16(b, o + 9), _le16(b, o + 11), _le32(b, o + 13), _le32(b, o + 17))
end

"""
    tobytes(raw::ADCConfigRaw) -> Vector{UInt8}

Encode as the 20-byte little-endian firmware representation.
"""
function tobytes(c::ADCConfigRaw)
    b = zeros(UInt8, ADC_CONFIG_SIZE)
    b[1] = c.adc_options
    b[2] = c.trig_options
    _put16!(b, 3, c.reserved1)
    b[5] = c.main_channel
    b[6] = c.unused
    _put16!(b, 7, c.reserved2)
    _put16!(b, 9, c.period)
    _put16!(b, 11, c.trig_mv)
    _put32!(b, 13, c.cycle_count)
    _put32!(b, 17, c.max_cycles)
    return b
end

const TRIGGER_MODES = (:gpio, :period, :gpio_period, :threshold)
const GPIO_EDGES = (:falling, :rising, :both)
const OVERSAMPLING = (1, 2, 4, 8, 16, 32, 64)

"""
    DaqConfig

User-level view of the acquisition settings.

Fields (all keyword arguments of the constructor and of [`configure!`](@ref)):

- `range`: input range in volts, `5` (±5 V) or `10` (±10 V).
- `oversampling`: AD7606 oversampling ratio, one of `1, 2, 4, 8, 16, 32, 64`.
  The maximum usable rate drops to `200 kHz / oversampling`.
- `period`, `period_unit`: sampling period as an integer count of `:us` or `:ms`.
  The board supports 10 µs (100 kHz) up to 1000 ms.
- `trigger`: `:period` (sample every period), `:gpio` (one round per TRIG edge),
  `:gpio_period` (first TRIG edge starts periodic sampling) or
  `:threshold` (periodic sampling once `threshold_channel` crosses `threshold_mv`).
- `edge`: TRIG edge for the GPIO modes, `:falling`, `:rising` or `:both`.
- `threshold_mv`, `threshold_below`, `threshold_channel`: threshold trigger settings
  (`threshold_below = false` means "≥ threshold", `true` means "≤ threshold";
  `threshold_channel` is 1-based, AN1 = 1).
- `max_cycles`: the board stops by itself after this many rounds (0 = never).

Read-only status fields filled when the config is read back from the board:
`sampling` (acquisition running) and `cycle_count` (rounds sampled so far).
"""
Base.@kwdef struct DaqConfig
    range::Int = 10
    oversampling::Int = 1
    period::Int = 10
    period_unit::Symbol = :us
    trigger::Symbol = :period
    edge::Symbol = :falling
    threshold_mv::Int = 0
    threshold_below::Bool = false
    threshold_channel::Int = 1
    max_cycles::Int = 0
    sampling::Bool = false
    cycle_count::Int = 0
end

"""
    DaqConfig(raw::ADCConfigRaw)

Decode a firmware config.
"""
function DaqConfig(r::ADCConfigRaw)
    a, t = r.adc_options, r.trig_options
    os_bits = Int(a & 0x07)
    edge_bits = Int((t >> 2) & 0x03)
    return DaqConfig(;
        range = (a & 0x10) != 0 ? 10 : 5,
        oversampling = os_bits <= 6 ? 2^os_bits : 0,
        period = Int(r.period),
        period_unit = (a & 0x20) != 0 ? :ms : :us,
        trigger = TRIGGER_MODES[(t & 0x03)+1],
        edge = edge_bits <= 2 ? GPIO_EDGES[edge_bits+1] : :unknown,
        threshold_mv = Int(r.trig_mv),
        threshold_below = (t & 0x10) != 0,
        threshold_channel = Int(r.main_channel) + 1,
        max_cycles = Int(r.max_cycles),
        sampling = (t & 0x80) != 0,
        cycle_count = Int(r.cycle_count),
    )
end

function validate(c::DaqConfig)
    c.range in (5, 10) || throw(ArgumentError("range must be 5 or 10 (volts), got $(c.range)"))
    c.oversampling in OVERSAMPLING ||
        throw(ArgumentError("oversampling must be one of $(OVERSAMPLING), got $(c.oversampling)"))
    c.period_unit in (:us, :ms) || throw(ArgumentError("period_unit must be :us or :ms"))
    0 < c.period <= typemax(UInt16) || throw(ArgumentError("period must be in 1:65535, got $(c.period)"))
    c.trigger in TRIGGER_MODES || throw(ArgumentError("trigger must be one of $(TRIGGER_MODES)"))
    c.edge in GPIO_EDGES || throw(ArgumentError("edge must be one of $(GPIO_EDGES)"))
    0 <= c.threshold_mv <= typemax(UInt16) ||
        throw(ArgumentError("threshold_mv must be in 0:65535 (negative thresholds are not supported)"))
    1 <= c.threshold_channel <= 8 || throw(ArgumentError("threshold_channel must be in 1:8"))
    0 <= c.max_cycles <= typemax(UInt32) || throw(ArgumentError("max_cycles out of range"))
    if c.trigger != :gpio
        us = c.period_unit === :ms ? 1000 * c.period : c.period   # exact integer µs
        us >= 10 || throw(ArgumentError("sampling period must be ≥ 10 µs (100 kHz max), got $(us) µs"))
        us <= 1_000_000 || throw(ArgumentError("sampling period must be ≤ 1000 ms, got $(us) µs"))
        # AD7606 conversion time grows with oversampling: max rate 200 kHz / OS
        5 * c.oversampling <= us ||
            @warn "Sampling rate $(1e6/us) Hz exceeds the AD7606 limit of $(200e3/c.oversampling) Hz at oversampling $(c.oversampling)"
    end
    return c
end

"""
    ADCConfigRaw(c::DaqConfig, base::ADCConfigRaw = ADCConfigRaw())

Encode `c`, keeping the reserved fields of `base` (normally the config read from the board).
"""
function ADCConfigRaw(c::DaqConfig, base::ADCConfigRaw = ADCConfigRaw())
    validate(c)
    a = UInt8(trailing_zeros(c.oversampling)) |
        (c.range == 10 ? 0x10 : 0x00) |
        (c.period_unit === :ms ? 0x20 : 0x00)
    t = UInt8(findfirst(==(c.trigger), TRIGGER_MODES) - 1) |
        (UInt8(findfirst(==(c.edge), GPIO_EDGES) - 1) << 2) |
        (c.threshold_below ? 0x10 : 0x00)
    return ADCConfigRaw(a, t, base.reserved1, UInt8(c.threshold_channel - 1), base.unused,
                        base.reserved2, UInt16(c.period), UInt16(c.threshold_mv),
                        UInt32(0), UInt32(c.max_cycles))
end

"""
    period_seconds(c::DaqConfig) -> Float64

Sampling period in seconds.
"""
period_seconds(c::DaqConfig) = c.period * (c.period_unit === :ms ? 1e-3 : 1e-6)

"""
    samplerate(c::DaqConfig) -> Float64

Sampling rate in Hz implied by the period (meaningless for `trigger = :gpio`).
"""
samplerate(c::DaqConfig) = (c.period_unit === :ms ? 1e3 : 1e6) / c.period   # exact for integer periods

"""
    period_from_rate(rate) -> (period::Int, unit::Symbol)

Pick the integer period (in µs when possible, else ms) closest to `rate` Hz.
Warns when the rate cannot be represented exactly.
"""
function period_from_rate(rate::Real)
    rate > 0 || throw(ArgumentError("sample rate must be positive"))
    us = 1e6 / rate
    if round(us) <= typemax(UInt16)
        p, unit = max(1, round(Int, us)), :us
        actual = 1e6 / p
    else
        p, unit = max(1, round(Int, us / 1000)), :ms
        actual = 1e3 / p
    end
    isapprox(actual, rate; rtol = 1e-6) ||
        @warn "Requested $(rate) Hz is not exactly reachable; using $(actual) Hz ($(p) $(unit))"
    return p, unit
end

function Base.show(io::IO, ::MIME"text/plain", c::DaqConfig)
    println(io, "DaqConfig:")
    println(io, "  range            ±$(c.range) V")
    println(io, "  oversampling     $(c.oversampling)")
    println(io, "  trigger          $(c.trigger)", c.trigger in (:gpio, :gpio_period) ? " ($(c.edge) edge)" : "")
    if c.trigger != :gpio
        println(io, "  period           $(c.period) $(c.period_unit)  (", round(samplerate(c); sigdigits = 6), " Hz)")
    end
    if c.trigger === :threshold
        println(io, "  threshold        AN$(c.threshold_channel) ", c.threshold_below ? "≤ " : "≥ ", c.threshold_mv, " mV")
    end
    println(io, "  max_cycles       ", c.max_cycles == 0 ? "0 (continuous)" : c.max_cycles)
    print(io, "  status           ", c.sampling ? "sampling" : "idle", ", $(c.cycle_count) rounds")
end

# ---------------------------------------------------------------------------
# Data conversion

"""
    to_volts(raw, range) -> Float64 array

Convert raw AD7606 codes (16-bit two's complement) to volts for an input range of
`range` volts (5 or 10): `V = range * code / 32768`.
"""
to_volts(raw::Integer, range::Real) = range * Float64(raw % Int16) / 32768
to_volts(raw::AbstractArray{<:Integer}, range::Real) = to_volts.(raw, range)

const FRAME_BYTES = 16   # 8 channels × Int16
const NCHANNELS = 8

"""
    bytes_to_frames(bytes, nframes = length(bytes) ÷ 16) -> Matrix{Int16}

Decode the board's sample stream (AN1..AN8 as little-endian Int16, repeated) into an
`nframes × 8` matrix (rows = time, columns = channels).
"""
function bytes_to_frames(b::AbstractVector{UInt8}, n::Integer = length(b) ÷ FRAME_BYTES)
    n * FRAME_BYTES <= length(b) || throw(ArgumentError("not enough bytes for $n frames"))
    out = Matrix{Int16}(undef, n, NCHANNELS)
    o = firstindex(b) - 1
    @inbounds for i in 1:n, ch in 1:NCHANNELS
        k = o + (i - 1) * FRAME_BYTES + 2(ch - 1)
        out[i, ch] = reinterpret(Int16, UInt16(b[k+1]) | (UInt16(b[k+2]) << 8))
    end
    return out
end
