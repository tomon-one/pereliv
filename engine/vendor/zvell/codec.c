#include "zvell.h"

#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>

#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#endif

#if defined(__AVX2__) || (defined(__x86_64__) && defined(__BMI2__))
#include <immintrin.h>
#endif

#if defined(__x86_64__) && defined(__BMI2__)
#define ZVELL_X86_BMI2 1
#endif

#if defined(__SSE4_2__) && defined(__x86_64__)
#include <nmmintrin.h>
#elif defined(__ARM_FEATURE_CRC32) && defined(__aarch64__)
#include <arm_acle.h>
#endif

/* 0: memory only, 1: delays instead of local, 2: smallest payload,
   3: require the local filter to save over one byte per 128 frames. */
#ifndef ZVELL_LAGS
#define ZVELL_LAGS 2
#endif
_Static_assert(ZVELL_LAGS >= 0 && ZVELL_LAGS <= 3, "invalid delay selection");
#define MAGIC (ZVELL_LAGS ? "ZVLG" : "ZM39")

/* Encoder search only. Both variants use the same decoder. */
#ifndef ZVELL_FAST
#define ZVELL_FAST 0
#endif
enum {
    VERSION = ZVELL_FORMAT_VERSION, HEADER = 28, GROUP = 512, MAX_ORDER = 4, LPC = 32,
    SLICE = 128, ESCAPE = 23, RESIDUAL_BITS = 29,
    RICE = 32, SPLIT = 64, MAX_LOW = 23, UNARY_BITS = 56,
    GROUPS = (ZVELL_BLOCK + GROUP - 1) / GROUP, RADIUS = 4, TAPS = 2 * RADIUS + 1,
    /* Two channels, at most 29 bits per sample plus group and frame headers. */
    LEGACY_PACKET = 2 * (ZVELL_BLOCK * RESIDUAL_BITS / 8 + GROUPS + 3 + 2 * LPC) + 16,
    /* Byte alignment at each new boundary can add at most one byte. */
    MAX_PACKET = LEGACY_PACKET + 2 * (ZVELL_BLOCK / SLICE - GROUPS)
};

typedef struct {
    uint64_t frame;
    long offset;
} seek_point;

struct zvell_stream {
    FILE *file;
    zvell_info info;
    uint64_t position;
    long audio_start;
    seek_point *index;
    unsigned skip;
    unsigned version;
    int writing;
    int failed;
    unsigned allow_rc;
    /* Packet space when writing, one slice of scratch when reading. */
    uint8_t *packet;
    int32_t samples[][ZVELL_BLOCK];
};

