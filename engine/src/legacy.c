// Только локальный дескриптор, без обработки URL и внешних протоколов.
#include <math.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>

typedef struct {
    int fd, stream, ape, draining, buffered;
    int64_t pos, target;
    AVIOContext *io;
    AVFormatContext *fmt;
    AVCodecContext *codec;
    AVPacket *packet;
    AVFrame *frame;
} Source;

static int get(void *opaque, uint8_t *p, int len) {
    ssize_t n;
    do n = read(((Source *)opaque)->fd, p, len); while (n < 0 && errno == EINTR);
    return n > 0 ? (int)n : n < 0 ? AVERROR(errno) : AVERROR_EOF;
}

static int64_t jump(void *opaque, int64_t offset, int mode) {
    int fd = ((Source *)opaque)->fd;
    if (mode == AVSEEK_SIZE) {
        struct stat st;
        return fstat(fd, &st) ? AVERROR(errno) : st.st_size;
    }
    off_t pos = lseek(fd, offset, mode);
    return pos < 0 ? AVERROR(errno) : pos;
}

void legacy_close(Source *s) {
    av_frame_free(&s->frame);
    av_packet_free(&s->packet);
    avcodec_free_context(&s->codec);
    avformat_close_input(&s->fmt);
    if (s->io) av_freep(&s->io->buffer);
    avio_context_free(&s->io);
    av_free(s);
}

static AVCodecContext *open_decoder(AVStream *stream, const AVCodec *decoder) {
    AVCodecContext *codec = avcodec_alloc_context3(decoder);
    if (!codec) return NULL;
    if (avcodec_parameters_to_context(codec, stream->codecpar) >= 0) {
        codec->thread_count = 1;
        codec->err_recognition = AV_EF_CRCCHECK | AV_EF_EXPLODE;
        if (avcodec_open2(codec, decoder, NULL) >= 0) return codec;
    }
    avcodec_free_context(&codec);
    return NULL;
}

Source *legacy_open(int fd, int ape, int *rate, int *channels, int64_t *frames, uint64_t *mask) {
    Source *s = av_mallocz(sizeof(*s));
    if (!s) return NULL;
    s->fd = fd;
    s->ape = ape;
    const AVInputFormat *format = av_find_input_format(ape ? "ape" : "asf");
    uint8_t *buffer = av_malloc(32768);
    if (!buffer) goto fail;
    s->io = avio_alloc_context(buffer, 32768, 0, s, get, NULL, jump);
    if (!s->io) { av_free(buffer); goto fail; }
    s->fmt = avformat_alloc_context();
    if (!s->fmt || !format) goto fail;
    s->fmt->pb = s->io;
    s->fmt->flags |= AVFMT_FLAG_CUSTOM_IO;
    s->fmt->max_streams = 128;
    if (avformat_open_input(&s->fmt, NULL, format, NULL) < 0) goto fail;
    const AVCodec *decoder = NULL;
    s->stream = av_find_best_stream(s->fmt, AVMEDIA_TYPE_AUDIO, -1, -1, &decoder, 0);
    if (s->stream < 0 || !decoder) goto fail;
    AVStream *stream = s->fmt->streams[s->stream];
    if ((decoder->id == AV_CODEC_ID_APE) != ape) goto fail;
    s->codec = open_decoder(stream, decoder);
    if (!s->codec) goto fail;
    if (!(s->frame = av_frame_alloc()) || !(s->packet = av_packet_alloc())) goto fail;
    *rate = s->codec->sample_rate;
    *channels = s->codec->ch_layout.nb_channels;
    if (*rate < 4000 || *rate > 768000 || *channels < 1 || *channels > 32) goto fail;
    *frames = stream->duration > 0 ? av_rescale_q(stream->duration, stream->time_base, (AVRational){1,*rate}) : -1;
    *mask = s->codec->ch_layout.order == AV_CHANNEL_ORDER_NATIVE ? s->codec->ch_layout.u.mask : 0;
    return s;
fail:
    legacy_close(s);
    return NULL;
}

const char *legacy_field(Source *s, const char *key) {
    const AVDictionaryEntry *e = av_dict_get(s->fmt->metadata, key, NULL, 0);
    return e ? e->value : NULL;
}

