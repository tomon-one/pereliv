/* SPDX-License-Identifier: Apache-2.0 */
#ifndef ZVELL_H
#define ZVELL_H

#include <stdint.h>
#include <stdio.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ZVELL_VERSION "0.7.0-dev.8"
#define ZVELL_FORMAT_VERSION 6
#define ZVELL_BLOCK 3968
#define ZVELL_MAX_METADATA (64u * 1024 * 1024)

/* Version of the linked library. The returned string has static lifetime. */
const char *zvell_version(void);

typedef struct zvell_stream zvell_stream;

typedef struct {
    uint32_t rate;
    unsigned bits;
    unsigned channels;
    uint64_t frames;
    const uint8_t *metadata;
    uint32_t metadata_size;
} zvell_info;

/* Use a new seekable file at offset zero. The caller closes both FILEs.
   The caller may release metadata after opening. Set frames to the exact
   count or 0 if unknown. Only an unknown length requires a retained copy.
   Write 1..ZVELL_BLOCK signed, right-aligned frames per call, then finish once.
   Write and finish return 1 on success. Free the stream even on failure. */
zvell_stream *zvell_encoder(FILE *output, const zvell_info *info);
int zvell_write(zvell_stream *stream, const int32_t *left, const int32_t *right,
                unsigned frames);
int zvell_finish(zvell_stream *stream);

/* Metadata belongs to the decoder until zvell_release_metadata or zvell_free.
   Provide ZVELL_BLOCK stereo frames (2 * ZVELL_BLOCK int32_t values). The entire
   buffer is scratch space, even for short packets or errors. Read returns
   the number of interleaved, signed, right-aligned frames, zero at clean
   EOF or -1 on error. */
zvell_stream *zvell_decoder(FILE *input, zvell_info *info);
/* Validate metadata without retaining it. Both metadata fields are zero. */
zvell_stream *zvell_decoder_audio(FILE *input, zvell_info *info);
/* Absolute stereo frame in [0, info.frames]. A successful seek returns 1.
   The next read starts at that exact frame, including inside a packet.
   Requires a seekable FILE. Out-of-range positions leave the reader alone. */
int zvell_seek(zvell_stream *stream, uint64_t frame);
/* Visit every Vorbis comment in order, including repeated fields. Both
   strings are valid only during the callback. Use zvell_decoder for tags. */
typedef void (*zvell_tag_fn)(void *user, const char *name, const char *value);
int zvell_tags(const zvell_info *info, zvell_tag_fn visit, void *user);
/* Replace a field (case insensitive) or remove it with value == NULL.
   Use separate, newly opened files. The caller closes both. */
int zvell_set_tag(FILE *input, FILE *output, const char *name, const char *value);
/* Invalidate the borrowed metadata pointer once the caller has consumed it. */
void zvell_release_metadata(zvell_stream *stream);
int zvell_read(zvell_stream *stream, int32_t *pcm, unsigned capacity_frames);
void zvell_free(zvell_stream *stream);

#ifdef ZVELL_PARALLEL
/* Internal CLI pipeline. Each worker owns five planes and returns a packet
   in work[3..4]. Only the ordered writer may touch the stream. */
unsigned zvell_packet(int32_t (*work)[ZVELL_BLOCK], unsigned bits, uint64_t position,
                      const int32_t *left, const int32_t *right, unsigned n);
int zvell_append(zvell_stream *s, const void *packet, unsigned bytes, unsigned n);
#endif

#ifdef __cplusplus
}
#endif
#endif