static uint32_t get32(const uint8_t *p)
{
    return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static uint64_t get64(const uint8_t *p)
{
    return get32(p) | (uint64_t)get32(p + 4) << 32;
}

static void put32(uint8_t *p, uint32_t value)
{
    for (unsigned i = 0; i < 4; ++i)
        p[i] = (uint8_t)(value >> (8 * i));
}

static void put64(uint8_t *p, uint64_t value)
{
    put32(p, (uint32_t)value);
    put32(p + 4, (uint32_t)(value >> 32));
}

/* CRC-32C, including the frame offset so a reordered packet fails validation. */
static uint32_t crc(uint32_t state, const uint8_t *p, size_t size)
{
#if defined(__SSE4_2__) && defined(__x86_64__)
    for (; size >= 8; p += 8, size -= 8)
        state = (uint32_t)_mm_crc32_u64(state, get64(p));
#elif defined(__ARM_FEATURE_CRC32) && defined(__aarch64__)
    for (; size >= 32; p += 32, size -= 32) {
        state = __crc32cd(state, get64(p));
        state = __crc32cd(state, get64(p + 8));
        state = __crc32cd(state, get64(p + 16));
        state = __crc32cd(state, get64(p + 24));
    }
    for (; size >= 8; p += 8, size -= 8)
        state = __crc32cd(state, get64(p));
#endif
    static const uint32_t table[16] = {
        0x00000000, 0x105ec76f, 0x20bd8ede, 0x30e349b1,
        0x417b1dbc, 0x5125dad3, 0x61c69362, 0x7198540d,
        0x82f63b78, 0x92a8fc17, 0xa24bb5a6, 0xb21572c9,
        0xc38d26c4, 0xd3d3e1ab, 0xe330a81a, 0xf36e6f75
    };
    for (size_t i = 0; i < size; ++i) {
        state ^= p[i];
        state = (state >> 4) ^ table[state & 15];
        state = (state >> 4) ^ table[state & 15];
    }
    return state;
}

static int valid(const zvell_info *info)
{
    return info && info->channels == 2 && (info->bits == 16 || info->bits == 24)
        && info->rate > 0 && info->rate <= 1048575 && info->frames < (UINT64_C(1) << 36)
        && info->metadata_size <= ZVELL_MAX_METADATA;
}

void zvell_free(zvell_stream *s)
{
    if (s) {
        free(s->index);
        free((void *)s->info.metadata);
        free(s);
    }
}

static void make_header(uint8_t h[HEADER], const zvell_info *info, uint64_t frames)
{
    memcpy(h, MAGIC, 4);
    h[4] = VERSION;
    h[5] = (uint8_t)info->bits;
    h[6] = 2;
    h[7] = ZVELL_LAGS && !ZVELL_FAST; /* Compact LPC headers may occur. */
    put32(h + 8, info->rate);
    put64(h + 12, frames);
    put32(h + 20, info->metadata_size);
    put32(h + 24, ~crc(crc(UINT32_MAX, h, 24), info->metadata, info->metadata_size));
}

zvell_stream *zvell_encoder(FILE *output, const zvell_info *info)
{
    if (!output || !valid(info) || (info->metadata_size && !info->metadata))
        return NULL;
    size_t plane = ZVELL_BLOCK * sizeof(int32_t);
    _Static_assert(MAX_PACKET + 8 <= 2 * ZVELL_BLOCK * sizeof(int32_t), "two planes");
    zvell_stream *s = calloc(1, sizeof *s + 5 * plane);
    if (!s)
        return NULL;
    s->packet = (uint8_t *)(s->samples + 3);
    s->file = output;
    s->info = *info;
    s->writing = 1;
    s->info.metadata = NULL;
    /* With a known length the CRC can consume the caller's metadata now.
       Leave the magic blank until the stream has been written completely. */
    uint8_t header[HEADER] = {0};
    if (info->frames) {
        make_header(header, info, info->frames);
        memset(header, 0, 4);
    } else if (info->metadata_size) {
        uint8_t *metadata = malloc(info->metadata_size);
        if (!metadata)
            goto fail;
        s->info.metadata = memcpy(metadata, info->metadata, info->metadata_size);
    }
    if (fwrite(header, 1, HEADER, output) != HEADER || (info->metadata_size &&
        fwrite(info->metadata, 1, info->metadata_size, output) != info->metadata_size))
        goto fail;
    return s;
fail:
    zvell_free(s);
    return NULL;
}

int zvell_finish(zvell_stream *s)
{
    if (!s || !s->writing || s->failed)
        return 0;
    s->failed = 1;
    if (s->info.frames && s->info.frames != s->position)
        return 0;
    if (fseek(s->file, 0, SEEK_SET))
        return 0;
    if (s->info.frames)
        return fwrite(MAGIC, 1, 4, s->file) == 4 && fflush(s->file) == 0;
    uint8_t header[HEADER];
    make_header(header, &s->info, s->position);
    return fwrite(header, 1, HEADER, s->file) == HEADER && fflush(s->file) == 0;
}

static zvell_stream *open_decoder(FILE *input, zvell_info *info, int keep_metadata)
{
    uint8_t h[HEADER];
    if (!input || !info || fread(h, 1, HEADER, input) != HEADER ||
        memcmp(h, MAGIC, 4) || h[4] != VERSION || h[7] > (ZVELL_LAGS != 0))
        return NULL;
    zvell_info format = {get32(h + 8), h[5], h[6], get64(h + 12), NULL, get32(h + 20)};
    if (!valid(&format))
        return NULL;
    unsigned work_bytes = (h[4] < 5 ? GROUP : SLICE) * sizeof(int32_t);
    zvell_stream *s = calloc(1, sizeof *s + work_bytes);
    if (!s)
        return NULL;
    uint32_t checksum = crc(UINT32_MAX, h, 24);
    uint32_t remaining = format.metadata_size;
    s->packet = (uint8_t *)(s + 1);
    uint8_t *buffer = s->packet;
    if (keep_metadata && remaining) {
        buffer = malloc(remaining);
        if (!buffer)
            goto fail;
        s->info.metadata = buffer;
    }
    while (remaining) {
        size_t size = remaining;
        if (!keep_metadata && size > work_bytes)
            size = work_bytes;
        if (fread(buffer, 1, size, input) != size)
            goto fail;
        checksum = crc(checksum, buffer, size);
        remaining -= (uint32_t)size;
    }
    if (~checksum != get32(h + 24))
        goto fail;
    s->audio_start = ftell(input);
    format.metadata = s->info.metadata;
    if (!keep_metadata)
        format.metadata_size = 0;
    s->version = h[4];
    s->allow_rc = h[7];
    s->file = input;
    s->info = format;
    *info = format;
    return s;
fail:
    zvell_free(s);
    return NULL;
}

zvell_stream *zvell_decoder(FILE *input, zvell_info *info)
{
    return open_decoder(input, info, 1);
}

zvell_stream *zvell_decoder_audio(FILE *input, zvell_info *info)
{
    return open_decoder(input, info, 0);
}

void zvell_release_metadata(zvell_stream *s)
{
    if (s && !s->writing) {
        free((void *)s->info.metadata);
        s->info.metadata = NULL;
        s->info.metadata_size = 0;
    }
}

static unsigned width(uint32_t v)
{
#if defined(__GNUC__) || defined(__clang__)
    return v ? 32u - (unsigned)__builtin_clz(v) : 0;
#else
    unsigned n = 0;
    for (; v; v >>= 1)
        ++n;
    return n;
#endif
}

static unsigned zeros(uint32_t v)
{
#if defined(__GNUC__) || defined(__clang__)
    return (unsigned)__builtin_ctz(v);
#else
    return width((v & (0u - v)) - 1);
#endif
}

static uint32_t fold(int32_t value)
{
    return ((uint32_t)value << 1) ^ (uint32_t)-(value < 0);
}

static int32_t unfold(uint32_t value)
{
    return (int32_t)(value >> 1) ^ -(int32_t)(value & 1);
}

/* Zero history at every block boundary. With 24-bit input, side uses 25 bits
   and fourth differences fit in 29 bits, including the sign. */
static void difference(int32_t *data, unsigned n)
{
    for (unsigned i = n - 1; i; --i)
        data[i] -= data[i - 1];
}

typedef struct {
    unsigned order;
    unsigned cost;
    unsigned shift;
    unsigned warmup;
    unsigned precision;
    double error;
    unsigned compact; /* Byte count, zero for direct coefficients. */
    uint8_t rc[LPC + 4];
    uint16_t bytes[GROUPS]; /* Excludes a separately coded warmup. */
    uint8_t code[GROUPS + 1]; /* Last slot is the optional LPC warmup. */
    int32_t coefficients[LPC];
} plan;

/* Eight uniform steps per halving of 1-|k|. Q19 represents every
   reflection on the grid exactly, even the last step below unity. */
static unsigned reflection_code(double k)
{
    double gap = 1 - fabs(k);
    unsigned base = 0;
    while (gap < 0.5 && base < 120) {
        gap *= 2;
        base += 8;
    }
    unsigned q = base + (unsigned)((1 - gap) * 16 + 0.5);
    int mag = q < 128 ? (int)q : 127;
    return fold(k < 0 ? -mag : mag);
}

static unsigned rc_low(unsigned i)
{
    /* Later reflections usually need fewer low bits. */
    return i ? 6 - width(i) : 7;
}

/* Step up one order at a time. Both sides use this integer recurrence,
   with an independent history for each packet. */
static int expand_rc(plan *p, const uint8_t *src, unsigned bytes)
{
    int32_t history[2][LPC];
    unsigned pos = 0;
    for (unsigned i = 0; i < p->order; ++i) {
        if (pos >= 8 * bytes)
            return 0;
        unsigned k = rc_low(i);
        uint32_t word = get32(src + pos / 8) >> (pos & 7);
        if (!word)
            return 0;
        unsigned q = zeros(word);
        pos += q + 1 + k;
        if (q + 1 + k > 25 || pos > 8 * bytes)
            return 0;
        unsigned code = (q << k) | ((word >> (q + 1)) & ((1u << k) - 1));
        if (code > 254)
            return 0;
        int mag = (int)((code + 1) >> 1);
        int32_t rc = (1 << 19) - ((16 - (mag & 7)) << (15 - (mag >> 3)));
        if (code & 1)
            rc = -rc;
        const int32_t *previous = history[1 - i % 2];
        int32_t *filter = history[i % 2];
        /* Limiting each row to 31 signed bits leaves one bit for subtraction. */
        uint32_t range = 0;
        for (unsigned j = 0; j < i; ++j) {
            int32_t change = (int32_t)(((int64_t)rc * previous[i - 1 - j] + (1 << 18)) >> 19);
            filter[j] = previous[j] - change;
            range |= (uint32_t)filter[j] + (1u << 30);
        }
        if (range >> 31)
            return 0;
        filter[i] = rc;
    }
    if ((pos + 7) / 8 != bytes || ((pos & 7) && (src[pos / 8] >> (pos & 7))))
        return 0;
    unsigned shift = 19 - p->shift;
    const int32_t *filter = history[(p->order - 1) % 2];
    int64_t carry = 0;
    for (unsigned i = 0; i < p->order; ++i) {
        int64_t value = filter[i] + carry;
        int64_t tap = (value + (1 << (shift - 1))) >> shift;
        if (tap < -32768 || tap > 32767)
            return 0;
        p->coefficients[p->order - 1 - i] = (int32_t)tap;
        carry = value - tap * (1 << shift);
    }
    return 1;
}

static int compact_rc(plan *p, const uint8_t *codes)
{
    unsigned pos = 0;
    memset(p->rc, 0, sizeof p->rc);
    for (unsigned i = 0; i < p->order; ++i) {
        unsigned k = rc_low(i);
        unsigned q = codes[i] >> k;
        unsigned length = q + 1 + k;
        if (length > 25 || pos + length > LPC * 8)
            return 0;
        uint32_t word = 1 + 2 * (codes[i] & ((1u << k) - 1));
        uint8_t *dst = p->rc + pos / 8;
        put32(dst, *dst | (word << (q + (pos & 7))));
        pos += length;
    }
    unsigned bytes = (pos + 7) / 8;
    if (bytes >= 2 * p->order || !expand_rc(p, p->rc, bytes))
        return 0;
    p->compact = bytes;
    return 1;
}

/* Carrying quantization error between taps makes the first difference
   a useful scale. Spend more bits when prediction leaves little error. */
static int quantize(const double *filter, const uint8_t *codes, plan *p,
                    double change, double error)
{
    p->shift = 0;
    while (p->shift < 15 && change * 2048 > error * (1u << (2 * p->shift)))
        ++p->shift;
    for (unsigned i = 0; i < p->order; ++i) {
        double magnitude = filter[i] < 0 ? -filter[i] : filter[i];
        while (p->shift && magnitude * (1u << p->shift) > 32766)
            --p->shift;
    }
    p->compact = 0;
    if (ZVELL_LAGS && !ZVELL_FAST && compact_rc(p, codes))
        return 1;
    uint32_t mask = 0;
    double carry = 0;
    for (unsigned i = 0; i < p->order; ++i) {
        double scaled = filter[i] * (1u << p->shift) + carry;
        if (!(scaled >= -32768 && scaled <= 32767))
            return 0;
        int32_t quantized = (int32_t)(scaled + (scaled < 0 ? -0.5 : 0.5));
        p->coefficients[p->order - 1 - i] = quantized;
        mask |= fold(quantized);
        carry = scaled - quantized;
    }
    p->precision = width(mask);
    if (p->precision < 9)
        p->precision = 9;
    return 1;
}

/* Use third differences to estimate local prediction difficulty. A loud
   attack should not determine the filter for the whole block. Only the
   fit is weighted; prediction still uses the original integer samples. */
static void fit_lpc(const int32_t *data, unsigned n, plan *plans, unsigned order)
{
    enum { CHUNK = 64, TAPER = 256 };
#if defined(__aarch64__) && defined(__ARM_NEON)
    /* Squared offsets are exact multiples of 1/4096. Mirror for 1-t. */
    _Static_assert(CHUNK == 64, "LPC weight table");
    static const double square[CHUNK + 1] = {
#define SQ(i) ((double)(i) * (i) / (CHUNK * CHUNK))
#define ROW(i) SQ(i), SQ(i+1), SQ(i+2), SQ(i+3), SQ(i+4), SQ(i+5), SQ(i+6), SQ(i+7)
        ROW(0), ROW(8), ROW(16), ROW(24), ROW(32), ROW(40), ROW(48), ROW(56), SQ(64)
#undef ROW
#undef SQ
    };
#endif
    double weight[ZVELL_BLOCK / CHUNK + 2];
    unsigned chunks = (n + CHUNK - 1) / CHUNK;
    double total = 0;
    for (unsigned j = 0; j < chunks; ++j) {
        unsigned start = j * CHUNK;
        unsigned end = start + CHUNK < n ? start + CHUNK : n;
        /* Even for 25-bit side samples the sum stays below 2^60. */
        int64_t energy = 0;
        for (unsigned i = start ? start : 3; i < end; ++i) {
            int64_t diff = data[i] - 3 * data[i - 1] + 3 * data[i - 2] - data[i - 3];
            energy += diff * diff;
        }
        weight[j + 1] = (double)energy;
        total += (double)energy;
    }
    /* Limit the gain of quiet chunks to 32 times that of an average one. */
    double floor_energy = total / (chunks * 1024.0) + 1;
    for (unsigned j = 1; j <= chunks; ++j)
        weight[j] = 1 / sqrt(weight[j] + floor_energy);
    weight[0] = weight[1];
    weight[chunks + 1] = weight[chunks];

    /* Accumulate in increasing address order for vector loads. */
    double window[LPC + CHUNK] = {0}, reversed[LPC + 1] = {0};
    for (unsigned start = 0; start < n; start += CHUNK) {
        unsigned count = n - start < CHUNK ? n - start : CHUNK;
        if (start)
            memcpy(window, window + CHUNK, LPC * sizeof *window);
        /* Quadratic interpolation keeps the slope continuous at each join. */
        unsigned j = start / CHUNK + 1;
        double before = weight[j - 1] - weight[j];
        double after = weight[j + 1] - weight[j];
        for (unsigned i = 0; i < count; ++i) {
#if defined(__aarch64__) && defined(__ARM_NEON)
            double scale = weight[j] + 0.5 * (square[CHUNK - i] * before + square[i] * after);
#else
            double t = (double)i / CHUNK;
            double scale = weight[j] + 0.5 * ((1 - t) * (1 - t) * before + t * t * after);
#endif
            window[LPC + i] = data[start + i] * scale;
        }
        if (start < TAPER || start + count + TAPER > n) {
            for (unsigned i = 0; i < count; ++i) {
                unsigned pos = start + i;
                unsigned edge = pos < n - 1 - pos ? pos : n - 1 - pos;
                double x = edge < TAPER ? (double)edge / TAPER : 1.0;
                window[LPC + i] = window[LPC + i] * x * x * (3 - 2 * x);
            }
        }
#if defined(__aarch64__) && defined(__ARM_NEON)
        /* Group four samples to reuse overlapping loads across delay pairs.
           Keep the addition order within each correlation unchanged. */
        float64x2_t sums[LPC / 2];
        for (unsigned j = 0; j < order / 2; ++j)
            sums[j] = vld1q_f64(reversed + 2 * j);
        unsigned i = LPC;
        for (; i + 4 <= LPC + count; i += 4) {
            for (unsigned k = 0; k < 4; ++k)
                reversed[order] += window[i + k] * window[i + k];
            for (unsigned j = 0; j < order / 2; ++j) {
                sums[j] += vld1q_f64(window + i - order + 2 * j) * window[i];
                sums[j] += vld1q_f64(window + i - order + 2 * j + 1) * window[i + 1];
                sums[j] += vld1q_f64(window + i - order + 2 * j + 2) * window[i + 2];
                sums[j] += vld1q_f64(window + i - order + 2 * j + 3) * window[i + 3];
            }
        }
        for (; i < LPC + count; ++i) {
            reversed[order] += window[i] * window[i];
            for (unsigned j = 0; j < order / 2; ++j) {
                float64x2_t x = vld1q_f64(window + i - order + 2 * j);
                sums[j] += x * window[i];
            }
        }
        for (unsigned j = 0; j < order / 2; ++j)
            vst1q_f64(reversed + 2 * j, sums[j]);
#else
        for (unsigned i = LPC; i < LPC + count; ++i)
            for (unsigned lag = 0; lag <= order; ++lag)
                reversed[lag] += window[i] * window[i - order + lag];
#endif
    }

    double correlation[LPC + 1];
    for (unsigned lag = 0; lag <= order; ++lag)
        correlation[lag] = reversed[order - lag];
    uint8_t codes[LPC];
    double filter[LPC] = {0};
    double error = correlation[0];
    for (unsigned i = 0; i < order; ++i) {
        if (error <= 0)
            return;
        double residual = correlation[i + 1];
        for (unsigned j = 0; j < i; ++j)
            residual -= filter[j] * correlation[i - j];
        double k = residual / error;
        if (!(k > -1 && k < 1))
            return;
        double previous[LPC];
        memcpy(previous, filter, sizeof previous);
        for (unsigned j = 0; j < i; ++j)
            filter[j] -= k * previous[i - 1 - j];
        codes[i] = (uint8_t)reflection_code(k);
        filter[i] = k;
        error *= 1 - k * k;
        if ((i + 1) % 8 == 0) {
            plan *p = &plans[i / 8];
            p->order = i + 1;
            p->error = error;
            if (!quantize(filter, codes, p, correlation[0] - correlation[1], error))
                p->order = 0;
        }
    }
}

#if defined(__GNUC__) || defined(__clang__)
#define INLINE static inline __attribute__((always_inline))
#else
#define INLINE static inline
#endif

/* The side channel needs one extra bit. Reduce after prediction so only
   the low (bits + 1 + shift) bits of the accumulator matter. */
static int32_t wrap(uint32_t value, unsigned bits)
{
    uint32_t sign = 1u << bits;
    return (int32_t)((value + sign) & (2 * sign - 1)) - (int32_t)sign;
}

INLINE int64_t dot(const int32_t *history, const int32_t *coefficients,
                   unsigned order, int32_t last)
{
#if defined(__aarch64__) && defined(__ARM_NEON)
    int64x2_t low = vdupq_n_s64(0), high = vdupq_n_s64(0);
    for (unsigned j = 0; j < order - 4; j += 4) {
        int32x4_t x = vld1q_s32(history + j);
        int32x4_t c = vld1q_s32(coefficients + j);
        low = vmlal_s32(low, vget_low_s32(x), vget_low_s32(c));
        high = vmlal_high_s32(high, x, c);
    }
    int64_t sum = vaddvq_s64(vaddq_s64(low, high));
    for (unsigned j = order - 4; j < order - 1; ++j)
        sum += (int64_t)history[j] * coefficients[j];
#else
    int64_t sum = 0;
    for (unsigned j = 0; j < order - 1; ++j)
        sum += (int64_t)history[j] * coefficients[j];
#endif
    return sum + (int64_t)last * coefficients[order - 1];
}

INLINE void subtract_filter(int32_t *restrict delta, const int32_t *data, unsigned order,
                            unsigned n, const plan *p, unsigned bits)
{
    unsigned rounding = (1u << p->shift) / 2;
    memcpy(delta, data, order * sizeof *delta);
    difference(delta, order);
    if (bits + 1 + p->shift <= 32) {
#if defined(__AVX2__)
        /* Reuse each tap across eight AVX2 vectors. For a short tail,
           repeat the last full batch. Input and output never overlap. */
        enum { BATCH = 64 };
        _Static_assert(GROUP >= LPC + BATCH, "one full batch after LPC warmup");
        for (unsigned i = order; i < n; i += BATCH) {
            if (n - i < BATCH)
                i = n - BATCH;
            uint32_t sums[BATCH] = {0};
            for (unsigned j = 0; j < order; ++j) {
                uint32_t c = (uint32_t)p->coefficients[j];
                for (unsigned k = 0; k < BATCH; ++k)
                    sums[k] += (uint32_t)data[i - order + j + k] * c;
            }
            for (unsigned k = 0; k < BATCH; ++k) {
                uint32_t prediction = (sums[k] + rounding) >> p->shift;
                delta[i + k] = wrap((uint32_t)data[i + k] - prediction, bits);
            }
        }
#else
#if defined(__clang__) && defined(__aarch64__)
#pragma clang loop vectorize_width(4) interleave_count(4)
#endif
        for (unsigned i = order; i < n; ++i) {
            uint32_t sum = rounding;
            for (unsigned j = 0; j < order; ++j)
                sum += (uint32_t)data[i - order + j] * (uint32_t)p->coefficients[j];
            delta[i] = wrap((uint32_t)data[i] - (sum >> p->shift), bits);
        }
#endif
        return;
    }
    unsigned i = order;
#if defined(__AVX2__)
    /* Eight adjacent predictions share each tap. VPMULDQ widens even
       lanes only, so accumulate odd samples separately until the shift. */
    const __m256i count = _mm256_set1_epi64x(p->shift);
    const __m256i mask = _mm256_set1_epi32((2u << bits) - 1);
    const __m256i sign = _mm256_set1_epi32(1u << bits);
    for (; i + 8 <= n; i += 8) {
        __m256i even = _mm256_set1_epi64x(rounding), odd = even;
        for (unsigned j = 0; j < order; ++j) {
            __m256i c = _mm256_set1_epi32(p->coefficients[j]);
            __m256i x = _mm256_loadu_si256((const __m256i *)(data + i - order + j));
            even = _mm256_add_epi64(even, _mm256_mul_epi32(x, c));
            odd = _mm256_add_epi64(odd, _mm256_mul_epi32(_mm256_srli_epi64(x, 32), c));
        }
        __m256i lo = _mm256_srlv_epi64(even, count);
        __m256i hi = _mm256_slli_epi64(_mm256_srlv_epi64(odd, count), 32);
        __m256i sample = _mm256_loadu_si256((const __m256i *)(data + i));
        __m256i r = _mm256_sub_epi32(sample, _mm256_blend_epi32(lo, hi, 0xaa));
        r = _mm256_and_si256(_mm256_add_epi32(r, sign), mask);
        _mm256_storeu_si256((__m256i *)(delta + i), _mm256_sub_epi32(r, sign));
    }
#endif
#if defined(__clang__) && defined(__aarch64__)
    /* Keep independent 64-bit predictions in flight for 24-bit input. */
#pragma clang loop vectorize_width(2) interleave_count(4)
#endif
    for (; i < n; ++i) {
        int64_t sum = 0;
        for (unsigned j = 0; j < order; ++j)
            sum += (int64_t)data[i - order + j] * p->coefficients[j];
        uint32_t prediction = (uint32_t)((uint64_t)(sum + rounding) >> p->shift);
        delta[i] = wrap((uint32_t)data[i] - prediction, bits);
    }
}

#if defined(__aarch64__) && defined(__ARM_NEON)
/* Most 16-bit side channels also fit signed halfwords. Pack the history
   into the idle scratch plane only for prediction, keeping 17-bit errors. */
static int subtract_narrow(int32_t *restrict out, const int32_t *data, unsigned n,
                           const plan *p, unsigned char *restrict scratch)
{
    enum { BATCH = 32 };
    _Static_assert(GROUP >= LPC + BATCH, "one full batch after LPC warmup");
    uint32_t range = 0;
    for (unsigned i = 0; i < n; ++i) {
        range |= (uint32_t)data[i] + 32768;
        int16_t sample = (int16_t)data[i];
        memcpy(scratch + 2 * i, &sample, sizeof sample);
    }
    if (range > 65535)
        return 0;
    unsigned order = p->order;
    memcpy(out, data, order * sizeof *out);
    difference(out, order);
    int32x4_t shift = vdupq_n_s32(-(int)p->shift);
    for (unsigned i = order; i < n; i += BATCH) {
        if (n - i < BATCH)
            i = n - BATCH;
        int32x4_t sums[BATCH / 4] = {0};
        for (unsigned j = 0; j < order; ++j) {
            int16_t c = (int16_t)p->coefficients[j];
            for (unsigned k = 0; k < BATCH / 4; k += 2) {
                int16x8_t x;
                memcpy(&x, scratch + 2 * (i - order + j + 4 * k), sizeof x);
                sums[k] = vmlal_n_s16(sums[k], vget_low_s16(x), c);
                sums[k + 1] = vmlal_high_n_s16(sums[k + 1], x, c);
            }
        }
        /* Rounding and the final wrap need at most 17 + 15 low bits. */
        for (unsigned k = 0; k < BATCH / 4; ++k) {
            int32x4_t x = vld1q_s32(data + i + 4 * k);
            int32x4_t d = vsubq_s32(x, vrshlq_s32(sums[k], shift));
            vst1q_s32(out + i + 4 * k, vshrq_n_s32(vshlq_n_s32(d, 15), 15));
        }
    }
    return 1;
}
#endif

/* Constant tap counts let the compiler unroll the hot loops on both targets. */
static void subtract_lpc(int32_t *delta, const int32_t *data, unsigned n,
                         const plan *p, unsigned bits)
{
    switch (p->order) {
    case 8: subtract_filter(delta, data, 8, n, p, bits); break;
    case 16: subtract_filter(delta, data, 16, n, p, bits); break;
    case 24: subtract_filter(delta, data, 24, n, p, bits); break;
    case 32: subtract_filter(delta, data, 32, n, p, bits); break;
    }
}

/* LPC sign extension requires an arithmetic right shift. */
_Static_assert((-2 >> 1) == -1, "arithmetic right shift required");

#if defined(__aarch64__) && defined(__ARM_NEON)
/* Each history sample contributes to four predictions. Pack the four
   shifted coefficient rows once. Each history vector holds two batches. */
INLINE unsigned restore_narrow(int32_t *restrict data, unsigned n, const int32_t *restrict c,
                               unsigned order, unsigned shift)
{
    uint32_t range = 0;
    for (unsigned j = 0; j < order; ++j)
        range |= ((uint32_t)data[j] + 32768) | ((uint32_t)c[j] + 32768);
    if (range >> 16)
        return order;

    int16x8_t pair[LPC / 2];
    int16x8_t history[LPC / 8];
    int16x4_t prev = vdup_n_s16(0);
#if defined(__clang__)
#pragma clang loop unroll(full)
#endif
    for (unsigned k = 0; k < order; k += 4) {
        if (!(k % 8))
            history[k / 8] = vmovn_high_s32(vmovn_s32(vld1q_s32(data + k)),
                                             vld1q_s32(data + k + 4));
        int16x4_t v = vrev64_s16(vmovn_s32(vld1q_s32(c + k)));
        pair[k / 2] = vcombine_s16(vext_s16(v, prev, 3), vext_s16(v, prev, 2));
        pair[k / 2 + 1] = vcombine_s16(vext_s16(v, prev, 1), v);
#if defined(__clang__) && defined(__GNUC__)
        /* Keep both halves together. Otherwise Clang 19 spills split
           coefficients to the stack in the 32-tap inner loop. */
        __asm__("" : "+w"(pair[k / 2]), "+w"(pair[k / 2 + 1]));
#endif
        prev = v;
    }

    /* All sums wrap at 32 bits. Align the 17-bit result before the
       arithmetic shift, exactly as in the general reconstruction. */
    unsigned lift = 15 - shift;
    uint32_t lag1 = (uint32_t)c[order - 1] << lift;
    uint32_t lag2 = (uint32_t)c[order - 2] << lift;
    uint32_t lag3 = (uint32_t)c[order - 3] << lift;
    unsigned i = order;
    while (i + 4 <= n) {
        int32x4_t a = vdupq_n_s32((1u << shift) / 2), b = vdupq_n_s32(0), d = b, e = b;
#if defined(__clang__)
#pragma clang loop unroll(full)
#endif
        for (unsigned k = 0; k < order; k += 4) {
            int16x4_t x = k % 8 ? vget_high_s16(history[k / 8]) : vget_low_s16(history[k / 8]);
            a = vmlal_lane_s16(a, vget_low_s16(pair[k / 2]), x, 0);
            b = vmlal_high_lane_s16(b, pair[k / 2], x, 1);
            d = vmlal_lane_s16(d, vget_low_s16(pair[k / 2 + 1]), x, 2);
            e = vmlal_high_lane_s16(e, pair[k / 2 + 1], x, 3);
        }
        int32x4_t sum = vaddq_s32(vaddq_s32(a, b), vaddq_s32(d, e));
        uint32x4_t s = vshlq_u32(vreinterpretq_u32_s32(sum), vdupq_n_s32((int)lift));
        s = vaddq_u32(s, vshlq_n_u32(vreinterpretq_u32_s32(vld1q_s32(data + i)), 15));

        /* Feedback within the batch needs the full 17-bit side channel. */
        uint32_t x0 = (int32_t)vgetq_lane_u32(s, 0) >> 15;
        uint32_t x1 = (int32_t)(vgetq_lane_u32(s, 1) + lag1 * x0) >> 15;
        uint32_t x2 = (int32_t)(vgetq_lane_u32(s, 2) + lag2 * x0 + lag1 * x1) >> 15;
        uint32_t x3 = (int32_t)(vgetq_lane_u32(s, 3) + lag3 * x0 + lag2 * x1 + lag1 * x2) >> 15;
        int32x4_t result = vreinterpretq_s32_u32((uint32x4_t){x0, x1, x2, x3});
        vst1q_s32(data + i, result);
#if defined(__clang__)
#pragma clang loop unroll(full)
#endif
        for (unsigned j = 0; j + 1 < order / 8; ++j)
            history[j] = vextq_s16(history[j], history[j + 1], 4);
        history[order / 8 - 1] = vmovn_high_s32(vget_high_s16(history[order / 8 - 1]),
                                               result);
        i += 4;
        /* Resume at the next group with wide history if any value overflowed int16. */
        if (((x0 + 32768) | (x1 + 32768) | (x2 + 32768) | (x3 + 32768)) >> 16)
            break;
    }
    return i;
}
#endif


/* Four adjacent predictions share a known history. Compute their older
   terms in parallel, then feed back the newest four samples in order. */
INLINE void restore_lpc(int32_t *restrict data, unsigned n, const int32_t *restrict coefficients,
                        unsigned order, unsigned shift, unsigned bits)
{
    unsigned rounding = (1u << shift) / 2;
    int32_t last = data[order - 1];
    unsigned i = order;
#if defined(__aarch64__) && defined(__ARM_NEON)
    if (bits == 16 && shift <= 15) {
        i = restore_narrow(data, n, coefficients, order, shift);
        if (i == n)
            return;
        last = data[i - 1];
    }
#endif
    /* Only bits + 1 low bits survive the wrap after shifting. */
    if (bits + 1 + shift <= 32) {
        /* Align the output sign with bit 31 before the recurrence. The
           scaled product, rounding and residual add modulo 2^32. */
        unsigned sign = 31 - bits;
        unsigned lift = sign - shift;
        uint32_t bias = rounding << lift;
        uint32_t scaled[LPC];
        for (unsigned j = 0; j < order; ++j)
            scaled[j] = (uint32_t)coefficients[j] << lift;
        for (; i + 4 <= n; i += 4) {
#if defined(__aarch64__) && defined(__ARM_NEON)
            /* Form four overlapping histories in registers. Two independent
               accumulators keep the multiply-add chains short. */
            uint32x4_t acc = vdupq_n_u32(bias), other = vdupq_n_u32(0);
            for (unsigned k = 0; k < order - 4; k += 4) {
                const int32_t *x = data + i - order + k;
                uint32x4_t a = vreinterpretq_u32_s32(vld1q_s32(x));
                uint32x4_t b = vreinterpretq_u32_s32(vld1q_s32(x + 4));
                acc = vmlaq_n_u32(acc, a, scaled[k]);
                other = vmlaq_n_u32(other, vextq_u32(a, b, 1), scaled[k + 1]);
                acc = vmlaq_n_u32(acc, vextq_u32(a, b, 2), scaled[k + 2]);
                other = vmlaq_n_u32(other, vextq_u32(a, b, 3), scaled[k + 3]);
            }
            uint32_t sums[4];
            uint32x4_t residual = vreinterpretq_u32_s32(vld1q_s32(data + i));
            acc = vaddq_u32(acc, vshlq_u32(residual, vdupq_n_s32((int)sign)));
            vst1q_u32(sums, vaddq_u32(acc, other));
#else
            uint32_t sums[4];
            for (unsigned j = 0; j < 4; ++j)
                sums[j] = bias + ((uint32_t)data[i + j] << sign);
            for (unsigned k = 0; k < order - 4; ++k)
                for (unsigned j = 0; j < 4; ++j)
                    sums[j] += (uint32_t)data[i + j - order + k] * scaled[k];
#endif
            /* Finish terms from before this batch, leaving lag 1 for
               the running sample. Distribute new terms as they arrive. */
            for (unsigned j = 0; j < 4; ++j) {
                for (unsigned k = 4; k > j && k > 1; --k)
                    sums[j] += (uint32_t)data[i + j - k] * scaled[order - k];
            }
            for (unsigned j = 0; j < 4; ++j) {
                uint32_t sum = sums[j] + (uint32_t)last * scaled[order - 1];
                last = (int32_t)sum >> sign;
                data[i + j] = last;
                for (unsigned k = j + 2; k < 4; ++k)
                    sums[k] += (uint32_t)last * scaled[order - (k - j)];
            }
        }
    } else {
        for (; i + 4 <= n; i += 4) {
#if defined(__aarch64__) && defined(__ARM_NEON)
            int64x2_t low = vdupq_n_s64(rounding), high = low;
#if defined(__clang__)
#pragma clang loop unroll(full)
#endif
            for (unsigned j = 0; j < order - 4; ++j) {
                int32x4_t v = vld1q_s32(data + i - order + j);
                low = vmlal_n_s32(low, vget_low_s32(v), coefficients[j]);
                high = vmlal_high_n_s32(high, v, coefficients[j]);
            }
            int64_t sums[4];
            vst1q_s64(sums, low);
            vst1q_s64(sums + 2, high);
#else
            int64_t sums[4] = {rounding, rounding, rounding, rounding};
            for (unsigned k = 0; k < order - 4; ++k)
                for (unsigned j = 0; j < 4; ++j)
                    sums[j] += (int64_t)data[i + j - order + k] * coefficients[k];
#endif
            for (unsigned j = 0; j < 4; ++j) {
                /* Only 24-bit streams with shift >= 8 need this path.
                   Move the 25-bit result to the signed high end of a word. */
                int64_t sum = sums[j] + (int64_t)data[i + j] * (1u << shift);
                for (unsigned k = 4; k > 1; --k)
                    sum += (int64_t)data[i + j - k] * coefficients[order - k];
                sum += (int64_t)last * coefficients[order - 1];
                last = (int32_t)((uint64_t)sum >> (shift - 7)) >> 7;
                data[i + j] = last;
            }
        }
    }
    for (; i < n; ++i) {
        int64_t sum = dot(data + i - order, coefficients, order, last);
        uint32_t prediction = (uint32_t)((uint64_t)(sum + rounding) >> shift);
        last = wrap((uint32_t)data[i] + prediction, bits);
        data[i] = last;
    }
}

static void restore_v1(int32_t *data, unsigned n, const int32_t *coefficients, unsigned shift)
{
    const int64_t bias = INT64_C(1) << 50;
    for (unsigned i = 24; i < n; ++i) {
        int64_t sum = dot(data + i - 24, coefficients, 24, data[i - 1]);
        int64_t value = ((sum + bias + ((INT64_C(1) << shift) / 2)) >> shift) - (bias >> shift);
        if (value < -16777216)
            value = -16777216;
        if (value > 16777215)
            value = 16777215;
        data[i] += (int32_t)value;
    }
}

/* Split groups store fixed-width remainders first, then unary quotients.
   Up to 56 bits fit even in an unaligned 64-bit load. With MAX_LOW bits
   even a quotient of 55 fits in RESIDUAL_BITS after reconstruction. */
/* Keep folded residuals in a spare plane for the quotient passes. */
static unsigned group_cost(const int32_t *data, unsigned n, uint8_t *code,
                           uint32_t *restrict symbols)
{
    uint64_t sum = 0;
    uint32_t mask = 0;
    for (unsigned i = 0; i < n; ++i) {
        uint32_t u = fold(data[i]);
        symbols[i] = u;
        mask |= u;
        sum += u;
    }
    unsigned bits = width(mask);
    unsigned best = n * bits;
    *code = (uint8_t)bits;
    if (!bits)
        return 0;

    /* Try the Rice parameters around the mean. Very large outliers use a
       bounded escape, keeping every code within a single 64-bit window. */
    unsigned center = width((uint32_t)(sum / n));
    unsigned first = center > 2 ? center - 2 : 0;
    unsigned quotients[3] = {0};
    int all_split = center <= MAX_LOW && (mask >> first) < UNARY_BITS;
    if (all_split) {
        /* All three candidates use ordinary unary quotients. */
        for (unsigned i = 0; i < n; ++i) {
            unsigned q = symbols[i] >> first;
            quotients[0] += q;
            quotients[1] += q >> 1;
            quotients[2] += q >> 2;
        }
    }
    for (unsigned k = first; k <= center && k < bits; ++k) {
        unsigned split = k <= MAX_LOW && (mask >> k) < UNARY_BITS;
        unsigned cost = 0;
        if (all_split) {
            cost = n * (k + 1) + quotients[k - first];
        } else {
            for (unsigned i = 0; i < n; ++i) {
                unsigned q = symbols[i] >> k;
                cost += (split || q < ESCAPE) ? q + 1 + k : ESCAPE + RESIDUAL_BITS;
            }
        }
        if (cost < best) {
            best = cost;
            *code = (uint8_t)((split ? SPLIT : RICE) + k);
        }
    }
    return (best + 7) / 8;
}

static void score(plan *trial, const int32_t *delta, unsigned n, plan *best, int32_t *scratch)
{
    uint32_t *symbols = (uint32_t *)scratch;
    for (unsigned i = 0; i < n; i += GROUP) {
        unsigned count = n - i < GROUP ? n - i : GROUP;
        unsigned bytes = group_cost(delta + i, count, &trial->code[i / GROUP], symbols);
        trial->bytes[i / GROUP] = (uint16_t)bytes;
        if (!i && trial->order > MAX_ORDER) {
            /* The first differences before LPC starts can be much larger. */
            unsigned warmup = trial->order;
            uint8_t code;
            unsigned tail = group_cost(delta + warmup, count - warmup, &code, symbols);
            unsigned separate = 1 + group_cost(delta, warmup, &trial->code[GROUPS], symbols) + tail;
            if (separate < bytes) {
                trial->bytes[0] = (uint16_t)tail;
                trial->warmup = warmup;
                trial->code[0] = code;
                bytes = separate;
            }
        }
        trial->cost += bytes;
        if (trial->cost >= best->cost)
            return;
    }
    *best = *trial;
}

static unsigned filter_cost(const plan *p)
{
    /* Prefer shorter filters when the saving is under half a byte per tap. */
    return 1 + (p->compact ? p->compact : p->precision * p->order / 8) + p->order / 2;
}

static plan choose_plan(const int32_t *samples, int32_t *residual, int32_t *delta,
                        unsigned n, unsigned bits)
{
    plan best = {.cost = UINT_MAX};
    if (n >= GROUP) {
        /* Rank orders by estimated residual variance, penalizing the header.
           12 approximates 16 ln(2) for the first-order rate correction. */
        plan filters[LPC / 8] = {0};
        /* Limit the 24-bit fit to a centered window. Prediction and
           scoring still cover the entire block, including both edges. */
        enum { FIT_LIMIT = 3072 };
        unsigned count = bits == 24 && n > FIT_LIMIT ? FIT_LIMIT : n;
        fit_lpc(samples + (n - count) / 2, count, filters, LPC);
        plan candidate = {0};
        double best_price = 0;
        for (unsigned j = 0; j < LPC / 8; ++j) {
            const plan *p = &filters[j];
            if (!p->order)
                continue;
            double price = p->error * (1 + 12.0 * filter_cost(p) / n);
            if (!candidate.order || price < best_price) {
                candidate = *p;
                best_price = price;
            }
        }
        if (candidate.order) {
            candidate.cost = filter_cost(&candidate);
#if defined(__aarch64__) && defined(__ARM_NEON)
            if (bits != 16 || !subtract_narrow(residual, samples, n, &candidate, (unsigned char *)delta))
#endif
                subtract_lpc(residual, samples, n, &candidate, bits);
        } else {
            memcpy(residual, samples, n * sizeof *residual);
            difference(residual, n);
            candidate.order = 1;
        }
        score(&candidate, residual, n, &best, delta);
        return best;
    }
    memcpy(delta, samples, n * sizeof *delta);
    for (unsigned order = 0; order <= MAX_ORDER && order < n; ++order) {
        plan trial = {.order = order};
        if (order)
            difference(delta, n);
        score(&trial, delta, n, &best, residual);
        if (!best.cost)
            break;
    }
    memcpy(residual, samples, n * sizeof *residual);
    for (unsigned j = 0; j < best.order; ++j)
        difference(residual, n);
    return best;
}

static unsigned group_end(unsigned start, unsigned n, unsigned warmup, unsigned span)
{
    if (!start && warmup)
        return warmup;
    unsigned end = (start / span + 1) * span;
    return end < n ? end : n;
}

/* The largest possible product sum is 4096 * (2^24)^2. */
static double product(const int32_t *a, const int32_t *b, unsigned n)
{
    int64_t total = 0;
    unsigned i = 0;
#if defined(__AVX2__) && defined(__x86_64__)
    /* VPMULDQ widens only even lanes. Accumulate both halves in 64 bits. */
    __m256i sums = _mm256_setzero_si256();
    for (; i + 8 <= n; i += 8) {
        __m256i x = _mm256_loadu_si256((const __m256i *)(a + i));
        __m256i y = _mm256_loadu_si256((const __m256i *)(b + i));
        __m256i even = _mm256_mul_epi32(x, y);
        __m256i odd = _mm256_mul_epi32(_mm256_srli_epi64(x, 32), _mm256_srli_epi64(y, 32));
        sums = _mm256_add_epi64(sums, _mm256_add_epi64(even, odd));
    }
    __m128i pair = _mm_add_epi64(_mm256_castsi256_si128(sums), _mm256_extracti128_si256(sums, 1));
    total = _mm_cvtsi128_si64(pair) + _mm_extract_epi64(pair, 1);
#endif
    for (; i < n; ++i)
        total += (int64_t)a[i] * b[i];
    return (double)total;
}

enum { LOCAL_TAPS = 8 };
_Static_assert(TAPS == LOCAL_TAPS + 1, "shared correlation width");

/* Accumulate eight delays in one pass. Only the local filter may read
   history from a previous slice. Callers supply at least eight samples. */
static void add_corr(double *corr, double weight, const int32_t *x, unsigned n, int history)
{
    unsigned start = history ? 0 : LOCAL_TAPS;
    int64_t taps[LOCAL_TAPS] = {0};
    for (unsigned i = 0; i < start; ++i)
        for (unsigned k = 0; k < i; ++k)
            taps[LOCAL_TAPS - 1 - k] += (int64_t)x[i] * x[i - 1 - k];
    for (unsigned i = start; i < n; ++i) {
        const int32_t *prev = x + i - LOCAL_TAPS;
        for (unsigned k = 0; k < LOCAL_TAPS; ++k)
            taps[k] += (int64_t)x[i] * prev[k];
    }
    for (unsigned k = 0; k < LOCAL_TAPS; ++k)
        corr[LOCAL_TAPS - k] += taps[k] * weight;
}

/* Each diagonal of the normal matrix is one weighted autocorrelation. */
static int fit_cross(const double *corr, const double *cross, unsigned reverse,
                     int32_t *weights)
{
    double a[TAPS][TAPS + 1], solution[TAPS];
    for (unsigned i = 0; i < TAPS; ++i) {
        for (unsigned j = 0; j < TAPS; ++j)
            a[i][j] = corr[i < j ? j - i : i - j];
        a[i][i] += 1e-10 + corr[0] * 0.001;
        a[i][TAPS] = cross[reverse ? TAPS - 1 - i : i];
    }
    for (unsigned i = 0; i < TAPS; ++i) {
        for (unsigned j = i + 1; j < TAPS; ++j) {
            double ratio = a[j][i] / a[i][i];
            for (unsigned k = i + 1; k <= TAPS; ++k)
                a[j][k] -= ratio * a[i][k];
        }
    }
    int active = 0;
    for (int i = TAPS - 1; i >= 0; --i) {
        double value = a[i][TAPS];
        for (int j = i + 1; j < TAPS; ++j)
            value -= a[i][j] * solution[j];
        solution[i] = value / a[i][i];
        double w = solution[i] * 64;
        if (w < -127)
            w = -127;
        if (w > 127)
            w = 127;
        weights[i] = (int32_t)(w + (w < 0 ? -0.5 : 0.5));
        active |= weights[i] != 0;
    }
    return active;
}

/* Only bits + 1 + 6 low bits are needed before the Q6 shift. Leave the
   LPC warmup and the four samples at either edge of the overlap alone. */
INLINE void apply_cross(int32_t *restrict target, const int32_t *ref, unsigned n,
                        unsigned bits, const int32_t *weights, unsigned mask, int decode)
{
    for (unsigned start = 0; start < n; start += GROUP, mask >>= 1) {
        if (!(mask & 1))
            continue;
        unsigned first = start ? start : LPC + RADIUS;
        unsigned end = start + GROUP < n - RADIUS ? start + GROUP : n - RADIUS;
        unsigned i = first;
#if defined(__aarch64__) && defined(__ARM_NEON)
        {
            /* Two groups of four outputs share the middle samples of
               the nine-tap filter. Align the sign as in restore_lpc. */
            _Static_assert(TAPS == 9, "cross filter width");
            unsigned sign = 31 - bits;
            /* For encoding, -floor((s+32)/64) = floor((31-s)/64). */
            uint32_t bias = (decode ? 32u : 31u) << (sign - 6);
            uint32_t w[TAPS];
            for (unsigned j = 0; j < TAPS; ++j)
                w[j] = (decode ? (uint32_t)weights[j] : -(uint32_t)weights[j]) << (sign - 6);
            for (; i + 8 <= end; i += 8) {
                uint32x4_t lo = vdupq_n_u32(bias), hi = lo;
                const uint32_t *x = (const uint32_t *)(ref + i - RADIUS);
                for (unsigned k = 0; k < 8; k += 4) {
                    uint32x4_t a = vld1q_u32(x + k), b = vld1q_u32(x + k + 4), c = vld1q_u32(x + k + 8);
                    lo = vmlaq_n_u32(lo, a, w[k]);
                    hi = vmlaq_n_u32(hi, b, w[k]);
                    lo = vmlaq_n_u32(lo, vextq_u32(a, b, 1), w[k + 1]);
                    hi = vmlaq_n_u32(hi, vextq_u32(b, c, 1), w[k + 1]);
                    lo = vmlaq_n_u32(lo, vextq_u32(a, b, 2), w[k + 2]);
                    hi = vmlaq_n_u32(hi, vextq_u32(b, c, 2), w[k + 2]);
                    lo = vmlaq_n_u32(lo, vextq_u32(a, b, 3), w[k + 3]);
                    hi = vmlaq_n_u32(hi, vextq_u32(b, c, 3), w[k + 3]);
                }
                for (unsigned j = 0; j < 2; ++j) {
                    uint32x4_t sum = vmlaq_n_u32(j ? hi : lo, vld1q_u32(x + 8 + 4 * j), w[8]);
                    int32_t *dst = target + i + 4 * j;
                    uint32x4_t r = vreinterpretq_u32_s32(vld1q_s32(dst));
                    int32x4_t s = vreinterpretq_s32_u32(vaddq_u32(vshlq_u32(r, vdupq_n_s32((int)sign)), sum));
                    vst1q_s32(dst, vshlq_s32(s, vdupq_n_s32(-(int)sign)));
                }
            }
        }
#endif
#if defined(__clang__) && defined(__aarch64__)
#pragma clang loop vectorize_width(4) interleave_count(2)
#endif
        for (; i < end; ++i) {
            uint32_t sum = 32;
            for (unsigned j = 0; j < TAPS; ++j)
                sum += (uint32_t)weights[j] * (uint32_t)ref[i - RADIUS + j];
            uint32_t value = (uint32_t)target[i];
            target[i] = wrap(decode ? value + (sum >> 6) : value - (sum >> 6), bits);
        }
    }
}

typedef struct {
    unsigned direction;
    unsigned mask;
    int32_t weights[TAPS];
    uint8_t codes[GROUPS];
} cross_plan;

static unsigned try_cross(const int32_t *data[2], const plan *p[2],
                          unsigned n, unsigned bits, int32_t *filtered[2],
                          int32_t *temp, cross_plan *result)
{
    if (p[0]->order <= MAX_ORDER || p[1]->order <= MAX_ORDER)
        return 0;
    /* Fit on a subset of slices, then score every group. A small contribution
       from the reference limits its influence on quiet target slices. */
    double cross[2][TAPS] = {{0}}, corr[2][TAPS] = {{0}};
#if defined(__aarch64__) && defined(__ARM_NEON)
    enum { STRIDE = 3 };
#else
    enum { STRIDE = 2 };
#endif
    for (unsigned start = LPC, end; start < n; start = end + (STRIDE - 1) * SLICE) {
        end = group_end(start, n, 0, SLICE);
        unsigned count = end - start;
        if (count < TAPS)
            break;
        const int32_t *x = data[0] + start, *y = data[1] + start;
        double xx = product(x, x, count), yy = product(y, y, count);
        double w0 = 1 / (1 + yy + xx / 256);
        double w1 = 1 / (1 + xx + yy / 256);
        corr[0][0] += w0 * xx;
        corr[1][0] += w1 * yy;
        add_corr(corr[0], w0, x, count, 0);
        add_corr(corr[1], w1, y, count, 0);
        for (unsigned j = 0; j < TAPS; ++j) {
            unsigned a = j > RADIUS ? j - RADIUS : 0;
            unsigned b = j < RADIUS ? RADIUS - j : 0;
            double value = product(x + a, y + b, count - a - b);
            cross[0][j] += w0 * value;
            cross[1][j] += w1 * value;
        }
    }
    /* A mask byte and nine signed weights must pay for themselves. */
    int best = TAPS + 1;
    for (unsigned ref = 0; ref < 2; ++ref) {
        int32_t weights[TAPS];
        if (!fit_cross(corr[ref], cross[ref], ref, weights))
            continue;
        /* The Q6 projection estimates the energy saved over normalized
           slices. Scale the threshold with the sampling density,
           leaving some slack below the 80-bit header for group selection. */
        double gain = 0;
        for (unsigned j = 0; j < TAPS; ++j)
            gain += weights[j] * cross[ref][ref ? TAPS - 1 - j : j];
        if (gain < 48 / STRIDE)
            continue;
        unsigned target = 1 - ref;
        int32_t *scratch = filtered[ref];
        memcpy(scratch, data[target], n * sizeof *scratch);
        apply_cross(scratch, data[ref], n, bits, weights, 255, 0);
        const plan *trial = p[target];
        uint8_t codes[GROUPS];
        memcpy(codes, trial->code, sizeof codes);
        unsigned mask = 0;
        int saved = 0;
        for (unsigned g = 0; g * GROUP < n; ++g) {
            unsigned start = g ? g * GROUP : trial->warmup;
            unsigned end = group_end(start, n, 0, GROUP);
            uint8_t code;
            unsigned cost = group_cost(scratch + start, end - start, &code, (uint32_t *)temp);
            if (cost < trial->bytes[g]) {
                codes[g] = code;
                mask |= 1u << g;
                saved += (int)(trial->bytes[g] - cost);
            }
        }
        if (saved > best) {
            best = saved;
            result->direction = ref + 1;
            result->mask = mask;
            memcpy(result->codes, codes, sizeof codes);
            memcpy(result->weights, weights, sizeof result->weights);
        }
    }
    return (unsigned)best - (TAPS + 1);
}

/* rANS codes the high part of a folded residual. Each row is a 12-bit
   cumulative distribution for a mean of 4.5, 5.5, 6.5 or 7.5. The last
   symbol carries a literal for outliers, including large LPC warmups. */
enum { LOCAL = 64, ANS = 128, ANS_GROUP_V4 = 256, ANS_BITS = 12, LITERAL = 31,
       STATE_BITS = 44, TAP_PREFIX = 2 * STATE_BITS / 8 };
static const uint16_t cumulative[4][LITERAL + 2] = {
    {0, 600, 1169, 1693, 2165, 2578, 2929, 3219, 3451, 3633, 3771,
     3872, 3945, 3995, 4030, 4053, 4068, 4077, 4082, 4083, 4084, 4085,
     4086, 4087, 4088, 4089, 4090, 4091, 4092, 4093, 4094, 4095, 4096},
    {0, 493, 966, 1413, 1827, 2205, 2543, 2839, 3094, 3310, 3488,
     3633, 3749, 3839, 3908, 3960, 3999, 4027, 4047, 4062, 4072, 4078,
     4083, 4087, 4088, 4089, 4090, 4091, 4092, 4093, 4094, 4095, 4096},
    {0, 419, 823, 1211, 1576, 1918, 2232, 2518, 2774, 3001, 3198,
     3368, 3513, 3633, 3733, 3813, 3878, 3930, 3970, 4001, 4025, 4043,
     4057, 4067, 4074, 4079, 4083, 4086, 4088, 4090, 4091, 4092, 4096},
    {0, 363, 717, 1058, 1384, 1693, 1983, 2252, 2500, 2725, 2929,
     3110, 3270, 3409, 3530, 3633, 3720, 3794, 3854, 3904, 3945, 3977,
     4003, 4024, 4040, 4053, 4062, 4070, 4076, 4080, 4083, 4086, 4096}
};

#if (defined(__aarch64__) && defined(__clang__)) || \
    (defined(__x86_64__) && (defined(__clang__) || __GNUC__ >= 16))
#define ZVELL_ANS_TABLE 1
/* After normalization 0 < x < f * 2^40 and f <= 600. Rounding 2^64/f
   up adds less than x/2^64 < 1/f to x/f, preserving its integer part.
   For f=1 the high product with UINT64_MAX gives x-1. Add the missing
   (4096-1) to the bias. Keep the decoder's CDF as the single source. */
typedef struct {
    uint64_t reciprocal;
    uint16_t bias, scale, freq, shift_bias;
} ans_step;

/* ANS_BITS - 1 - floor(log2(f)), for the nonzero frequencies below 4096.
   Use integer constant expressions so GCC can build the table in C11. */
#define SHIFT_BIAS(f) (ANS_BITS - 1 - ((f) >= 2) - ((f) >= 4) - ((f) >= 8) - ((f) >= 16) \
                       - ((f) >= 32) - ((f) >= 64) - ((f) >= 128) - ((f) >= 256) \
                       - ((f) >= 512) - ((f) >= 1024) - ((f) >= 2048))