const uint8_t *legacy_cover(Source *s, int *len) {
    const AVPacket *best = NULL;
    for (unsigned i = 0; i < s->fmt->nb_streams; i++) {
        AVStream *st = s->fmt->streams[i];
        if (!st->attached_pic.size) continue;
        best = &st->attached_pic;
        const AVDictionaryEntry *e = av_dict_get(st->metadata, "comment", NULL, 0);
        if (e && !strcmp(e->value, "Cover (front)")) break;
    }
    if (!best) return NULL;
    *len = best->size;
    return best->data;
}

// APE индексирован по отсчётам. Для WMA время пакета округлено до мс,
// а резервуар битов зависит от предыдущих пакетов.
int legacy_seek(Source *s, int64_t target) {
    if (!s->ape && target >= s->pos) { s->buffered = 0; s->target = target; return 0; }
    int64_t pos = 0;
    if (s->ape) {
        AVStream *st = s->fmt->streams[s->stream];
        const AVIndexEntry *e = avformat_index_get_entry_from_timestamp(st, target, AVSEEK_FLAG_BACKWARD);
        if (!e) return -1;
        pos = e->timestamp;
    }
    if (av_seek_frame(s->fmt, s->stream, pos, AVSEEK_FLAG_BACKWARD) < 0) return -1;
    // В WMA Voice flush сохраняет часть истории синтеза. После возврата
    // к началу только новый контекст даёт те же отсчёты, что первый проход.
    if (s->codec->codec_id == AV_CODEC_ID_WMAVOICE) {
        AVCodecContext *fresh = open_decoder(s->fmt->streams[s->stream], s->codec->codec);
        if (!fresh) return -1;
        avcodec_free_context(&s->codec);
        s->codec = fresh;
    } else {
        avcodec_flush_buffers(s->codec);
    }
    s->draining = s->buffered = 0;
    s->pos = pos;
    s->target = target;
    return 0;
}

int legacy_read(Source *s, int rate, int channels, float *out, const float *mix) {
    AVFrame *f = s->frame;
    for (;;) {
        int r = s->buffered ? 0 : avcodec_receive_frame(s->codec, f);
        if (r == AVERROR_EOF) return 0;
        if (r == AVERROR(EAGAIN) && !s->draining) {
            do {
                av_packet_unref(s->packet);
                r = av_read_frame(s->fmt, s->packet);
            } while (r >= 0 && s->packet->stream_index != s->stream);
            if (r == AVERROR_EOF && s->io->error >= 0) s->draining = 1;
            else if (r < 0 || (s->packet->flags & AV_PKT_FLAG_CORRUPT)) return -1;
            r = avcodec_send_packet(s->codec, s->draining ? NULL : s->packet);
            if (r == AVERROR_PATCHWELCOME) return -2;
            if (r < 0) return -1;
            continue;
        }
        if (r == AVERROR_PATCHWELCOME) return -2;
        if (r < 0 || f->ch_layout.nb_channels != channels || f->sample_rate != rate ||
            f->nb_samples <= 0 || f->nb_samples > 65536 || (f->flags & AV_FRAME_FLAG_CORRUPT)) return -1;
        int skip = f->nb_samples - s->buffered;
        if (!s->buffered) {
            skip = (int)av_clip64(s->target - s->pos, 0, f->nb_samples);
            s->pos += f->nb_samples;
            if (skip == f->nb_samples) continue;
        }
        const int end = FFMIN(f->nb_samples, skip + 2048);
        s->buffered = f->nb_samples - end;
        int planar = av_sample_fmt_is_planar(f->format);
        int type = av_get_packed_sample_fmt(f->format);
        for (int i = skip; i < end; ++i) {
            float l = 0, r = 0;
            for (int c = 0; c < channels; ++c) {
                uint8_t *p = f->extended_data[planar ? c : 0];
                int n = planar ? i : i * channels + c;
                float v;
                switch (type) {
                    case AV_SAMPLE_FMT_U8: v = (p[n] - 128) / 128.f; break;
                    case AV_SAMPLE_FMT_S16: v = ((int16_t *)p)[n] / 32768.f; break;
                    case AV_SAMPLE_FMT_S32: v = ((int32_t *)p)[n] / 2147483648.f; break;
                    case AV_SAMPLE_FMT_FLT: v = ((float *)p)[n]; break;
                    default: return -1;
                }
                l += v * mix[c*2];
                r += v * mix[c*2+1];
            }
            if (!isfinite(l) || !isfinite(r)) return -1;
            *out++ = l;
            *out++ = r;
        }
        return end - skip;
    }
}