#define STEP(lo, f) {UINT64_MAX / (f) + ((f) > 1), (lo) + ((f) == 1 ? (1 << ANS_BITS) - 1 : 0), \
                     (1 << ANS_BITS) - (f), (f), SHIFT_BIAS(f)}
#define ENTRY(r, q) STEP(cumulative[r][q], cumulative[r][(q) + 1] - cumulative[r][q])
#define FOUR(r, q) ENTRY(r, q), ENTRY(r, q+1), ENTRY(r, q+2), ENTRY(r, q+3)
#define ROW(r) {FOUR(r, 0), FOUR(r, 4), FOUR(r, 8), FOUR(r, 12), FOUR(r, 16), FOUR(r, 20), FOUR(r, 24), FOUR(r, 28)}
static const ans_step ans_steps[4][LITERAL + 1] = {ROW(0), ROW(1), ROW(2), ROW(3)};
#undef ENTRY
#if defined(__aarch64__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
#define ZVELL_ANS_SHORT 128u
_Static_assert(4 * (RESIDUAL_BITS - 2) <= ZVELL_ANS_SHORT, "scale flag");
_Static_assert(STATE_BITS == 44 && ANS_BITS == 12, "normalization table");
/* For k = 8m + r the guaranteed output shift is 8m + d. The
   extra-byte threshold is f << (40 - k + 8m + d). Its low 33 bits
   are zero, so store its top 19 bits and d in one word per symbol.
   The 32 rows repeat for larger k. Only the encoder uses this table. */
#define EXTRA(f, r) (((r) + SHIFT_BIAS(f)) & ~7u)
#define BOUND(f, r) (((uint32_t)(f) << (15 + EXTRA(f, r) - (r))) | EXTRA(f, r))
#define ENTRY(p, q) BOUND(cumulative[(p) & 3][(q) + 1] - cumulative[(p) & 3][q], (p) >> 2)
#define MODELS(p) ROW(p), ROW(p+1), ROW(p+2), ROW(p+3)
static const uint32_t ans_bounds[32][LITERAL + 1] = {
    MODELS(0), MODELS(4), MODELS(8), MODELS(12),
    MODELS(16), MODELS(20), MODELS(24), MODELS(28)
};
#undef MODELS
#undef ENTRY
#undef BOUND
#undef EXTRA
#endif
#undef ROW
#undef FOUR
#undef STEP
#undef SHIFT_BIAS
#endif

#ifdef ZVELL_ANS_TABLE
INLINE uint64_t ans_next(uint64_t state, const ans_step *step)
{
    uint64_t quotient = (uint64_t)((__uint128_t)state * step->reciprocal >> 64);
    return state + step->bias + quotient * step->scale;
}
#endif

static unsigned tap_prefix(unsigned bytes)
{
    return bytes < TAP_PREFIX ? bytes : TAP_PREFIX;
}

/* Symbol costs in 1/256 bits, rounded from 256 * (12 - log2(frequency))
   for the four cumulative rows. Name each constant so the packed table
   below is an integer constant expression even on C11 compilers. */
#define COSTS(q, a, b, c, d) enum { price0_##q = a, price1_##q = b, price2_##q = c, price3_##q = d }
COSTS( 0,  709,  782,  842,  895);
COSTS( 1,  729,  797,  855,  904);
COSTS( 2,  759,  818,  870,  918);
COSTS( 3,  798,  846,  893,  935);
COSTS( 4,  847,  880,  917,  955);
COSTS( 5,  907,  921,  949,  978);
COSTS( 6,  978,  970,  983, 1006);
COSTS( 7, 1060, 1025, 1024, 1036);
COSTS( 8, 1150, 1087, 1068, 1072);
COSTS( 9, 1252, 1158, 1121, 1108);
COSTS(10, 1367, 1234, 1175, 1152);
COSTS(11, 1487, 1316, 1234, 1198);
COSTS(12, 1627, 1410, 1304, 1250);
COSTS(13, 1759, 1508, 1371, 1301);
COSTS(14, 1914, 1613, 1454, 1360);
COSTS(15, 2072, 1719, 1530, 1423);
COSTS(16, 2260, 1841, 1613, 1482);
COSTS(17, 2478, 1966, 1710, 1560);
COSTS(18, 3072, 2072, 1804, 1627);
COSTS(19, 3072, 2222, 1898, 1700);
COSTS(20, 3072, 2410, 2004, 1792);
COSTS(21, 3072, 2478, 2097, 1869);
COSTS(22, 3072, 2560, 2222, 1948);
COSTS(23, 3072, 3072, 2353, 2048);
COSTS(24, 3072, 3072, 2478, 2125);
COSTS(25, 3072, 3072, 2560, 2260);
COSTS(26, 3072, 3072, 2666, 2304);
COSTS(27, 3072, 3072, 2816, 2410);
COSTS(28, 3072, 3072, 2816, 2560);
COSTS(29, 3072, 3072, 3072, 2666);
COSTS(30, 3072, 3072, 3072, 2666);
COSTS(31, 3072, 3072, 2560, 2222);
#undef COSTS

/* Three adjacent scales share a lookup. When the row wraps from 3 to
   0 the symbol halves, with each index capped separately at LITERAL.
   Even a full slice of the most expensive symbols fits in 19 bits. */
enum { PRICE_BITS = 19, PRICE_MASK = (1 << PRICE_BITS) - 1 };
_Static_assert(SLICE * ANS_BITS * 256 <= PRICE_MASK, "packed prices");
_Static_assert(LITERAL == 31, "price table layout");
#define PACK(a,b,c) ((uint64_t)(a) | (uint64_t)(b) << PRICE_BITS | (uint64_t)(c) << (2 * PRICE_BITS))
#define ROW0(q,h) PACK(price0_##q, price1_##q, price2_##q)
#define ROW1(q,h) PACK(price1_##q, price2_##q, price3_##q)
#define ROW2(q,h) PACK(price2_##q, price3_##q, price0_##h)
#define ROW3(q,h) PACK(price3_##q, price0_##h, price1_##h)
#define PRICES(R) { \
    R(0,0), R(1,0), R(2,1), R(3,1), R(4,2), R(5,2), R(6,3), R(7,3), \
    R(8,4), R(9,4), R(10,5), R(11,5), R(12,6), R(13,6), R(14,7), R(15,7), \
    R(16,8), R(17,8), R(18,9), R(19,9), R(20,10), R(21,10), R(22,11), R(23,11), \
    R(24,12), R(25,12), R(26,13), R(27,13), R(28,14), R(29,14), R(30,15), R(31,15), \
    R(31,16), R(31,16), R(31,17), R(31,17), R(31,18), R(31,18), R(31,19), R(31,19), \
    R(31,20), R(31,20), R(31,21), R(31,21), R(31,22), R(31,22), R(31,23), R(31,23), \
    R(31,24), R(31,24), R(31,25), R(31,25), R(31,26), R(31,26), R(31,27), R(31,27), \
    R(31,28), R(31,28), R(31,29), R(31,29), R(31,30), R(31,30), R(31,31) }
static const uint64_t slice_prices[4][2 * LITERAL + 1] = {
    PRICES(ROW0), PRICES(ROW1), PRICES(ROW2), PRICES(ROW3)
};
#undef PRICES
#undef ROW0
#undef ROW1
#undef ROW2
#undef ROW3
#undef PACK

/* A locally cheaper scale may require two expensive jumps. Keep the
   cheapest path to each of three neighbouring scales until the block ends. */
static unsigned choose_scales(const int32_t *data, unsigned n, unsigned warmup,
                              uint8_t *scales, unsigned budget, unsigned *minimum, unsigned *limit,
                              uint32_t *restrict symbols)
{
    enum { OPTIONS = 3, LIMIT = 4 * (RESIDUAL_BITS - 2) };
    uint8_t previous[ZVELL_BLOCK / SLICE + 1][OPTIONS];
    unsigned cost[2][OPTIONS], best = 0, groups = 0;
    uint64_t uncertainty = 0;
    /* The trial output is still empty. Reuse its first slice here. */
    for (unsigned start = 0, end; start < n; start = end) {
        end = group_end(start, n, warmup, SLICE);
        uint64_t sum = 0;
        uint32_t peak = 0;
        for (unsigned i = start; i < end; ++i) {
            uint32_t u = fold(data[i]);
            symbols[i - start] = u;
            sum += u;
            if (peak < u)
                peak = u;
        }
        unsigned mean = (unsigned)(sum / (end - start));
        unsigned k = mean < 8 ? 0 : width(mean) - 3;
        unsigned row = mean < 4 ? 0 : (mean >> k) - 4;
        /* Near the top of the scale an extra low bit can avoid expensive
           literals while keeping the mean close to the first model. */
        if (row >= 2 && (peak >> k) >= LITERAL) {
            ++k;
            row = 0;
        }
        unsigned center = 4 * k + row;
        if (ZVELL_FAST) {
            scales[groups++] = (uint8_t)(center < LIMIT ? center : LIMIT - 1);
            continue;
        }
        unsigned first = center > OPTIONS / 2 ? center - OPTIONS / 2 : 0;
        if (first > LIMIT - OPTIONS)
            first = LIMIT - OPTIONS;
        scales[groups] = (uint8_t)first;
        unsigned *current = cost[groups % 2];
        const unsigned *prior = cost[1 - groups % 2];
        best = 0;
        _Static_assert(OPTIONS == 3, "three packed costs");
        unsigned base = first >> 2;
        const uint64_t *prices = slice_prices[first & 3];
        uint64_t total = 0;
        unsigned fine = 0, coarse = 0;
        /* Only outliers need separate counts for the 29-bit literal
           payload. The table already includes the symbol itself. */
        if ((peak >> base) < LITERAL) {
            for (unsigned i = start; i < end; ++i)
                total += prices[symbols[i - start] >> base];
        } else {
            for (unsigned i = start; i < end; ++i) {
                unsigned q = symbols[i - start] >> base;
                total += prices[q < 2 * LITERAL ? q : 2 * LITERAL];
                fine += q >= LITERAL;
                coarse += q >= 2 * LITERAL;
            }
        }
        if (minimum) {
            uncertainty += (uint64_t)fine << RESIDUAL_BITS;
            uncertainty += (uint64_t)(end - start) << (base + 1);
        }
        /* Five differences cover all nine transitions. All jumps of
           at least three scales cost ten bits. */
        static const uint16_t jump[15] = {
            2560, 2560, 2560, 2560, 2560, 1024, 768, 256,
            768, 1024, 2560, 2560, 2560, 2560, 2560
        };
        int change = (int)first - (groups ? scales[groups - 1] : 0);
        if (change < -5)
            change = -5;
        if (change > 5)
            change = 5;
        const uint16_t *penalty = jump + 7 + change;
        for (unsigned j = 0; j < OPTIONS; ++j) {
            unsigned param = first + j;
            unsigned shift = param >> 2;
            unsigned literals = shift == base ? fine : coarse;
            unsigned bits = (unsigned)(total >> (j * PRICE_BITS)) & PRICE_MASK;
            bits += ((end - start) * shift + literals * (RESIDUAL_BITS - shift)) * 256;
            unsigned cheapest = penalty[j];
            unsigned from = 0;
            if (groups) {
                cheapest += prior[0];
                for (int l = 1; l < OPTIONS; ++l) {
                    unsigned path = prior[l] + penalty[(int)j - l];
                    if (path < cheapest) {
                        cheapest = path;
                        from = l;
                    }
                }
            }
#ifdef ZVELL_ANS_SHORT
            if (!literals)
                from |= ZVELL_ANS_SHORT;
#endif
            previous[groups][j] = (uint8_t)from;
            current[j] = bits + cheapest;
            if (current[j] < current[best])
                best = j;
        }
        ++groups;
    }
    if (ZVELL_FAST)
        return groups;
    /* Rounding the model costs loses <8 bits per block, two terminal
       states can absorb <16 bits, and rANS rounding loses <1 bit.
       Even after that allowance we still need the 13-byte header. */
    if (budget <= 13 || cost[(groups - 1) % 2][best] >= (budget - 9) * 2048)
        return 0;
    if (minimum) {
        /* Replacing the low bits after normalization changes log2(state)
           by at most 2 / state. Before appending r bits the state is at
           least 2^(32-r), so each symbol adds at most 2^r / 2^34 bytes
           of uncertainty. Allow four more bytes for costs and end states. */
        unsigned extra = (unsigned)((uncertainty + (UINT64_C(1) << 34) - 1) >> 34);
        unsigned estimate = 13 + cost[(groups - 1) % 2][best] / 2048;
        if (estimate > 4 + extra && estimate + 5 + extra < budget) {
            *minimum = estimate - 4 - extra;
            *limit = estimate + 6 + extra; /* Exclusive upper bound. */
        }
    }
    for (unsigned i = groups; i; --i) {
        scales[i - 1] += (uint8_t)best;
        best = previous[i - 1][best];
#ifdef ZVELL_ANS_SHORT
        /* The flag belongs to the selected scale, never to the stream. */
        scales[i - 1] |= best & ZVELL_ANS_SHORT;
        best &= ~ZVELL_ANS_SHORT;
#endif
    }
    return groups;
}

/* Encode backwards within the byte budget of the existing Rice plan.
   Combining the raw bits and the symbol uses just one normalization. */
static uint8_t *emit_ans(uint8_t *base, unsigned budget, const int32_t *data,
                         unsigned n, unsigned warmup, const uint8_t *taps, int *spill,
                         const uint8_t *scales, unsigned groups)
{
    const uint64_t lower = UINT64_C(1) << STATE_BITS;
    uint64_t states[2] = {lower, lower};
    /* The decoder needs the filter only after extracting all residuals.
       The two terminal states have room for 88 bits of its packed taps. */
    if (warmup) {
        states[0] |= get64(taps) & (lower - 1);
        states[1] |= get64(taps + 3) >> 20;
    }
    int peak = INT_MIN;
    if (budget <= 13)
        return NULL;
    uint8_t *out = base + budget;
    unsigned start;
    for (unsigned end = n; end; end = start) {
        start = (end - 1) / SLICE * SLICE;
        if (start < warmup && end > warmup)
            start = warmup;
        unsigned param = scales[--groups] & 127;
        unsigned k = param >> 2, row = param & 3;
#ifdef ZVELL_ANS_TABLE
        const ans_step *steps = ans_steps[row];
#else
        const uint16_t *cdf = cumulative[row];
#endif
        /* Rotate the two states in registers. A short final slice can
           begin the backwards traversal on either lane. */
        uint64_t state = states[(end - 1) & 1], other = states[end & 1];
#ifdef ZVELL_ANS_SHORT
        if (scales[groups] & ZVELL_ANS_SHORT) {
            /* The price pass proved every symbol fits, so k and the
               normalization row are constant for the entire slice. */
            const uint32_t *bounds = ans_bounds[param & 31];
            for (unsigned i = end; i > start; --i) {
                if (out <= base + 13)
                    return NULL;
                uint32_t u = fold(data[i - 1]);
                unsigned q = u >> k;
                uint64_t word = __builtin_bswap64(state);
                memcpy(out - sizeof word, &word, sizeof word);
                uint32_t bound = bounds[q];
                unsigned shift = (k & ~7u) + (bound & 255);
                shift = (state >> 33) >= (bound >> 8) ? shift + 8 : shift;
                out -= shift / 8;
                state = ((state >> shift) << k) | (u & ((1u << k) - 1));
                uint64_t next = ans_next(state, steps + q);
                state = other;
                other = next;
            }
        } else
#endif
        for (unsigned i = end; i > start; --i) {
            uint32_t u = fold(data[i - 1]);
            unsigned q = u >> k;
            unsigned raw = k;
            if (q >= LITERAL) {
                q = LITERAL;
                raw = RESIDUAL_BITS;
            }
#ifdef ZVELL_ANS_TABLE
            unsigned freq = steps[q].freq;
#else
            unsigned freq = cdf[q + 1] - cdf[q];
#endif
            uint64_t limit = (uint64_t)freq << (STATE_BITS + 8 - ANS_BITS - raw);
#if defined(ZVELL_ANS_TABLE) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
            /* The 13-byte header reserves room for a wide store. Drop
               the guaranteed bytes first. The state is in [2^44, 2^52),
               so at most one additional byte is needed. */
            if (out <= base + 13)
                return NULL;
            uint64_t word = __builtin_bswap64(state);
            memcpy(out - sizeof word, &word, sizeof word);
            unsigned shift = (raw + steps[q].shift_bias) & ~7u;
#if defined(__aarch64__)
            /* Compute the full byte count before advancing either state or output. */
            shift += (state >> shift) >= limit ? 8 : 0;
            state >>= shift;
            out -= shift / 8;
#else
            state >>= shift;
            out -= shift / 8 + (state >= limit);
            state = state >= limit ? state >> 8 : state;
#endif
#else
            while (state >= limit) {
                if (out == base)
                    return NULL;
                *--out = (uint8_t)state;
                state >>= 8;
            }
#endif
            state = (state << raw) | (u & ((UINT64_C(1) << raw) - 1));
#ifdef ZVELL_ANS_TABLE
            uint64_t next = ans_next(state, steps + q);
#else
            uint64_t next = ((state / freq) << ANS_BITS) + state % freq + cdf[q];
#endif
            state = other;
            other = next;
        }
        states[1 - (start & 1)] = state;
        states[start & 1] = other;
        /* LSB first: 0 repeats, 10s and 110s change by one and two,
           111 carries the absolute seven-bit scale. */
        int delta = (int)param - (groups ? (scales[groups - 1] & 127) : 0);
        unsigned length, code;
        if (!delta) {
            length = 1;
            code = 0;
        } else if (abs(delta) == 1) {
            length = 3;
            code = 1 + 4 * (delta < 0);
        } else if (abs(delta) == 2) {
            length = 4;
            code = 3 + 8 * (delta < 0);
        } else {
            length = 10;
            code = 7 + 8 * param;
        }
        while (states[0] >= (UINT64_C(1) << (STATE_BITS + 8 - length))) {
            if (out == base)
                return NULL;
            *--out = (uint8_t)states[0];
            states[0] >>= 8;
        }
        states[0] = (states[0] << length) | code;
        int excess = (int)(base + budget - out) - 4 * (int)(n - start);
        if (start && excess > peak)
            peak = excess;
    }
    /* Two interleaved 52-bit states share 13 bytes. */
    if (out <= base + 13)
        return NULL;
    *spill = peak;
    out -= 13;
    put64(out, states[0] | (states[1] << 52));
    for (unsigned i = 0; i < 5; ++i)
        out[8 + i] = (uint8_t)(states[1] >> (12 + 8 * i));
    return out;
}

static uint8_t *pack_ans(uint8_t *base, unsigned budget, const int32_t *data,
                         unsigned n, unsigned warmup, const uint8_t *taps, int *spill)
{
    uint8_t scales[ZVELL_BLOCK / SLICE + 1];
    unsigned groups = choose_scales(data, n, warmup, scales, budget, NULL, NULL, (uint32_t *)base);
    return groups ? emit_ans(base, budget, data, n, warmup, taps, spill, scales, groups) : NULL;
}

/* Model short-lived correlations left after the block-wide LPC and stereo
   filters. Normalize each slice separately, as the entropy coder does. */
static double fit_local(const int32_t *data, unsigned n, unsigned group, int8_t *weights)
{
    double corr[LOCAL_TAPS + 1] = {0};
    for (unsigned i = 0; i < n; i += SLICE) {
        unsigned count = n - i < SLICE ? n - i : SLICE;
        if (count < LOCAL_TAPS)
            break;
        double energy = product(data + i, data + i, count);
        double scale = 1 / (1 + energy);
        corr[0] += energy * scale;
        /* History crosses slice and group boundaries, but never the LPC warmup. */
        add_corr(corr, scale, data + i, count, group || i);
    }
    double energy = corr[0], gradient[LOCAL_TAPS];
    for (unsigned j = 0; j < LOCAL_TAPS; ++j)
        gradient[j] = 8 * corr[LOCAL_TAPS - j];

    /* Each unit step changes the error energy and the unary tap length.
       Linearize n/2 * log2(energy) to price one bit as 2*ln(2)*energy/n. */
    for (unsigned step = 0; step < 40 && energy > 0; ++step) {
        double unit = 1.38629436 * energy / n;
        double gains[LOCAL_TAPS];
        for (int j = 0; j < LOCAL_TAPS; ++j) {
            int old = weights[j], next = old + (gradient[j] < 0 ? -1 : 1);
            int bits = abs(next) + (next != 0) - abs(old) - (old != 0);
            double change = (2 * fabs(gradient[j]) - corr[0]) / 64;
            gains[j] = abs(next) > 7 ? 0 : change - bits * unit;
        }
        /* Reduce independently, then take the first maximum to preserve ties. */
        double best = 0;
        for (unsigned j = 0; j < LOCAL_TAPS; ++j)
            if (gains[j] > best)
                best = gains[j];
        if (best <= 0)
            break;
        int index = 0;
        while (index < LOCAL_TAPS - 1 && gains[index] != best)
            ++index;
        int direction = gradient[index] < 0 ? -1 : 1;
        weights[index] += direction;
        energy -= (2 * fabs(gradient[index]) - corr[0]) / 64;
        for (int j = 0; j < LOCAL_TAPS; ++j)
            gradient[j] -= direction * corr[abs(j - index)];
    }
    /* First-order rate estimate in units of 1 / (2 ln 2) bits. */
    return corr[0] > 0 ? n * (1 - energy / corr[0]) : 0;
}

/* The final wrap uses at most 25 bits, so 32 bits suffice before shifting. */
INLINE uint32_t local_prediction(const int32_t *history, const int8_t *weights)
{
    uint32_t sum = 4;
    for (unsigned j = 0; j < LOCAL_TAPS; ++j)
        sum += (uint32_t)weights[j] * (uint32_t)history[j];
    return sum >> 3;
}

/* Keep the original residuals for both the fit and the prediction. */
static unsigned subtract_local(int32_t *restrict data, const int32_t *source,
                               unsigned n, unsigned warmup, unsigned bits,
                               uint8_t *params, unsigned required)
{
    unsigned groups = (n + GROUP - 1) / GROUP;
    double gain = 0;
    int8_t weights[GROUPS][LOCAL_TAPS] = {0};
    unsigned pos = 0;
    for (unsigned g = 0; g < groups; ++g) {
        unsigned start = g ? g * GROUP : warmup;
        unsigned end = group_end(start, n, 0, GROUP);
        gain += fit_local(source + start, end - start, g, weights[g]);
        for (unsigned j = 0; j < LOCAL_TAPS; ++j) {
            int w = weights[g][j];
            unsigned magnitude = (unsigned)abs(w);
            unsigned code = (w < 0 ? 3u : 1u) << magnitude;
            uint8_t *dst = params + pos / 8;
            put32(dst, *dst | (code << (pos & 7)));
            pos += magnitude + 1 + (w != 0);
        }
    }
    /* Screen before filtering. Discount 2 ln 2 to 1.2 so borderline
       candidates can still compete on their actual encoded length. */
    if (pos == groups * LOCAL_TAPS || gain < 1.2 * (pos + 8 * required))
        return 0;
    unsigned start = warmup + LOCAL_TAPS;
    memcpy(data, source, start * sizeof *data);
    for (unsigned g = 0; g < groups; ++g) {
        unsigned end = group_end(start, n, 0, GROUP);
        if (!memcmp(weights[g], (int8_t[LOCAL_TAPS]){0}, sizeof weights[g])) {
            memcpy(data + start, source + start, (end - start) * sizeof *data);
        } else {
            for (unsigned i = start; i < end; ++i) {
                uint32_t prediction = local_prediction(source + i - LOCAL_TAPS, weights[g]);
                data[i] = wrap((uint32_t)source[i] - prediction, bits);
            }
        }
        start = end;
    }
    return (pos + 7) / 8;
}

/* Encoder search window only. Packets still support delays up to 1024. */
enum { LAG_LIMIT = 256, LAG_COUNT = 8, LAG_MIN = 9, LAG_FRAMES = 2048, LAG_RMS = 512 };
typedef struct { unsigned delay; int weight; } lag;

INLINE void normalize_lags(const int32_t *data, int16_t *x, unsigned start, unsigned end)
{
    for (unsigned i = start; i < end; i += SLICE) {
        unsigned count = end - i < SLICE ? end - i : SLICE;
        /* Below 2^53 every partial sum is exact in double. Keep the
           original rounding order above that bound. */
        double energy = 1 + product(data + i, data + i, count);
        if (energy >= 0x1p53) {
            energy = 1;
            for (unsigned j = i; j < i + count; ++j)
                energy += (double)data[j] * data[j];
        }
        double gain = LAG_RMS * sqrt(count / energy);
        for (unsigned j = i; j < i + count; ++j)
            x[j] = (int16_t)nearbyint(data[j] * gain);
    }
}

/* Reuse the trial plane. With slice RMS <= 512 before rounding,
   Cauchy-Schwarz bounds each sum by n * (512.5)^2, below INT32_MAX. */
#if defined(__AVX2__) && defined(__GNUC__)
/* Keep the vectorized lag search out of the packet writer's hot loop. */
__attribute__((noinline))
#endif
static unsigned fit_lags(const int32_t *data, unsigned n, int16_t *x, lag *filter)
{
    /* Each probe reads a window plus LAG_LIMIT samples of history.
       Round outwards to keep the gain of each original slice intact. */
    enum { WINDOW = SLICE, SPAN = LAG_LIMIT + WINDOW, BATCH = 16 };
    _Static_assert(LAG_LIMIT % SLICE == 0 && LAG_FRAMES >= LAG_LIMIT + 2 * SPAN,
                   "disjoint probe slices");
    _Static_assert(LAG_MIN + BATCH - 1 <= LAG_LIMIT, "delay batch");
    unsigned offset = (n - LAG_LIMIT) / 2;
    unsigned second = offset / SLICE * SLICE;
    unsigned last = (offset + SPAN + SLICE - 1) / SLICE * SLICE;
    normalize_lags(data, x, 0, SPAN);
    normalize_lags(data, x, second, last);

    /* Each lane tests one delay. On ARM probe every fourth sample at
       every delay, then confirm the strongest one on the whole block. */
#if defined(__aarch64__) && defined(__ARM_NEON)
    enum { STEP = 4 };
#else
    enum { STEP = 1 };
#endif
    int maximum = 0;
    unsigned delay, best = 0;
    for (delay = LAG_MIN; delay <= LAG_LIMIT; delay += BATCH) {
        unsigned top = delay + BATCH - 1;
        if (top > LAG_LIMIT)
            top = LAG_LIMIT;
        int32_t sums[BATCH] = {0};
#if defined(__AVX2__)
        /* Each input pair contributes to eight even and eight odd delays.
           Their order is irrelevant for the maximum below. */
        _Static_assert(BATCH == 16 && WINDOW % 2 == 0, "paired probes");
        __m256i even = _mm256_setzero_si256(), odd = even;
        for (unsigned j = 0; j < 2; ++j) {
            unsigned start = LAG_LIMIT + j * offset;
            for (unsigned i = start; i < start + WINDOW; i += 2) {
                int32_t pair;
                memcpy(&pair, x + i, sizeof pair);
                __m256i v = _mm256_set1_epi32(pair);
                const int16_t *p = x + i - top;
                even = _mm256_add_epi32(even, _mm256_madd_epi16(v, _mm256_loadu_si256((const __m256i *)p)));
                odd = _mm256_add_epi32(odd, _mm256_madd_epi16(v, _mm256_loadu_si256((const __m256i *)(p + 1))));
            }
        }
        _mm256_storeu_si256((__m256i *)sums, even);
        _mm256_storeu_si256((__m256i *)(sums + 8), odd);
#else
        for (unsigned j = 0; j < 2; ++j) {
            unsigned start = LAG_LIMIT + j * offset;
            for (unsigned i = start; i < start + WINDOW; i += STEP)
                for (unsigned k = 0; k < BATCH; ++k)
                    sums[k] += (int32_t)x[i] * x[i - top + k];
        }
#endif
        int peak = 0;
        for (unsigned k = 0; k < BATCH; ++k)
            if (abs(sums[k]) > peak)
                peak = abs(sums[k]);
        if (STEP == 1) {
            if (peak >= 2 * WINDOW * LAG_RMS * LAG_RMS / 3)
                break;
        } else if (peak > maximum) {
            unsigned k = 0;
            while (abs(sums[k]) != peak)
                ++k;
            maximum = peak;
            best = top - k;
        }
    }
    /* Require 40% of nominal energy on the sparse probe and 10% on
       the full block. Sparse peaks alone trigger too many false hits. */
    if (STEP == 1 ? delay > LAG_LIMIT :
        maximum < 2 * (WINDOW / STEP) * LAG_RMS * LAG_RMS * 2 / 5)
        return 0;
    normalize_lags(data, x, SPAN, second);
    normalize_lags(data, x, last, n);
    if (STEP > 1) {
        int32_t check = 0;
        for (unsigned i = best; i < n; ++i)
            check += (int32_t)x[i] * x[i - best];
        if ((unsigned)abs(check) < n * LAG_RMS * LAG_RMS / 10)
            return 0;
    }
    int32_t corr[LAG_LIMIT + 1];
    /* Four correlations share one input. Pad the trial plane so the last
       three extra products are zero for the longer delays. */
    _Static_assert(LAG_LIMIT % 4 == 0, "groups of four delays");
    int32_t energy = 0;
    for (unsigned i = 0; i < n; ++i)
        energy += (int32_t)x[i] * x[i];
    corr[0] = energy;
    x[n] = x[n + 1] = x[n + 2] = 0;
    for (unsigned d = 1; d <= LAG_LIMIT; d += 4) {
        int32_t a = 0, b = 0, c = 0, e = 0;
        for (unsigned i = d; i < n; ++i) {
            a += (int32_t)x[i - d] * x[i];
            b += (int32_t)x[i - d] * x[i + 1];
            c += (int32_t)x[i - d] * x[i + 2];
            e += (int32_t)x[i - d] * x[i + 3];
        }
        corr[d] = a;
        corr[d + 1] = b;
        corr[d + 2] = c;
        corr[d + 3] = e;
    }
    if (!corr[0])
        return 0;
    float gradient[LAG_LIMIT + 1];
    for (unsigned j = LAG_MIN; j <= LAG_LIMIT; ++j)
        gradient[j] = (float)corr[j];
    unsigned count = 0;
    for (; count < LAG_COUNT; ++count) {
        unsigned d = LAG_MIN;
        for (unsigned j = LAG_MIN + 1; j <= LAG_LIMIT; ++j)
            if (fabsf(gradient[j]) > fabsf(gradient[d]))
                d = j;
        double ratio = gradient[d] / (double)corr[0];
        if (n * ratio * ratio < 27)
            break;
        int w = ratio > 0.5 ? 16 : ratio < -0.5 ? -16 : (int)round(32 * ratio);
        filter[count] = (lag){d, w};
        for (unsigned j = LAG_MIN; j <= LAG_LIMIT; ++j)
            gradient[j] -= (w / 32.0f) * corr[abs((int)j - (int)d)];
        for (unsigned j = 0; j <= count; ++j)
            gradient[filter[j].delay] = 0;
    }
    return count;
}

#if defined(__aarch64__) && defined(__ARM_NEON)
/* The caller fixes the number of taps per interval. Every delay is
   at least nine frames, so all eight inputs precede the batch. */
INLINE unsigned restore_delays(int32_t *data, unsigned start, unsigned end, unsigned bits,
                               const lag *sorted, unsigned active)
{
    unsigned sign = 31 - bits;
    int32x4_t shift = vdupq_n_s32((int)sign);
    uint32_t w[LAG_COUNT];
    for (unsigned t = 0; t < active; ++t)
        w[t] = (uint32_t)sorted[t].weight << (sign - 5);
    for (; start + 8 <= end; start += 8) {
        uint32x4_t lo = vdupq_n_u32(1u << (sign - 1)), hi = lo;
        for (unsigned t = 0; t < active; ++t) {
            const uint32_t *p = (const uint32_t *)(data + start - sorted[t].delay);
            lo = vmlaq_n_u32(lo, vld1q_u32(p), w[t]);
            hi = vmlaq_n_u32(hi, vld1q_u32(p + 4), w[t]);
        }
        for (unsigned j = 0; j < 2; ++j) {
            int32_t *p = data + start + 4 * j;
            uint32x4_t r = vreinterpretq_u32_s32(vld1q_s32(p));
            int32x4_t s = vreinterpretq_s32_u32(vaddq_u32(vshlq_u32(r, shift), j ? hi : lo));
            vst1q_s32(p, vshlq_s32(s, vnegq_s32(shift)));
        }
    }
    return start;
}
#endif


/* Delays partition the block into intervals with a fixed set of taps.
   All eight inputs precede the batch. Work backwards on encode. */
INLINE void apply_lags(int32_t *data, unsigned n, unsigned bits,
                       const lag *filter, unsigned count, int decode)
{
    lag sorted[LAG_COUNT];
    for (unsigned j = 0; j < count; ++j) {
        unsigned k = j;
        while (k && sorted[k - 1].delay > filter[j].delay) {
            sorted[k] = sorted[k - 1];
            --k;
        }
        sorted[k] = filter[j];
    }
    for (unsigned step = 0; step < count; ++step) {
        unsigned active = decode ? step + 1 : count - step;
        unsigned start = sorted[active - 1].delay;
        unsigned end = active == count ? n : sorted[active].delay;
#if defined(__aarch64__) && defined(__ARM_NEON)
        if (decode) {
            switch (active) {
            case 1: start = restore_delays(data, start, end, bits, sorted, 1); break;
            case 2: start = restore_delays(data, start, end, bits, sorted, 2); break;
            case 3: start = restore_delays(data, start, end, bits, sorted, 3); break;
            case 4: start = restore_delays(data, start, end, bits, sorted, 4); break;
            case 5: start = restore_delays(data, start, end, bits, sorted, 5); break;
            case 6: start = restore_delays(data, start, end, bits, sorted, 6); break;
            case 7: start = restore_delays(data, start, end, bits, sorted, 7); break;
            case 8: start = restore_delays(data, start, end, bits, sorted, 8); break;
            }
        }
#endif
        while (start + 8 <= end) {
            unsigned i = decode ? start : end - 8;
#if (defined(__GNUC__) || defined(__clang__)) && (defined(__AVX2__) || defined(__ARM_NEON))
            typedef uint32_t batch __attribute__((vector_size(32)));
            batch sum = {16, 16, 16, 16, 16, 16, 16, 16};
            for (unsigned t = 0; t < active; ++t) {
                batch prev;
                memcpy(&prev, data + (i - sorted[t].delay), sizeof prev);
                sum += prev * (uint32_t)sorted[t].weight;
            }
            batch v;
            memcpy(&v, data + i, sizeof v);
            v = decode ? v + (sum >> 5) : v - (sum >> 5);
            uint32_t sign = 1u << bits;
            v = ((v + sign) & (2 * sign - 1)) - sign;
            memcpy(data + i, &v, sizeof v);
#else
            uint32_t sum[8] = {16, 16, 16, 16, 16, 16, 16, 16};
            for (unsigned t = 0; t < active; ++t) {
                unsigned base = i - sorted[t].delay;
                uint32_t w = (uint32_t)sorted[t].weight;
                for (unsigned j = 0; j < 8; ++j)
                    sum[j] += w * (uint32_t)data[base + j];
            }
            for (unsigned j = 0; j < 8; ++j) {
                uint32_t v = (uint32_t)data[i + j], p = sum[j] >> 5;
                data[i + j] = wrap(decode ? v + p : v - p, bits);
            }
#endif
            if (decode)
                start += 8;
            else
                end -= 8;
        }
        while (start < end) {
            unsigned i = decode ? start++ : --end;
            uint32_t sum = 16;
            for (unsigned t = 0; t < active; ++t)
                sum += (uint32_t)sorted[t].weight * (uint32_t)data[i - sorted[t].delay];
            uint32_t v = (uint32_t)data[i], p = sum >> 5;
            data[i] = wrap(decode ? v + p : v - p, bits);
        }
    }
}

static uint8_t *pack(uint8_t *out, int32_t *data, unsigned n, const plan *p,
                     uint8_t *scratch, int32_t *filtered, unsigned bits, int *spill)
{
    uint8_t *header = out;
    *out++ = (uint8_t)p->order;
    if (p->compact) {
        /* Low three order bits used to be zero for all LPC filters.
           The new codes 1..4 and the precision field carry 1..32 bytes. */
        *header |= (uint8_t)(1 + (p->compact - 1) / 8);
        *out++ = (uint8_t)(p->shift | (p->warmup ? 16u : 0u) | (((p->compact - 1) & 7) << 5));
        memset(out, 0, TAP_PREFIX);
        memcpy(out, p->rc, p->compact);
        out += p->compact;
    } else if (p->order > MAX_ORDER) {
        unsigned saved = 16 - p->precision;
        *out++ = (uint8_t)(p->shift | (p->warmup ? 16u : 0u) | (saved << 5));
        unsigned pos = 0;
        memset(out, 0, TAP_PREFIX);
        for (unsigned i = 0; i < p->order; ++i) {
            uint32_t c = fold(p->coefficients[i]);
            uint8_t *dst = out + pos / 8;
            put32(dst, *dst | (c << (pos & 7)));
            pos += p->precision;
        }
        out += pos / 8;
    }
    if (n >= GROUP) {
        unsigned warmup = p->order > MAX_ORDER ? p->order : 0;
        unsigned budget = p->cost + (n + GROUP - 1) / GROUP;
        if (warmup)
            budget -= filter_cost(p);
        unsigned prefix = tap_prefix(p->compact ? p->compact : p->precision * warmup / 8);
        budget += prefix;
        uint8_t scales[ZVELL_BLOCK / SLICE + 1];
        unsigned minimum = 0;
        int search = !ZVELL_FAST && ZVELL_LAGS != 0 && warmup && n - warmup >= LAG_FRAMES;
        unsigned groups = choose_scales(data, n, warmup, scales, budget,
                                        search && ZVELL_LAGS >= 2 ? &minimum : NULL,
                                        &budget, (uint32_t *)scratch);
        /* Defer the ordinary packet only when its upper bound fits. */
        int defer = minimum != 0;
        uint8_t *encoded = NULL;
        if (groups && !defer)
            encoded = emit_ans(scratch, budget, data, n, warmup, header + 2, spill, scales, groups);
        if (defer || encoded) {
            unsigned bytes = defer ? budget : (unsigned)(scratch + budget - encoded);
            uint8_t taps[TAP_PREFIX] = {0};
            if (warmup) {
                memcpy(taps, header + 2, TAP_PREFIX);
                header[1] &= (uint8_t)~16u;
                out -= prefix;
                memmove(header + 2, header + 2 + prefix, (size_t)(out - (header + 2)));
            }
            if (encoded)
                memcpy(out, encoded, bytes);
            /* Compete for the same bytes. Never cascade both filters. */
            enum { PLAIN, DELAYED, LOCALLY_FILTERED } choice = PLAIN;
            if (search) {
                lag filter[LAG_COUNT];
                unsigned count = fit_lags(data + warmup, n - warmup, (int16_t *)scratch, filter);
                unsigned length = 2 * count;
                if (count && length < bytes) {
                    memcpy(filtered, data, n * sizeof *data);
                    apply_lags(filtered + warmup, n - warmup, bits, filter, count, 0);
                    unsigned limit = bytes - length;
                    encoded = pack_ans(scratch, limit, filtered, n, warmup, taps, spill);
                    if (encoded) {
                        choice = DELAYED;
                        for (unsigned j = 0; j < count; ++j) {
                            int w = filter[j].weight;
                            unsigned word = (filter[j].delay - 1) | ((w < 0) << 10) |
                                            ((abs(w) - 1) << 11) | ((j + 1 == count) << 15);
                            out[2 * j] = (uint8_t)word;
                            out[2 * j + 1] = (uint8_t)(word >> 8);
                        }
                        bytes = length + (unsigned)(scratch + limit - encoded);
                        memcpy(out + length, encoded, bytes - length);
                    }
                }
            }
            unsigned margin = ZVELL_LAGS == 3 ? n / SLICE : 0;
            if (!ZVELL_FAST && warmup && ZVELL_LAGS != 1) {
                uint8_t params[GROUPS * LOCAL_TAPS * 9 / 8 + 4] = {0};
                unsigned required = margin + (minimum > bytes ? minimum - bytes : 0);
                unsigned length = subtract_local(filtered, data, n, warmup, bits, params, required);
                if (length && length + margin < bytes) {
                    unsigned limit = bytes - length - margin;
                    encoded = pack_ans(scratch, limit, filtered, n, warmup, taps, spill);
                    if (encoded) {
                        choice = LOCALLY_FILTERED;
                        memcpy(out, params, length);
                        unsigned size = (unsigned)(scratch + limit - encoded);
                        memcpy(out + length, encoded, size);
                        bytes = length + size;
                    }
                }
            }
            /* Compare the cheaper filter with the plain stream only once.
               Local must beat both by more than its margin. The plain
               stream wins ties, and emit_ans requires a strict budget. */
            unsigned penalty = choice == LOCALLY_FILTERED ? margin : 0;
            if (defer && bytes + penalty >= minimum) {
                unsigned limit = bytes + penalty + (choice != PLAIN);
                encoded = emit_ans(scratch, limit, data, n, warmup, taps, spill, scales, groups);
                if (!encoded && choice == PLAIN)
                    return NULL;
                if (encoded) {
                    choice = PLAIN;
                    bytes = (unsigned)(scratch + limit - encoded);
                    memcpy(out, encoded, bytes);
                }
            }
            *header |= ANS;
            if (choice == LOCALLY_FILTERED)
                *header |= LOCAL;
            if (choice == DELAYED)
                header[1] |= 16;
            return out + bytes;
        }
    }
    unsigned end;
    int peak = INT_MIN;
    for (unsigned start = 0; start < n; start = end) {
        if (start) {
            int excess = 4 * (int)start - (int)(out - header);
            if (excess > peak)
                peak = excess;
        }
        end = group_end(start, n, p->warmup, SLICE);
        unsigned code = p->code[end == p->warmup ? GROUPS : start / GROUP];
        if (start % GROUP == 0 || start == p->warmup)
            *out++ = (uint8_t)code;
        unsigned k = code & 31;
        unsigned pos = 0;
        *out = 0;
        if (code >= SPLIT) {
            for (unsigned i = start; i < end; ++i) {
                uint32_t low = fold(data[i]) & ((1u << k) - 1);
                uint8_t *dst = out + pos / 8;
                put64(dst, *dst | ((uint64_t)low << (pos & 7)));
                pos += k;
            }
            for (unsigned i = start; i < end; ++i) {
                unsigned q = fold(data[i]) >> k;
                uint8_t *dst = out + pos / 8;
                put64(dst, *dst | (UINT64_C(1) << ((pos & 7) + q)));
                pos += q + 1;
            }
            out += (pos + 7) / 8;
            continue;
        }
        for (unsigned i = start; i < end; ++i) {
            uint32_t u = fold(data[i]);
            uint64_t word = u;
            unsigned length = k;
            if (code >= RICE) {
                unsigned q = u >> k;
                if (q < ESCAPE) {
                    unsigned low = u & ((1u << k) - 1);
                    word = (uint64_t)(1u | (low << 1)) << q;
                    length = q + 1 + k;
                } else {
                    word = (uint64_t)u << ESCAPE;
                    length = ESCAPE + RESIDUAL_BITS;
                }
            }
            uint8_t *dst = out + pos / 8;
            put64(dst, *dst | (word << (pos & 7)));
            pos += length;
        }
        out += (pos + 7) / 8;
    }
    *spill = peak == INT_MIN ? peak : peak + (int)(out - header) - 4 * (int)n;
    return out;
}

enum { LEFT, RIGHT, MID, SIDE };
static const uint8_t modes[][2] = {{LEFT, RIGHT}, {LEFT, SIDE}, {RIGHT, SIDE}, {MID, SIDE}};

static int32_t half(int32_t v)
{
    return (v - (int32_t)((uint32_t)v & 1)) / 2;
}

static uint32_t packet_crc(uint64_t position, const uint8_t *packet, unsigned bytes)
{
    uint8_t offset[8];
    put64(offset, position);
    return ~crc(crc(UINT32_MAX, offset, 8), packet, bytes);
}

#ifndef ZVELL_PARALLEL
static
#endif
unsigned zvell_packet(int32_t (*residual)[ZVELL_BLOCK], unsigned bits, uint64_t position,
                      const int32_t *left, const int32_t *right, unsigned n)
{
    if (!residual || !left || !right || !n || n > ZVELL_BLOCK ||
        (bits != 16 && bits != 24) || position >= (UINT64_C(1) << 36) - n)
        return 0;
    /* Mid and side use the future left and right residual planes. Process
       them first, then read left and right directly from the caller. */
    uint8_t *packet = (uint8_t *)(residual + 3);
    int32_t *mid = residual[LEFT], *side = residual[RIGHT];
    int32_t limit = 1 << (bits - 1);
#if defined(__aarch64__) && defined(__ARM_NEON)
    /* Bias signed samples into [0, 2*limit). Check all high bits together
       so the loop can vectorize. Unsigned arithmetic also covers bad PCM. */
    uint32_t invalid = 0;
    for (unsigned i = 0; i < n; ++i) {
        uint32_t l = (uint32_t)left[i], r = (uint32_t)right[i];
        invalid |= (l + (uint32_t)limit) | (r + (uint32_t)limit);
        mid[i] = half((int32_t)(l + r));
        side[i] = (int32_t)(l - r);
    }
    if (invalid >= 2u * (uint32_t)limit)
        return 0;
#else
    for (unsigned i = 0; i < n; ++i) {
        int32_t l = left[i], r = right[i];
        if (l < -limit || l >= limit || r < -limit || r >= limit)
            return 0;
        mid[i] = half(l + r);
        side[i] = l - r;
    }
#endif
    int32_t *scratch = residual[4];
    plan plans[4];
    unsigned mode = 0, best = UINT_MAX;
    cross_plan winner = {0};
    if (n >= GROUP) {
        /* Sample second differences to choose the pair before fitting LPC. */
        const int32_t *signals[] = {left, right, mid, side};
        double level[4];
        for (unsigned c = 0; c < 4; ++c) {
            const int32_t *x = signals[c];
            uint64_t sum = 1;
            for (unsigned i = 2; i < n; i += 4)
                sum += (unsigned)abs(x[i] - 2 * x[i - 1] + x[i - 2]);
            level[c] = (double)sum;
        }
        for (unsigned i = 1; i < 4; ++i)
            if (level[modes[i][0]] * level[modes[i][1]] <
                level[modes[mode][0]] * level[modes[mode][1]])
                mode = i;
        /* Side shares storage with right. Compute it before right. */
        for (unsigned j = 2; j; --j) {
            unsigned c = modes[mode][j - 1];
            plans[c] = choose_plan(signals[c], residual[c], scratch, n, bits);
        }
    } else {
        plans[MID] = choose_plan(mid, residual[MID], scratch, n, bits);
        plans[SIDE] = choose_plan(side, residual[SIDE], scratch, n, bits);
        plans[LEFT] = choose_plan(left, residual[LEFT], scratch, n, bits);
        plans[RIGHT] = choose_plan(right, residual[RIGHT], scratch, n, bits);
    }
    if (!ZVELL_FAST || n < GROUP) {
        /* Only the selected pair can use LPC. Keep both trials in unused
           planes until the winning groups are known. Short blocks skip LPC. */
        int32_t *filtered[2] = {scratch, residual[modes[mode][0] == MID ? RIGHT : MID]};
        unsigned last = n >= GROUP ? mode + 1 : 4;
        for (unsigned i = mode; i < last; ++i) {
            unsigned a = modes[i][0], b = modes[i][1];
            const int32_t *data[2] = {residual[a], residual[b]};
            const plan *p[2] = {&plans[a], &plans[b]};
            cross_plan trial = {0};
            unsigned cost = plans[a].cost + plans[b].cost;
            /* Short blocks skip cross prediction. Otherwise the fifth
               plane holds the folded group while both trials stay live. */
            int32_t *temp = residual[b == RIGHT ? SIDE : a == LEFT ? RIGHT : LEFT];
            cost -= try_cross(data, p, n, bits, filtered, temp, &trial);
            if (cost < best) {
                mode = i;
                best = cost;
                winner = trial;
            }
        }
        if (winner.direction) {
            unsigned ref = modes[mode][winner.direction - 1];
            unsigned target = modes[mode][2 - winner.direction];
            plans[target].cost = best - plans[ref].cost - (TAPS + 1);
            memcpy(plans[target].code, winner.codes, sizeof winner.codes);
            const int32_t *selected = filtered[winner.direction - 1];
            for (unsigned g = 0; g * GROUP < n; ++g) {
                if (!(winner.mask & (1u << g)))
                    continue;
                unsigned start = g * GROUP;
                unsigned end = group_end(start, n, 0, GROUP);
                memcpy(residual[target] + start, selected + start, (end - start) * sizeof *selected);
            }
        }
    }
    /* The packet reuses the side and scratch planes. Save side in an
       unused channel first, leaving one plane for the trial rANS stream. */
    unsigned first = modes[mode][0], second = modes[mode][1];
    int32_t *b = residual[second];
    if (second == SIDE)
        b = memcpy(residual[first == LEFT ? RIGHT : LEFT], b, n * sizeof *b);
    uint8_t *trial = (uint8_t *)residual[first == MID ? RIGHT : MID];
    uint8_t *end = packet + 5;
    packet[4] = (uint8_t)(mode | (winner.direction << 2));
    if (winner.direction) {
        *end++ = (uint8_t)winner.mask;
        for (unsigned j = 0; j < TAPS; ++j)
            *end++ = (uint8_t)fold(winner.weights[j]);
    }
    /* At each group boundary the unread suffix must fit behind the PCM
       already produced. The last eight bytes are reserved for safe loads. */
    int spill[2];
    /* The first channel fits in one plane. Use the other for filter
       trials, then reuse the consumed first channel for the second. */
    _Static_assert(MAX_PACKET / 2 + 16 <= ZVELL_BLOCK * sizeof(int32_t), "one channel");
    end = pack(end, residual[first], n, &plans[first], trial, residual[4], bits, spill);
    if (!end)
        return 0;
    uint8_t *middle = end;
    end = pack(end, b, n, &plans[second], trial, residual[first], bits, spill + 1);
    if (!end)
        return 0;
    int room = 8 * (ZVELL_BLOCK - (int)n) - 8;
    if (spill[1] > room ||
        (int)(end - middle) - 4 * (int)n + (spill[0] > 0 ? spill[0] : 0) > room) {
        packet[4] = 255;
        end = packet + 5;
        unsigned step = bits / 8;
        for (unsigned i = 0; i < n; ++i) {
            put32(end, (uint32_t)left[i]);
            end += step;
            put32(end, (uint32_t)right[i]);
            end += step;
        }
    }
    unsigned bytes = (unsigned)(end - packet);
    put32(packet, n | (bytes << 16));
    put32(end, packet_crc(position, packet, bytes));
    return bytes + 4;
}

#ifndef ZVELL_PARALLEL
static
#endif
int zvell_append(zvell_stream *s, const void *packet, unsigned bytes, unsigned n)
{
    if (!s || !s->writing || s->failed)
        return 0;
    if (!packet || bytes < 13 || bytes > MAX_PACKET || !n || n > ZVELL_BLOCK ||
        s->position + n >= (UINT64_C(1) << 36) ||
        fwrite(packet, 1, bytes, s->file) != bytes) {
        s->failed = 1;
        return 0;
    }
    s->position += n;
    return 1;
}

int zvell_write(zvell_stream *s, const int32_t *left, const int32_t *right, unsigned n)
{
    if (!s || !s->writing || s->failed)
        return 0;
    unsigned bytes = zvell_packet(s->samples, s->info.bits, s->position, left, right, n);
    return zvell_append(s, s->packet, bytes, n);
}

static unsigned zeros64(uint64_t word)
{
#if defined(__GNUC__) || defined(__clang__)
    return (unsigned)__builtin_ctzll(word);
#else
    return (uint32_t)word ? zeros((uint32_t)word) : 32 + zeros((uint32_t)(word >> 32));
#endif
}

static unsigned split_rice(const uint8_t *src, unsigned available, unsigned k,
                           int32_t *data, unsigned count)
{
    unsigned pos = k * count;
    if (pos + count > available)
        return UINT_MAX;
    uint32_t mask = (1u << k) - 1;
    unsigned i = 0;
#if defined(__aarch64__) && defined(__ARM_NEON) && defined(__AARCH64EL__)
    /* Each group of eight starts at a byte boundary. Select the bytes
       containing the low bits of four adjacent residuals per table lookup.
       A 16-byte load needs eight bytes of input plus the packet padding. */
    uint32x4_t offsets = vmulq_n_u32((uint32x4_t){0,1,2,3}, k);
    uint32x4_t indexes[2];
    int32x4_t shifts[2];
    for (unsigned j = 0; j < 2; ++j) {
        uint32x4_t first = vshrq_n_u32(offsets, 3);
        indexes[j] = vmlaq_n_u32(vdupq_n_u32(0x03020100), first, 0x01010101);
        shifts[j] = vnegq_s32(vreinterpretq_s32_u32(vandq_u32(offsets, vdupq_n_u32(7))));
        offsets = vaddq_u32(offsets, vdupq_n_u32((4 * k) & 7));
    }
    while (i + 8 <= count && pos < available && i * k + (k / 2) * 8 + 64 <= available) {
        uint64_t word = get64(src + pos / 8) >> (pos & 7);
        word |= UINT64_C(255) << UNARY_BITS;
        unsigned prev = 0;
        for (unsigned j = 0; j < 2; ++j) {
            uint8x16_t bytes = vld1q_u8(src + i * k / 8 + j * (k / 2));
            uint8x16_t fields = vqtbl1q_u8(bytes, vreinterpretq_u8_u32(indexes[j]));
            uint32x4_t low = vshlq_u32(vreinterpretq_u32_u8(fields), shifts[j]);
            uint32_t high[4];
            for (unsigned t = 0; t < 4; ++t) {
                unsigned next = zeros64(word);
                word &= word - 1;
                high[t] = next - prev;
                prev = next + 1;
            }
            uint32x4_t u = vorrq_u32(vandq_u32(low, vdupq_n_u32(mask)),
                                     vshlq_u32(vld1q_u32(high), vdupq_n_s32((int)k)));
            int32x4_t sign = vnegq_s32(vreinterpretq_s32_u32(vandq_u32(u, vdupq_n_u32(1))));
            vst1q_s32(data + i + 4 * j, veorq_s32(sign, vreinterpretq_s32_u32(vshrq_n_u32(u, 1))));
        }
        if (prev > UNARY_BITS)
            break;
        pos += prev;
        i += 8;
    }
#else
    while (i + 8 <= count && pos < available) {
        uint64_t word = get64(src + pos / 8) >> (pos & 7);
        /* Sentinel ones guarantee defined ctz even on a short final word. */
        word |= UINT64_C(255) << UNARY_BITS;
        unsigned prev = 0;
        for (unsigned j = 0; j < 8; ++j) {
            unsigned next = zeros64(word);
            word &= word - 1;
            unsigned low_pos = (i + j) * k;
            unsigned low = get32(src + low_pos / 8) >> (low_pos & 7);
            data[i + j] = unfold(((next - prev) << k) | (low & mask));
            prev = next + 1;
        }
        /* A sentinel was consumed. Redo this batch one value at a time. */
        if (prev > UNARY_BITS)
            break;
        pos += prev;
        i += 8;
    }
#endif
    for (; i < count; ++i) {
        if (pos >= available)
            return UINT_MAX;
        uint64_t word = get64(src + pos / 8) >> (pos & 7);
        unsigned q = zeros64(word | (UINT64_C(1) << UNARY_BITS));
        if (q == UNARY_BITS)
            return UINT_MAX;
        unsigned low = get32(src + i * k / 8) >> (i * k & 7);
        data[i] = unfold((q << k) | (low & mask));
        pos += q + 1;
    }
    return pos;
}

/* One read-only entry for the first slot in each group of four.
   A bin starting inside an interval of cumulative[] stores its frequency,
   five symbol bits and the low eleven bits of the interval start. Even the
   widest interval plus three slots is shorter than 2048. */
typedef struct { uint16_t frequency, symbol_start; } ans_bin;

/* Expand runs at compile time. BIN_N(q, lo, hi) covers N consecutive
   multiples of four in [lo, hi). No per-stream initialization. */
/* A zero frequency sends literals to the scalar CDF lookup. */
#if defined(__aarch64__) || defined(ZVELL_X86_BMI2)
#define BIN_1(q, lo, hi) {(q) == LITERAL ? 0 : (hi) - (lo), ((q) << 11) | ((lo) & 2047)}
#else
#define BIN_1(q, lo, hi) {(hi) - (lo), ((q) << 11) | ((lo) & 2047)}
#endif
#define BIN_2(...) BIN_1(__VA_ARGS__), BIN_1(__VA_ARGS__)
#define BIN_4(...) BIN_2(__VA_ARGS__), BIN_2(__VA_ARGS__)
#define BIN_8(...) BIN_4(__VA_ARGS__), BIN_4(__VA_ARGS__)
#define BIN_16(...) BIN_8(__VA_ARGS__), BIN_8(__VA_ARGS__)
#define BIN_32(...) BIN_16(__VA_ARGS__), BIN_16(__VA_ARGS__)
#define BIN_64(...) BIN_32(__VA_ARGS__), BIN_32(__VA_ARGS__)
#define BIN_128(...) BIN_64(__VA_ARGS__), BIN_64(__VA_ARGS__)
static const ans_bin ans_lookup[4][1 << (ANS_BITS - 2)] = {
    {
        BIN_128(0, 0, 600), BIN_16(0, 0, 600), BIN_4(0, 0, 600), BIN_2(0, 0, 600),
        BIN_128(1, 600, 1169), BIN_8(1, 600, 1169), BIN_4(1, 600, 1169), BIN_2(1, 600, 1169),
        BIN_1(1, 600, 1169),
        BIN_128(2, 1169, 1693), BIN_2(2, 1169, 1693), BIN_1(2, 1169, 1693),
        BIN_64(3, 1693, 2165), BIN_32(3, 1693, 2165), BIN_16(3, 1693, 2165), BIN_4(3, 1693, 2165),
        BIN_2(3, 1693, 2165),
        BIN_64(4, 2165, 2578), BIN_32(4, 2165, 2578), BIN_4(4, 2165, 2578), BIN_2(4, 2165, 2578),
        BIN_1(4, 2165, 2578),
        BIN_64(5, 2578, 2929), BIN_16(5, 2578, 2929), BIN_8(5, 2578, 2929),
        BIN_64(6, 2929, 3219), BIN_8(6, 2929, 3219),
        BIN_32(7, 3219, 3451), BIN_16(7, 3219, 3451), BIN_8(7, 3219, 3451), BIN_2(7, 3219, 3451),
        BIN_32(8, 3451, 3633), BIN_8(8, 3451, 3633), BIN_4(8, 3451, 3633), BIN_2(8, 3451, 3633),
        BIN_32(9, 3633, 3771), BIN_2(9, 3633, 3771),
        BIN_16(10, 3771, 3872), BIN_8(10, 3771, 3872), BIN_1(10, 3771, 3872),
        BIN_16(11, 3872, 3945), BIN_2(11, 3872, 3945), BIN_1(11, 3872, 3945),
        BIN_8(12, 3945, 3995), BIN_4(12, 3945, 3995),
        BIN_8(13, 3995, 4030), BIN_1(13, 3995, 4030),
        BIN_4(14, 4030, 4053), BIN_2(14, 4030, 4053),
        BIN_2(15, 4053, 4068), BIN_1(15, 4053, 4068),
        BIN_2(16, 4068, 4077), BIN_1(16, 4068, 4077),
        BIN_1(17, 4077, 4082),
        BIN_1(20, 4084, 4085),
        BIN_1(24, 4088, 4089),
        BIN_1(28, 4092, 4093),
    },
    {
        BIN_64(0, 0, 493), BIN_32(0, 0, 493), BIN_16(0, 0, 493), BIN_8(0, 0, 493), BIN_4(0, 0, 493),
        BIN_64(1, 493, 966), BIN_32(1, 493, 966), BIN_16(1, 493, 966), BIN_4(1, 493, 966),
        BIN_2(1, 493, 966),
        BIN_64(2, 966, 1413), BIN_32(2, 966, 1413), BIN_16(2, 966, 1413),
        BIN_64(3, 1413, 1827), BIN_32(3, 1413, 1827), BIN_4(3, 1413, 1827), BIN_2(3, 1413, 1827),
        BIN_1(3, 1413, 1827),
        BIN_64(4, 1827, 2205), BIN_16(4, 1827, 2205), BIN_8(4, 1827, 2205), BIN_4(4, 1827, 2205),
        BIN_2(4, 1827, 2205), BIN_1(4, 1827, 2205),
        BIN_64(5, 2205, 2543), BIN_16(5, 2205, 2543), BIN_4(5, 2205, 2543),
        BIN_64(6, 2543, 2839), BIN_8(6, 2543, 2839), BIN_2(6, 2543, 2839),
        BIN_64(7, 2839, 3094),
        BIN_32(8, 3094, 3310), BIN_16(8, 3094, 3310), BIN_4(8, 3094, 3310), BIN_2(8, 3094, 3310),
        BIN_32(9, 3310, 3488), BIN_8(9, 3310, 3488), BIN_4(9, 3310, 3488),
        BIN_32(10, 3488, 3633), BIN_4(10, 3488, 3633), BIN_1(10, 3488, 3633),
        BIN_16(11, 3633, 3749), BIN_8(11, 3633, 3749), BIN_4(11, 3633, 3749), BIN_1(11, 3633, 3749),
        BIN_16(12, 3749, 3839), BIN_4(12, 3749, 3839), BIN_2(12, 3749, 3839),
        BIN_16(13, 3839, 3908), BIN_1(13, 3839, 3908),
        BIN_8(14, 3908, 3960), BIN_4(14, 3908, 3960), BIN_1(14, 3908, 3960),
        BIN_8(15, 3960, 3999), BIN_2(15, 3960, 3999),
        BIN_4(16, 3999, 4027), BIN_2(16, 3999, 4027), BIN_1(16, 3999, 4027),
        BIN_4(17, 4027, 4047), BIN_1(17, 4027, 4047),
        BIN_4(18, 4047, 4062),
        BIN_2(19, 4062, 4072),
        BIN_2(20, 4072, 4078),
        BIN_1(21, 4078, 4083),
        BIN_1(22, 4083, 4087),
        BIN_1(24, 4088, 4089),
        BIN_1(28, 4092, 4093),
    },
    {
        BIN_64(0, 0, 419), BIN_32(0, 0, 419), BIN_8(0, 0, 419), BIN_1(0, 0, 419),
        BIN_64(1, 419, 823), BIN_32(1, 419, 823), BIN_4(1, 419, 823), BIN_1(1, 419, 823),
        BIN_64(2, 823, 1211), BIN_32(2, 823, 1211), BIN_1(2, 823, 1211),
        BIN_64(3, 1211, 1576), BIN_16(3, 1211, 1576), BIN_8(3, 1211, 1576), BIN_2(3, 1211, 1576),
        BIN_1(3, 1211, 1576),
        BIN_64(4, 1576, 1918), BIN_16(4, 1576, 1918), BIN_4(4, 1576, 1918), BIN_2(4, 1576, 1918),
        BIN_64(5, 1918, 2232), BIN_8(5, 1918, 2232), BIN_4(5, 1918, 2232), BIN_2(5, 1918, 2232),
        BIN_64(6, 2232, 2518), BIN_8(6, 2232, 2518),
        BIN_64(7, 2518, 2774),
        BIN_32(8, 2774, 3001), BIN_16(8, 2774, 3001), BIN_8(8, 2774, 3001), BIN_1(8, 2774, 3001),
        BIN_32(9, 3001, 3198), BIN_16(9, 3001, 3198), BIN_1(9, 3001, 3198),
        BIN_32(10, 3198, 3368), BIN_8(10, 3198, 3368), BIN_2(10, 3198, 3368),
        BIN_32(11, 3368, 3513), BIN_4(11, 3368, 3513), BIN_1(11, 3368, 3513),
        BIN_16(12, 3513, 3633), BIN_8(12, 3513, 3633), BIN_4(12, 3513, 3633), BIN_2(12, 3513, 3633),
        BIN_16(13, 3633, 3733), BIN_8(13, 3633, 3733), BIN_1(13, 3633, 3733),
        BIN_16(14, 3733, 3813), BIN_4(14, 3733, 3813),
        BIN_16(15, 3813, 3878),
        BIN_8(16, 3878, 3930), BIN_4(16, 3878, 3930), BIN_1(16, 3878, 3930),
        BIN_8(17, 3930, 3970), BIN_2(17, 3930, 3970),
        BIN_8(18, 3970, 4001),
        BIN_4(19, 4001, 4025), BIN_2(19, 4001, 4025),
        BIN_4(20, 4025, 4043),
        BIN_4(21, 4043, 4057),
        BIN_2(22, 4057, 4067),
        BIN_2(23, 4067, 4074),
        BIN_1(24, 4074, 4079),
        BIN_1(25, 4079, 4083),
        BIN_1(26, 4083, 4086),
        BIN_1(28, 4088, 4090),
        BIN_1(31, 4092, 4096),
    },
    {
        BIN_64(0, 0, 363), BIN_16(0, 0, 363), BIN_8(0, 0, 363), BIN_2(0, 0, 363), BIN_1(0, 0, 363),
        BIN_64(1, 363, 717), BIN_16(1, 363, 717), BIN_8(1, 363, 717), BIN_1(1, 363, 717),
        BIN_64(2, 717, 1058), BIN_16(2, 717, 1058), BIN_4(2, 717, 1058), BIN_1(2, 717, 1058),
        BIN_64(3, 1058, 1384), BIN_16(3, 1058, 1384), BIN_1(3, 1058, 1384),
        BIN_64(4, 1384, 1693), BIN_8(4, 1384, 1693), BIN_4(4, 1384, 1693), BIN_2(4, 1384, 1693),
        BIN_64(5, 1693, 1983), BIN_8(5, 1693, 1983),
        BIN_64(6, 1983, 2252), BIN_2(6, 1983, 2252), BIN_1(6, 1983, 2252),
        BIN_32(7, 2252, 2500), BIN_16(7, 2252, 2500), BIN_8(7, 2252, 2500), BIN_4(7, 2252, 2500),
        BIN_2(7, 2252, 2500),
        BIN_32(8, 2500, 2725), BIN_16(8, 2500, 2725), BIN_8(8, 2500, 2725), BIN_1(8, 2500, 2725),
        BIN_32(9, 2725, 2929), BIN_16(9, 2725, 2929), BIN_2(9, 2725, 2929), BIN_1(9, 2725, 2929),
        BIN_32(10, 2929, 3110), BIN_8(10, 2929, 3110), BIN_4(10, 2929, 3110), BIN_1(10, 2929, 3110),
        BIN_32(11, 3110, 3270), BIN_8(11, 3110, 3270),
        BIN_32(12, 3270, 3409), BIN_2(12, 3270, 3409), BIN_1(12, 3270, 3409),
        BIN_16(13, 3409, 3530), BIN_8(13, 3409, 3530), BIN_4(13, 3409, 3530), BIN_2(13, 3409, 3530),
        BIN_16(14, 3530, 3633), BIN_8(14, 3530, 3633), BIN_2(14, 3530, 3633),
        BIN_16(15, 3633, 3720), BIN_4(15, 3633, 3720), BIN_1(15, 3633, 3720),
        BIN_16(16, 3720, 3794), BIN_2(16, 3720, 3794), BIN_1(16, 3720, 3794),
        BIN_8(17, 3794, 3854), BIN_4(17, 3794, 3854), BIN_2(17, 3794, 3854), BIN_1(17, 3794, 3854),
        BIN_8(18, 3854, 3904), BIN_4(18, 3854, 3904),
        BIN_8(19, 3904, 3945), BIN_2(19, 3904, 3945), BIN_1(19, 3904, 3945),
        BIN_8(20, 3945, 3977),
        BIN_4(21, 3977, 4003), BIN_2(21, 3977, 4003),
        BIN_4(22, 4003, 4024), BIN_1(22, 4003, 4024),
        BIN_4(23, 4024, 4040),
        BIN_4(24, 4040, 4053),
        BIN_2(25, 4053, 4062),
        BIN_2(26, 4062, 4070),
        BIN_1(27, 4070, 4076),
        BIN_1(28, 4076, 4080),
        BIN_1(29, 4080, 4083),
        BIN_1(30, 4083, 4086),
        BIN_2(31, 4086, 4096),
    },
};
#undef BIN_128
#undef BIN_64
#undef BIN_32
#undef BIN_16
#undef BIN_8
#undef BIN_4
#undef BIN_2
#undef BIN_1

typedef struct {
    const uint8_t *end;
    int32_t *work;
    unsigned allow_rc;
} payload;

/* PCM expands towards the packet at its far end. Stage only groups
   that would overwrite their own input while being decoded. */
static int32_t *group_output(payload *in, const uint8_t *src, int32_t *dest, unsigned count)
{
    if (src < (uint8_t *)(dest + count))
        return in->work;
    return dest;
}

static const uint8_t *commit_group(payload *in, const uint8_t *src, int32_t *dest, unsigned count)
{
    if (src < in->end && src < (uint8_t *)(dest + count))
        return NULL;
    memcpy(dest, in->work, count * sizeof *dest);
    return src;
}

static const uint8_t *unpack_ans(const uint8_t *src, payload *in, int32_t *data,
                                 unsigned n, unsigned warmup, unsigned version,
                                 uint8_t *taps)
{
    const uint8_t *end = in->end;
    const uint64_t lower = UINT64_C(1) << STATE_BITS;
    if (end - src < 13)
        return NULL;
    uint64_t state = get64(src) & (lower * 256 - 1), next = get64(src + 5) >> 12;
    unsigned span = version < 5 ? ANS_GROUP_V4 : SLICE;
    unsigned param = 0;
    src += 13;
    if (state < lower || next < lower)
        return NULL;
    unsigned stop;
    for (unsigned start = 0; start < n; start = stop) {
        stop = group_end(start, n, warmup, span);
        if (version < 5) {
            if (src == end)
                return NULL;
            param = *src++;
        } else {
            if (!(state & 1)) {
                state >>= 1;
            } else if (!(state & 2)) {
                param += (state & 4) ? -1 : 1;
                state >>= 3;
            } else if (!(state & 4)) {
                param += (state & 8) ? -2 : 2;
                state >>= 4;
            } else {
                param = (state >> 3) & 127;
                state >>= 10;
            }
            while (state < lower) {
                if (src == end)
                    return NULL;
                state = (state << 8) | *src++;
            }
        }
        unsigned k = param >> 2;
        if (k > RESIDUAL_BITS - 3)
            return NULL;
        const ans_bin *row = ans_lookup[param & 3];
        const uint16_t *cdf = cumulative[param & 3];
        unsigned count = stop - start;
        int32_t *out = group_output(in, src, data + start, count);
        for (unsigned i = 0; i < count; ++i) {
#if (defined(__aarch64__) || defined(ZVELL_X86_BMI2)) && (defined(__GNUC__) || defined(__clang__))
            /* Each lane loses at most ANS_BITS + k bits. Up to 32 per
               lane, both refills fit in one word. Leave boundaries,
               literals, wider scales and the short tail to the scalar loop. */
            unsigned available = (unsigned)(end - src) / 4;
            unsigned pairs = (available < count - i ? available : count - i) / 2;
            while (k <= 32 - ANS_BITS && pairs) {
                --pairs;
                uint64_t first = __builtin_bswap64(get64(src));
                unsigned a = state & ((1u << ANS_BITS) - 1);
                unsigned b = next & ((1u << ANS_BITS) - 1);
                ans_bin x = row[a >> 2], y = row[b >> 2];
                uint64_t ax = (a - x.symbol_start) & 2047;
                uint64_t by = (b - y.symbol_start) & 2047;
                unsigned qx = x.symbol_start >> 11, qy = y.symbol_start >> 11;
                if ((ax >= x.frequency) | (by >= y.frequency))
                    break;
                uint64_t s = (state >> ANS_BITS) * x.frequency + ax;
                uint64_t t = (next >> ANS_BITS) * y.frequency + by;
#if defined(ZVELL_X86_BMI2)
                uint32_t u = (uint32_t)_bzhi_u64(s, k) | (qx << k);
                uint32_t v = (uint32_t)_bzhi_u64(t, k) | (qy << k);
                /* Both states retain at least 12 bits after the shift.
                   Count leading zeros before shifting to overlap the work. */
                unsigned l = ((unsigned)__builtin_clzll(s) + k - (64 - STATE_BITS - 8)) & ~7u;
                unsigned r = ((unsigned)__builtin_clzll(t) + k - (64 - STATE_BITS - 8)) & ~7u;
                s >>= k;
                t >>= k;
#else
                uint32_t mask = (1u << k) - 1;
                uint32_t u = ((uint32_t)s & mask) | (qx << k);
                uint32_t v = ((uint32_t)t & mask) | (qy << k);
                s >>= k;
                t >>= k;
                unsigned l = ((unsigned)__builtin_clzll(s) - (64 - STATE_BITS - 8)) & ~7u;
                unsigned r = ((unsigned)__builtin_clzll(t) - (64 - STATE_BITS - 8)) & ~7u;
#endif
                unsigned bytes = (l + r) / 8;
                uint64_t second = first << l;
                state = (s << l) | ((first >> 8) >> (56 - l));
                next = (t << r) | ((second >> 8) >> (56 - r));
                src += bytes;
                int32_t *p = out + i;
                p[0] = unfold(u);
                p[1] = unfold(v);
                i += 2;
            }
            if (i == count)
                break;
#endif
            unsigned slot = state & ((1u << ANS_BITS) - 1);
            ans_bin bin = row[slot >> 2];
            unsigned q = bin.symbol_start >> 11;
            unsigned freq = bin.frequency;
            unsigned offset = (slot - bin.symbol_start) & 2047;
            /* A boundary inside this bin may skip several rare symbols. */
            if (offset >= freq) {
                while (cdf[q + 1] <= slot)
                    ++q;
                freq = cdf[q + 1] - cdf[q];
                offset = slot - cdf[q];
            }
            state = (state >> ANS_BITS) * freq + offset;
            unsigned raw = q == LITERAL ? RESIDUAL_BITS : k;
            uint32_t u = (uint32_t)state & ((1u << raw) - 1);
            if (q != LITERAL) {
                u |= q << k;
                if (u >= (1u << RESIDUAL_BITS))
                    return NULL;
            } else if ((u >> k) < LITERAL) {
                return NULL;
            }
            out[i] = unfold(u);
            state >>= raw;
#if defined(__GNUC__) || defined(__clang__)
            /* At least three state bits survive the largest literal. */
            unsigned shift = ((unsigned)__builtin_clzll(state) - (64 - STATE_BITS - 8)) & ~7u;
            unsigned bytes = shift / 8;
            if ((size_t)(end - src) < bytes)
                return NULL;
            uint64_t word = __builtin_bswap64(get64(src));
            state = (state << shift) | ((word >> 8) >> (56 - shift));
            src += bytes;
#else
            while (state < lower) {
                if (src == end)
                    return NULL;
                state = (state << 8) | *src++;
            }
#endif
            /* Alternate lanes without indexing a state array. */
            uint64_t decoded = state;
            state = next;
            next = decoded;
        }
        if (out == in->work) {
            src = commit_group(in, src, data + start, count);
            if (!src)
                return NULL;
            end = in->end;
        }
    }
    if (version < 5 || !warmup)
        return state == lower && next == lower ? src : NULL;
    if (state >= 2 * lower || next >= 2 * lower)
        return NULL;
    /* Odd frame counts leave lane 1 first. */
    uint64_t first = n & 1 ? next : state;
    uint64_t second = n & 1 ? state : next;
    /* Overlap byte 7 so the final word ends exactly at byte 11. */
    put64(taps, (first - lower) | (second << STATE_BITS));
    put32(taps + 7, (uint32_t)(second >> 12));
    return src;
}

/* Unary magnitude, a sign bit for nonzero taps, then zero byte padding.
   Read the filters before overlapping PCM writes can displace the packet. */
static const uint8_t *unpack_local(const uint8_t *src, payload *in, int32_t *data,
                                   unsigned n, unsigned order, unsigned bits, unsigned version,
                                   uint8_t *taps)
{
    unsigned groups = (n + GROUP - 1) / GROUP;
    int8_t weights[GROUPS][LOCAL_TAPS];
    unsigned pos = 0;
    for (unsigned g = 0; g < groups; ++g) {
        for (unsigned j = 0; j < LOCAL_TAPS; ++j) {
            if (pos / 8 >= (size_t)(in->end - src))
                return NULL;
            unsigned word = get32(src + pos / 8) >> (pos & 7);
            unsigned magnitude = zeros(word | 256u);
            if (magnitude > 7)
                return NULL;
            pos += magnitude + 1 + (magnitude != 0);
            int sign = (word >> (magnitude + 1)) & 1 ? -1 : 1;
            weights[g][j] = (int8_t)(sign * (int)magnitude);
        }
    }
    unsigned bytes = (pos + 7) / 8;
    if (bytes > (size_t)(in->end - src) || ((pos & 7) && (src[bytes - 1] >> (pos & 7))))
        return NULL;
    src = unpack_ans(src + bytes, in, data, n, order, version, taps);
    if (!src)
        return NULL;
    for (unsigned g = 0; g < groups; ++g) {
        if (!get64((const uint8_t *)weights[g]))
            continue;
        unsigned start = g ? g * GROUP : order + LOCAL_TAPS;
        unsigned end = group_end(g * GROUP, n, 0, GROUP);
        int32_t coefficients[LOCAL_TAPS];
        for (unsigned j = 0; j < LOCAL_TAPS; ++j)
            coefficients[j] = weights[g][j];
        restore_lpc(data + start - LOCAL_TAPS, end - start + LOCAL_TAPS,
                    coefficients, LOCAL_TAPS, 3, bits);
    }
    return src;
}

/* The packet has eight readable padding bytes. Check the cursor before each
   load and reject non-zero alignment bits and truncated final codes. */
static const uint8_t *unpack_lags(const uint8_t *src, payload *in, int32_t *data,
                                  unsigned n, unsigned order, unsigned bits, unsigned version,
                                  uint8_t *taps)
{
    if (n - order < LAG_FRAMES)
        return NULL;
    lag filter[LAG_COUNT];
    unsigned count = 0, word;
    do {
        if (count == LAG_COUNT || in->end - src < 2)
            return NULL;
        word = src[0] | (unsigned)src[1] << 8;
        src += 2;
        unsigned d = 1 + (word & 1023);
        if (d < LAG_MIN)
            return NULL;
        for (unsigned j = 0; j < count; ++j)
            if (filter[j].delay == d)
                return NULL;
        int w = 1 + ((word >> 11) & 15);
        filter[count++] = (lag){d, word & 1024 ? -w : w};
    } while (!(word & 32768));
    src = unpack_ans(src, in, data, n, order, version, taps);
    if (src)
        apply_lags(data + order, n - order, bits, filter, count, 1);
    return src;
}

static const uint8_t *unpack(const uint8_t *src, payload *in, int32_t *data,
                             unsigned n, unsigned version, unsigned bits, plan *p)
{
    const uint8_t *end = in->end;
    if (src >= end)
        return NULL;
    unsigned order = *src++;
    unsigned ans = order & ANS;
    unsigned local = order & LOCAL;
    order &= ~(ANS | LOCAL);
    unsigned compact = order > MAX_ORDER ? (order & 7) : 0;
    if (compact) {
        if (!in->allow_rc || order < 8 || compact > 4)
            return NULL;
        order -= compact;
    }
    if (local && (version < 6 || !ans || order <= MAX_ORDER))
        return NULL;
    if (order >= n || (ans && (version < 4 || n < GROUP)))
        return NULL;
    if (order > MAX_ORDER && (version == 1 ? order != 24 : (order > LPC || order % 8)))
        return NULL;
    unsigned warmup = 0, precision = 0, bytes = 0;
    uint8_t taps[2 * LPC + 4] = {0};
    p->order = order;
    p->shift = 0;
    if (order > MAX_ORDER) {
        if (src == end || (version < 4 && *src > (version == 1 ? 15 : 31)))
            return NULL;
        precision = 16 - (*src >> 5);
        warmup = (*src & 16) ? order : 0;
        p->shift = *src++ & 15;
        bytes = compact ? 1 + (compact - 1) * 8 + (16 - precision) : precision * order / 8;
        if (compact && bytes >= 2 * order)
            return NULL;
        unsigned prefix = ans && version >= 5 ? tap_prefix(bytes) : 0;
        if ((size_t)(end - src) < bytes - prefix)
            return NULL;
        memcpy(taps + prefix, src, bytes - prefix);
        src += bytes - prefix;
    }
    if (ans) {
        /* In rANS the Rice warmup bit was reserved. It now selects delays. */
        if (warmup) {
            if (!ZVELL_LAGS || local)
                return NULL;
            src = unpack_lags(src, in, data, n, order, bits, version, taps);
        } else if (local)
            src = unpack_local(src, in, data, n, order, bits, version, taps);
        else
            src = unpack_ans(src, in, data, n, order > MAX_ORDER ? order : 0, version, taps);
        if (!src)
            return NULL;
        /* Short filters leave zero padding in the terminal states. */
        for (unsigned i = bytes; i < TAP_PREFIX; ++i)
            if (taps[i])
                return NULL;
    }
    if (compact) {
        if (!expand_rc(p, taps, bytes))
            return NULL;
    } else if (order > MAX_ORDER) {
        for (unsigned i = 0; i < order; ++i) {
            unsigned pos = i * precision;
            uint32_t v = get32(taps + pos / 8) >> (pos & 7);
            p->coefficients[i] = unfold(v & ((1u << precision) - 1));
        }
    }
    if (ans)
        return src;
    /* v5 keeps one Rice parameter per group, but resets the bit cursor
       every 128 samples to bound the scratch space for overlapping input. */
    unsigned stop, code = 0;
    for (unsigned start = 0; start < n; start = stop) {
        stop = group_end(start, n, warmup, version < 5 ? GROUP : SLICE);
        if (start % GROUP == 0 || start == warmup) {
            if (src >= end)
                return NULL;
            code = *src++;
        }
        unsigned k = code & 31;
        if (k > RESIDUAL_BITS || (code >= SPLIT && (version == 1 || code > SPLIT + MAX_LOW)))
            return NULL;
        unsigned pos = 0;
        unsigned available = (unsigned)(end - src) * 8;
        uint32_t mask = (1u << k) - 1;
        unsigned count = stop - start;
        int32_t *out = group_output(in, src, data + start, count);
        if (code >= SPLIT) {
            pos = split_rice(src, available, k, out, count);
        } else {
            for (unsigned j = 0; j < count; ++j) {
                if (pos > available)
                    return NULL;
                uint64_t word = get64(src + pos / 8) >> (pos & 7);
                uint32_t u = (uint32_t)word & mask;
                if (code >= RICE) {
                    unsigned q = zeros((uint32_t)word | (1u << ESCAPE));
                    if (q == ESCAPE) {
                        u = (uint32_t)(word >> ESCAPE) & ((1u << RESIDUAL_BITS) - 1);
                        pos += ESCAPE + RESIDUAL_BITS;
                    } else {
                        if (q > ((1u << RESIDUAL_BITS) - 1) >> k)
                            return NULL;
                        u = (q << k) | ((uint32_t)(word >> (q + 1)) & mask);
                        pos += q + 1 + k;
                    }
                } else {
                    pos += k;
                }
                out[j] = unfold(u);
            }
        }
        if (pos > available || ((pos & 7) && (src[pos / 8] >> (pos & 7))))
            return NULL;
        src += (pos + 7) / 8;
        if (out == in->work) {
            src = commit_group(in, src, data + start, count);
            if (!src)
                return NULL;
            end = in->end;
        }
    }
    return src;
}

static int restore(int32_t *data, unsigned n, const plan *p, unsigned version, unsigned bits)
{
    unsigned order = p->order, shift = p->shift;
    const int32_t *coefficients = p->coefficients;
    if (order > MAX_ORDER) {
        int64_t sum = 0;
        for (unsigned i = 0; i < order; ++i) {
            sum += data[i];
            if (sum < -16777216 || sum >= 16777216)
                return 0;
            data[i] = (int32_t)sum;
        }
        if (version == 1) {
            restore_v1(data, n, coefficients, shift);
        } else {
            switch (order) {
            case 8: restore_lpc(data, n, coefficients, 8, shift, bits); break;
            case 16: restore_lpc(data, n, coefficients, 16, shift, bits); break;
            case 24: restore_lpc(data, n, coefficients, 24, shift, bits); break;
            case 32: restore_lpc(data, n, coefficients, 32, shift, bits); break;
            }
        }
        return 1;
    }
    while (order) {
        int64_t limit = INT64_C(1) << (23 + order);
        int64_t sum = 0;
        for (unsigned i = 0; i < n; ++i) {
            sum += data[i];
            if (sum < -limit || sum >= limit)
                return 0;
            data[i] = (int32_t)sum;
        }
        --order;
    }
    return 1;
}

INLINE uint32_t stereo(const int32_t *a, const int32_t *b, int32_t *restrict pcm,
                       unsigned n, unsigned mode, uint32_t limit)
{
    /* The shifted valid range is [0, 2 * limit). Accumulate any high
       bits across the block so the stereo loop can be vectorized. */
    uint32_t range = 0;
    for (unsigned i = 0; i < n; ++i) {
        int32_t l = a[i], r = b[i];
        if (mode == 1)
            r = l - b[i];
        else if (mode == 2) {
            r = a[i];
            l = r + b[i];
        } else if (mode == 3) {
            r = a[i] - half(b[i]);
            l = r + b[i];
        }
        range |= ((uint32_t)l + limit) | ((uint32_t)r + limit);
        pcm[2 * i] = l;
        pcm[2 * i + 1] = r;
    }
    return range;
}

/* Split [A0 A1 B0 B1] into [A0 B0 A1 B1] in place. Small runs limit
   the amount of PCM we have to slide with a single slice of scratch. */
static unsigned pair_planes(int32_t *pcm, unsigned n, int32_t *work)
{
#if defined(__aarch64__) || defined(ZVELL_X86_BMI2)
    /* In whole slices the two planes fit a single visited mask. Rotate
       each cycle in place, keeping just one slice in the existing scratch. */
    if (!(n % SLICE)) {
        _Static_assert(2 * (ZVELL_BLOCK / SLICE) < 64, "slice mask must fit");
        unsigned count = n / SLICE;
        uint64_t todo = (UINT64_C(1) << (2 * count)) - 1;
        while (todo) {
            unsigned start = zeros64(todo), at = start;
            memcpy(work, pcm + start * SLICE, SLICE * sizeof *work);
            for (;;) {
                todo &= ~(UINT64_C(1) << at);
                unsigned from = at / 2 + (at & 1) * count;
                if (from == start)
                    break;
                memcpy(pcm + at * SLICE, pcm + from * SLICE, SLICE * sizeof *work);
                at = from;
            }
            memcpy(pcm + at * SLICE, work, SLICE * sizeof *work);
        }
        return SLICE;
    }
#else
    (void)work;
#endif
    unsigned run = n;
    while (run > SLICE && !(run & 1)) {
        for (unsigned base = 0; base < 2 * n; base += 2 * run) {
            int32_t *middle = pcm + base + run / 2;
            for (unsigned i = 0; i < run / 2; ++i) {
                int32_t sample = middle[i];
                middle[i] = middle[i + run / 2];
                middle[i + run / 2] = sample;
            }
        }
        run /= 2;
    }
    return run;
}

/* Interleave one batch, then slide the remaining first plane into the
   space just released by the second plane. */
INLINE uint32_t interleave(int32_t *pcm, int32_t *work, unsigned n,
                           unsigned run, unsigned mode, uint32_t limit)
{
#if defined(__aarch64__) && defined(__ARM_NEON)
    /* Save the left slice. Even the last interleaved store cannot
       overwrite any unread samples of the right slice. */
    if (run == SLICE) {
        uint32x4_t check = vdupq_n_u32(0);
        for (unsigned base = 0; base < 2 * n; base += 2 * SLICE) {
            int32_t *p = pcm + base;
            memcpy(work, p, SLICE * sizeof *work);
            for (unsigned i = 0; i < SLICE; i += 4) {
                int32x4_t l = vld1q_s32(work + i), r = vld1q_s32(p + SLICE + i);
                if (mode == 1)
                    r = vsubq_s32(l, r);
                else if (mode == 2) {
                    int32x4_t t = l;
                    l = vaddq_s32(l, r);
                    r = t;
                } else if (mode == 3) {
                    int32x4_t t = vsubq_s32(l, vshrq_n_s32(r, 1));
                    l = vaddq_s32(t, r);
                    r = t;
                }
                check = vorrq_u32(check, vaddq_u32(vreinterpretq_u32_s32(l), vdupq_n_u32(limit)));
                check = vorrq_u32(check, vaddq_u32(vreinterpretq_u32_s32(r), vdupq_n_u32(limit)));
                vst2q_s32(p + 2 * i, ((int32x4x2_t){{l, r}}));
            }
        }
        return vmaxvq_u32(check);
    }
#endif
    enum { BATCH = SLICE / 2 };
    uint32_t range = 0;
    for (unsigned base = 0; base < 2 * n; base += 2 * run) {
        for (unsigned i = 0; i < run; i += BATCH) {
            unsigned count = run - i < BATCH ? run - i : BATCH;
            int32_t *a = pcm + base + 2 * i;
            range |= stereo(a, pcm + base + run + i, work, count, mode, limit);
            memmove(a + 2 * count, a + count, (run - i - count) * sizeof *a);
            memcpy(a, work, 2 * count * sizeof *a);
        }
    }
    return range;
}

static int valid_packet(const zvell_stream *s, uint64_t position, unsigned n, unsigned bytes)
{
    unsigned limit = s->version < 5 ? LEGACY_PACKET : MAX_PACKET;
    return n && n <= ZVELL_BLOCK && n <= s->info.frames - position &&
           bytes >= 9 && bytes <= limit - 4;
}

int zvell_seek(zvell_stream *s, uint64_t target)
{
    enum { POINTS = 16 };
    if (!s || s->writing || s->failed || target > s->info.frames || s->audio_start < 0)
        return 0;
    if (!s->index) {
        s->index = calloc(POINTS, sizeof *s->index);
        if (!s->index)
            return 0;
        s->index[0].offset = s->audio_start;
    }
    /* Each packet is independent. Cache a bounded number of offsets as
       we encounter them, even if the encoder wrote variable-size blocks. */
    uint64_t span = s->info.frames / POINTS + 1;
    unsigned i = (unsigned)(target / span);
    while (i && (!s->index[i].offset || s->index[i].frame > target))
        --i;
    seek_point p = s->index[i];
    s->failed = 1;
    while (p.frame < target) {
        uint8_t prefix[4];
        if (fseek(s->file, p.offset, SEEK_SET) || fread(prefix, 1, 4, s->file) != 4)
            return 0;
        uint32_t header = get32(prefix);
        unsigned n = header & 65535, bytes = header >> 16;
        if (!valid_packet(s, p.frame, n, bytes) || p.offset > LONG_MAX - (long)bytes - 4)
            return 0;
        if (target - p.frame < n)
            break;
        p.offset += bytes + 4;
        p.frame += n;
        i = (unsigned)(p.frame / span);
        if (!s->index[i].offset)
            s->index[i] = p;
    }
    if (target == s->info.frames &&
        (fseek(s->file, 0, SEEK_END) || ftell(s->file) != p.offset))
        return 0;
    if (fseek(s->file, p.offset, SEEK_SET))
        return 0;
    s->position = p.frame;
    s->skip = (unsigned)(target - p.frame);
    s->failed = 0;
    return 1;
}

static int read_packet(zvell_stream *s, int32_t *pcm, unsigned capacity)
{
    if (!s || s->writing || s->failed || !pcm || capacity < ZVELL_BLOCK)
        return -1;
    if (s->position == s->info.frames) {
        s->failed = fgetc(s->file) != EOF || ferror(s->file);
        return s->failed ? -1 : 0;
    }
    s->failed = 1;
    _Static_assert(MAX_PACKET + 8 <= 2 * ZVELL_BLOCK * sizeof *pcm, "packet must fit PCM");
    uint8_t prefix[4];
    if (fread(prefix, 1, 4, s->file) != 4)
        return -1;
    uint32_t header = get32(prefix);
    unsigned n = header & 65535, bytes = header >> 16;
    if (!valid_packet(s, s->position, n, bytes) || s->skip >= n)
        return -1;
    uint8_t *end = (uint8_t *)pcm + 2 * ZVELL_BLOCK * sizeof *pcm - 8;
    uint8_t *packet = end - bytes;
    memcpy(packet, prefix, 4);
    if (fread(packet + 4, 1, bytes, s->file) != bytes)
        return -1;
    unsigned mode = packet[4] & 3, direction = packet[4] >> 2;
    if ((direction > 2 && packet[4] != 255) ||
        get32(end) != packet_crc(s->position, packet, bytes))
        return -1;
    memset(end, 0, 8);
    if (packet[4] == 255) {
        unsigned bits = s->info.bits, step = bits / 8;
        if (bytes != 5 + 2 * n * step)
            return -1;
        const uint8_t *src = packet + 5;
        uint32_t sign = 1u << (bits - 1);
        for (unsigned i = 0; i < 2 * n; i += SLICE) {
            unsigned count = 2 * n - i < SLICE ? 2 * n - i : SLICE;
            int32_t *work = (int32_t *)s->packet;
            for (unsigned j = 0; j < count; ++j) {
                uint32_t v = get32(src) & (2 * sign - 1);
                src += step;
                work[j] = (int32_t)(v ^ sign) - (int32_t)sign;
            }
            memcpy(pcm + i, work, count * sizeof *work);
        }
        s->position += n;
        s->failed = 0;
        return (int)n;
    }
    int32_t *a = pcm, *b = pcm + n;
    const uint8_t *next = packet + 5;
    unsigned mask = 0;
    int32_t weights[TAPS];
    if (direction) {
        unsigned groups = (n + GROUP - 1) / GROUP;
        if (n < GROUP || end - next < TAPS + 1 || !*next || (*next >> groups))
            return -1;
        mask = *next++;
        for (unsigned j = 0; j < TAPS; ++j) {
            if (*next == 255)
                return -1;
            weights[j] = unfold(*next++);
        }
    }
    /* Decode both residuals before LPC overwrites the reference in place. */
    plan p[2];
    payload in = {.end = end, .work = (int32_t *)s->packet, .allow_rc = s->allow_rc};
    next = unpack(next, &in, a, n, s->version, s->info.bits, &p[0]);
    if (next)
        next = unpack(next, &in, b, n, s->version, s->info.bits, &p[1]);
    int complete = next && next == in.end;
    if (!complete)
        return -1;
    if (direction) {
        if (p[0].order <= MAX_ORDER || p[1].order <= MAX_ORDER)
            return -1;
        apply_cross(direction == 1 ? b : a, direction == 1 ? a : b,
                    n, s->info.bits, weights, mask, 1);
    }
    if (!restore(a, n, &p[0], s->version, s->info.bits) ||
        !restore(b, n, &p[1], s->version, s->info.bits))
        return -1;
    uint32_t limit = 1u << (s->info.bits - 1);
    uint32_t range;
    unsigned run = pair_planes(pcm, n, in.work);
    switch (mode) {
    case 0: range = interleave(pcm, in.work, n, run, 0, limit); break;
    case 1: range = interleave(pcm, in.work, n, run, 1, limit); break;
    case 2: range = interleave(pcm, in.work, n, run, 2, limit); break;
    default: range = interleave(pcm, in.work, n, run, 3, limit); break;
    }
    if (range >= 2 * limit)
        return -1;
    s->position += n;
    s->failed = 0;
    return (int)n;
}

int zvell_read(zvell_stream *s, int32_t *pcm, unsigned capacity)
{
    int n = read_packet(s, pcm, capacity);
    if (n > 0 && s->skip) {
        n -= (int)s->skip;
        memmove(pcm, pcm + 2 * s->skip, 2 * (unsigned)n * sizeof *pcm);
        s->skip = 0;
    }
    return n;
}

/* Metadata contains independent FLAC blocks. Vorbis lengths inside type 4
   are little-endian, while the enclosing block length is big-endian. */
static int tag_name(const char *s)
{
    if (!s || !*s)
        return 0;
    for (; *s; ++s)
        if ((unsigned char)*s < 32 || (unsigned char)*s > 125 || *s == '=')
            return 0;
    return 1;
}

static int valid_utf8(const char *text)
{
    const unsigned char *p = (const unsigned char *)text;
    while (*p) {
        unsigned c = *p++;
        if (c < 128)
            continue;
        if (c < 0xc2 || c > 0xf4 || (c == 0xe0 && *p < 0xa0) ||
            (c == 0xed && *p >= 0xa0) || (c == 0xf0 && *p < 0x90) ||
            (c == 0xf4 && *p >= 0x90))
            return 0;
        for (unsigned i = c < 0xe0 ? 1 : c < 0xf0 ? 2 : 3; i; --i)
            if ((*p++ & 0xc0) != 0x80)
                return 0;
    }
    return 1;
}

static int same_name(const char *a, const char *b)
{
    while (*a && *b) {
        char x = *a++, y = *b++;
        if (x >= 'a' && x <= 'z') x -= 'a' - 'A';
        if (y >= 'a' && y <= 'z') y -= 'a' - 'A';
        if (x != y)
            return 0;
    }
    return *a == *b;
}

static int comments(const zvell_info *info, unsigned *offset, unsigned *size, int adding)
{
    if (!info || info->metadata_size > ZVELL_MAX_METADATA ||
        (info->metadata_size && !info->metadata))
        return 0;
    *offset = info->metadata_size;
    *size = 0;
    unsigned count = 0;
    for (unsigned pos = 0; pos < info->metadata_size;) {
        const uint8_t *p = info->metadata + pos;
        unsigned left = info->metadata_size - pos;
        if (left < 4 || !(p[0] & 128) || ++count > 1024)
            return 0;
        unsigned length = 4u + ((unsigned)p[1] << 16) + ((unsigned)p[2] << 8) + p[3];
        if (length > left)
            return 0;
        if (p[0] == 132) {
            if (*size || length < 12 || get32(p + 4) > length - 12)
                return 0;
            *offset = pos;
            *size = length;
        }
        pos += length;
    }
    return !adding || *size || count < 1024;
}

static int walk_tags(const uint8_t *block, unsigned size, zvell_tag_fn visit, void *user)
{
    unsigned pos = 8 + get32(block + 4);
    unsigned count = get32(block + pos);
    pos += 4;
    for (unsigned i = 0; i < count; ++i) {
        if (size - pos < 4)
            return 0;
        unsigned len = get32(block + pos);
        pos += 4;
        if (len > size - pos || memchr(block + pos, 0, len))
            return 0;
        char *field = malloc(len + 1);
        if (!field)
            return 0;
        memcpy(field, block + pos, len);
        field[len] = 0;
        char *value = strchr(field, '=');
        if (value)
            *value++ = 0;
        int valid = value && tag_name(field) && valid_utf8(value);
        if (valid)
            visit(user, field, value);
        free(field);
        if (!valid)
            return 0;
        pos += len;
    }
    return pos == size;
}

int zvell_tags(const zvell_info *info, zvell_tag_fn visit, void *user)
{
    unsigned offset, size;
    if (!visit || !comments(info, &offset, &size, 0))
        return 0;
    return !size || walk_tags(info->metadata + offset, size, visit, user);
}

typedef struct {
    const char *name, *value;
    uint8_t *block;
    unsigned count, length;
} tag_edit;

static void append_tag(tag_edit *edit, const char *name, const char *value)
{
    size_t key = strlen(name), len = strlen(value);
    uint8_t *p = edit->block + edit->length;
    put32(p, (uint32_t)(key + len + 1));
    memcpy(p + 4, name, key);
    p[4 + key] = '=';
    memcpy(p + 5 + key, value, len);
    edit->length += (unsigned)(5 + key + len);
    ++edit->count;
}

static void replace_tag(void *user, const char *name, const char *value)
{
    tag_edit *edit = user;
    if (!same_name(name, edit->name)) {
        append_tag(edit, name, value);
    } else if (edit->value) {
        append_tag(edit, edit->name, edit->value);
        edit->value = NULL;
    }
}

/* Packet CRCs depend on the frame position, not the metadata length. */
static int copy_audio(zvell_stream *s, FILE *out)
{
    uint8_t packet[MAX_PACKET];
    while (s->position < s->info.frames) {
        if (fread(packet, 1, 4, s->file) != 4)
            return 0;
        unsigned header = get32(packet), n = header & 65535, bytes = header >> 16;
        if (!valid_packet(s, s->position, n, bytes) ||
            fread(packet + 4, 1, bytes, s->file) != bytes ||
            get32(packet + bytes) != packet_crc(s->position, packet, bytes) ||
            fwrite(packet, 1, bytes + 4, out) != bytes + 4)
            return 0;
        s->position += n;
    }
    return fgetc(s->file) == EOF && !ferror(s->file) && fflush(out) == 0;
}

int zvell_set_tag(FILE *input, FILE *output, const char *name, const char *value)
{
    uint8_t header[HEADER];
    if (!input || !output || input == output || !tag_name(name) ||
        strlen(name) > 0xffffff || (value && (strlen(value) > 0xffffff || !valid_utf8(value))) ||
        fread(header, 1, HEADER, input) != HEADER || fseek(input, 0, SEEK_SET))
        return 0;
    zvell_info info;
    zvell_stream *s = zvell_decoder(input, &info);
    unsigned offset, size;
    int ok = 0;
    tag_edit edit = {.name = name, .value = value};
    if (!s || !comments(&info, &offset, &size, value != NULL))
        goto done;
    if (!size && !value) {
        ok = fwrite(header, 1, HEADER, output) == HEADER &&
             (!info.metadata_size || fwrite(info.metadata, 1, info.metadata_size, output) == info.metadata_size) &&
             copy_audio(s, output);
        goto done;
    }
    /* Enough for the original block and at most one new field. */
    unsigned extra = value ? (unsigned)(5 + strlen(name) + strlen(value)) : 0;
    if (extra > 0xffffff - 8)
        goto done;
    edit.block = malloc((size ? size : 12) + extra);
    if (!edit.block)
        goto done;
    const uint8_t *old = size ? info.metadata + offset : NULL;
    unsigned prefix = size ? 8 + get32(old + 4) : 8;
    if (size)
        memcpy(edit.block, old, prefix);
    else
        memset(edit.block, 0, prefix);
    edit.length = prefix + 4;
    if (size && !walk_tags(old, size, replace_tag, &edit))
        goto done;
    if (edit.value)
        append_tag(&edit, name, value);
    unsigned length = edit.length - 4;
    unsigned total = info.metadata_size - size + edit.length;
    if (length > 0xffffff || total > ZVELL_MAX_METADATA)
        goto done;
    edit.block[0] = 132;
    edit.block[1] = (uint8_t)(length >> 16);
    edit.block[2] = (uint8_t)(length >> 8);
    edit.block[3] = (uint8_t)length;
    put32(edit.block + prefix, edit.count);
    put32(header + 20, total);
    unsigned tail = info.metadata_size - offset - size;
    uint32_t sum = crc(UINT32_MAX, header, 24);
    sum = crc(sum, info.metadata, offset);
    sum = crc(sum, edit.block, edit.length);
    if (tail)
        sum = crc(sum, old + size, tail);
    put32(header + 24, ~sum);
    ok = fwrite(header, 1, HEADER, output) == HEADER &&
         (!offset || fwrite(info.metadata, 1, offset, output) == offset) &&
         fwrite(edit.block, 1, edit.length, output) == edit.length &&
         (!tail || fwrite(old + size, 1, tail, output) == tail) &&
         copy_audio(s, output);
done:
    free(edit.block);
    zvell_free(s);
    return ok;
}

const char *zvell_version(void)
{
    return ZVELL_VERSION;
}
