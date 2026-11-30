/*
 * pcodec.zig: compression of numerical sequences in the pco format.
 * C interface, ABI version 1.
 *
 * Three ways in:
 *   - one call compresses or decompresses a whole standalone file between
 *     buffers (pcodec_standalone_*), on one thread or several;
 *   - streaming, chunk by chunk, through read and write functions of the
 *     program (pcodec_compressor_*, pcodec_decompressor_*);
 *   - the wrapped format, whose header, chunk metadata and pages a
 *     container format stores where it likes (pcodec_wrapped_*).
 *
 * The functions without a handle are thread-safe; what they keep is the
 * record of the last failure on each thread (pcodec_last_error). A handle
 * may be used by one thread at a time; the wrapped chunk and chunk reader
 * handles, which do not change once made, by several at once.
 * Buffers belong to the caller and must not overlap. Arrays of numbers
 * must be aligned for their type. A pointer may be NULL only where its
 * length is zero, unless stated otherwise; breaking any of these rules
 * gives PCODEC_INVALID_ARGUMENT, not undefined behaviour. Numbers are in
 * native byte order in memory and little-endian in the file.
 *
 * The process stays the program's. The library changes no signal
 * disposition. It starts threads only when asked for more than one; they
 * block the asynchronous signals, and live only as long as the call or the
 * handle. The program's read and write functions are called on the thread
 * that called the library.
 *
 * SPDX-License-Identifier: Apache-2.0
 */
#ifndef PCODEC_H
#define PCODEC_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define PCODEC_ABI_VERSION 1u

typedef enum pcodec_status {
  PCODEC_OK = 0,
  /* A NULL pointer with a nonzero length, a misaligned or overlapping
   * buffer, an unknown number type or an invalid configuration. */
  PCODEC_INVALID_ARGUMENT = 1,
  PCODEC_OUT_OF_MEMORY = 2,
  /* The destination cannot hold the result. What was written is valid. */
  PCODEC_DST_TOO_SMALL = 3,
  /* The input is not a pco file, uses an unknown version, or is damaged. */
  PCODEC_CORRUPT = 4,
  /* The input ends before the file does. */
  PCODEC_INSUFFICIENT_DATA = 5,
  /* The file holds numbers of another type than asked for. */
  PCODEC_TYPE_MISMATCH = 6,
  /* The program's read or write function reported a failure. */
  PCODEC_IO_ERROR = 7
} pcodec_status;

/* The values are the type bytes of the pco format. */
typedef enum pcodec_number_type {
  PCODEC_U32 = 1,
  PCODEC_U64 = 2,
  PCODEC_I32 = 3,
  PCODEC_I64 = 4,
  PCODEC_F32 = 5,
  PCODEC_F64 = 6,
  PCODEC_U16 = 7,
  PCODEC_I16 = 8,
  PCODEC_F16 = 9, /* IEEE 754 binary16, as a 16-bit pattern */
  PCODEC_U8 = 10,
  PCODEC_I8 = 11
} pcodec_number_type;

typedef enum pcodec_bins {
  /* Better compression of data with repeated values (default). */
  PCODEC_BINS_COST_BALANCED = 0,
  /* The bins of the reference pco: usually the same bytes as it writes. */
  PCODEC_BINS_EQUAL_COUNT = 1
} pcodec_bins;

/*
 * Settings of compression. Initialise with pcodec_chunk_config_init, or
 * pass NULL for the defaults. Any pco decoder reads the result unless
 * chunk_checksums is set.
 */
typedef struct pcodec_chunk_config {
  /* sizeof(pcodec_chunk_config); set by pcodec_chunk_config_init. */
  uint32_t struct_size;
  /* 0 to 12, default 8. */
  uint32_t compression_level;
  /* Numbers per chunk, at most 16777216; 0 for the default, 262144. */
  uint64_t max_page_n;
  /* 1 to accept PCODEC_U8 and PCODEC_I8. They are refused by default:
   * pco is for numbers, not for text or other symbolic bytes. */
  uint8_t enable_8_bit;
  /* 1 to follow every chunk with a CRC-32C. An extension of the format:
   * the reference pco cannot read such files. */
  uint8_t chunk_checksums;
  /* A pcodec_bins value. */
  uint8_t bins;
  /* 1 to write no chunk index after the end of the file: for a file kept
   * inside another format, such as one block of a database column, where
   * the reader expects nothing after the end. A program built against the
   * first layout, where this byte was reserved and zero, gets the index. */
  uint8_t omit_index;
  /* Threads for compression, the calling one included, at most 1024: 0 and
   * 1 mean one. A program built against the first layout, where these
   * bytes were reserved and zero, gets one. */
  uint32_t threads;
} pcodec_chunk_config;

/*
 * Why a call failed, in more detail than its status. The numbers do not
 * change; new reasons are added at the end.
 */
typedef enum pcodec_reason {
  PCODEC_REASON_NONE = 0,
  PCODEC_REASON_BAD_MAGIC = 1,
  PCODEC_REASON_UNSUPPORTED_FORMAT_VERSION = 2,
  PCODEC_REASON_UNSUPPORTED_STANDALONE_VERSION = 3,
  PCODEC_REASON_UNKNOWN_NUMBER_TYPE = 4,
  PCODEC_REASON_NUMBER_TYPE_MISMATCH = 5,
  PCODEC_REASON_NONZERO_PADDING = 6,
  PCODEC_REASON_CHECKSUM_MISMATCH = 7,
  PCODEC_REASON_INVALID_INDEX = 8,
  PCODEC_REASON_UNKNOWN_MODE = 9,
  PCODEC_REASON_INVALID_MODE_FOR_TYPE = 10,
  PCODEC_REASON_UNSUPPORTED_GCD_MODE = 11,
  PCODEC_REASON_DICT_TOO_LONG = 12,
  PCODEC_REASON_UNKNOWN_DELTA_ENCODING = 13,
  PCODEC_REASON_INVALID_DELTA_ORDER = 14,
  PCODEC_REASON_INVALID_LOOKBACK_CONFIG = 15,
  PCODEC_REASON_INVALID_LOOKBACK_BIN = 16,
  PCODEC_REASON_INVALID_CONV1_CONFIG = 17,
  PCODEC_REASON_CONV1_ON_64_BIT = 18,
  PCODEC_REASON_INVALID_GRID_CONFIG = 19,
  PCODEC_REASON_ANS_SIZE_LOG_TOO_LARGE = 20,
  PCODEC_REASON_ANS_SIZE_LOG_TOO_SMALL = 21,
  PCODEC_REASON_ANS_WEIGHTS_MISMATCH = 22,
  PCODEC_REASON_OFFSET_BITS_TOO_LARGE = 23,
  PCODEC_REASON_NO_BINS_FOR_PAGE = 24,
  PCODEC_REASON_ANS_STATE_OUT_OF_RANGE = 25,
  PCODEC_REASON_LOOKBACK_OUT_OF_RANGE = 26,
  PCODEC_REASON_DICT_INDEX_OUT_OF_RANGE = 27,
  PCODEC_REASON_INVALID_COMPRESSION_LEVEL = 28,
  PCODEC_REASON_INVALID_PAGING = 29,
  PCODEC_REASON_ZERO_CONCURRENT_CHUNKS = 30,
  PCODEC_REASON_EIGHT_BIT_DISABLED = 31,
  PCODEC_REASON_CHUNK_TOO_LARGE = 32,
  PCODEC_REASON_EMPTY_CHUNK = 33,
  PCODEC_REASON_EXTENSION_NOT_ENABLED = 34,
  PCODEC_REASON_DESTINATION_LENGTH = 35,
  PCODEC_REASON_LIMIT_EXCEEDED = 36,
  PCODEC_REASON_SIZE_OVERFLOW = 37,
  PCODEC_REASON_PAGE_INDEX_OUT_OF_RANGE = 38,
  PCODEC_REASON_INPUT_ENDS = 39,
  PCODEC_REASON_READ_FAILED = 40
} pcodec_reason;

/*
 * The last failure of a call on this thread. Initialise struct_size with
 * sizeof(pcodec_error_info) before calling pcodec_last_error.
 */
typedef struct pcodec_error_info {
  uint32_t struct_size;
  /* The status the failed call returned; PCODEC_OK if none failed yet. */
  int status;
  /* A pcodec_reason; PCODEC_REASON_NONE where the status says it all, as
   * for a NULL pointer. */
  uint32_t reason;
  uint32_t reserved;
  /* The offset in bytes from the start of the input at which the problem
   * was noticed, or -1: the very byte where the library knew it, else the
   * start of the part it was reading (the header, the metadata of a chunk,
   * a batch of numbers, the chunk index). */
  int64_t byte_offset;
  /* The chunk of the file being read, counted from 0, or -1. */
  int64_t chunk;
  /* The name of the reason, such as "checksum_mismatch"; never NULL. */
  const char *reason_name;
} pcodec_error_info;

/* PCODEC_ABI_VERSION of the library that is linked. */
uint32_t pcodec_abi_version(void);

/*
 * Fills *info with the last failure of a call on this thread. Calls that
 * succeed leave the record as it is. PCODEC_INVALID_ARGUMENT for a NULL
 * info or one whose struct_size is not sizeof(pcodec_error_info).
 */
pcodec_status pcodec_last_error(pcodec_error_info *info);

/* Fills *config with the defaults. A NULL config is ignored. */
void pcodec_chunk_config_init(pcodec_chunk_config *config);

/* A short description of a status in English; never NULL. */
const char *pcodec_status_message(int status);

/*
 * Writes to *size_out the most bytes pcodec_standalone_compress can produce
 * for n numbers of number_type with config (NULL for the defaults). The
 * bound accounts for max_page_n: more chunks take more bytes, and so does
 * their chunk index.
 */
pcodec_status pcodec_standalone_max_compressed_size(size_t n,
                                                    uint8_t number_type,
                                                    const pcodec_chunk_config *config,
                                                    size_t *size_out);

/*
 * Compresses the n numbers of number_type at nums into a standalone file
 * at dst, of capacity dst_cap bytes, and writes its length to *written_out.
 * Zero numbers give a valid empty file. The file ends with the chunk index
 * (docs/format-extensions.md), which the reference pco ignores, unless
 * config->omit_index is set. With
 * config->threads above one, that many chunks are compressed at a time;
 * the file is the same byte for byte. On failure *written_out is 0 and the
 * contents of dst are unspecified.
 */
pcodec_status pcodec_standalone_compress(const void *nums,
                                         size_t n,
                                         uint8_t number_type,
                                         const pcodec_chunk_config *config,
                                         void *dst,
                                         size_t dst_cap,
                                         size_t *written_out);

/*
 * Decompresses the standalone file of src_len bytes at src into dst, of
 * capacity dst_cap numbers of number_type, and writes the count of numbers
 * to *n_out. If the file holds more, the first dst_cap numbers are written
 * and PCODEC_DST_TOO_SMALL is returned; any other failure leaves *n_out 0.
 */
pcodec_status pcodec_standalone_decompress(const void *src,
                                           size_t src_len,
                                           uint8_t number_type,
                                           void *dst,
                                           size_t dst_cap,
                                           size_t *n_out);

/*
 * pcodec_standalone_decompress that decodes up to threads chunks at a time
 * (0 and 1 mean one, at most 1024), where the file has a chunk index; a
 * file without one is decoded on the calling thread.
 */
pcodec_status pcodec_standalone_decompress_threads(const void *src,
                                                   size_t src_len,
                                                   uint8_t number_type,
                                                   uint32_t threads,
                                                   void *dst,
                                                   size_t dst_cap,
                                                   size_t *n_out);

/*
 * Reads the start of a standalone file: the type of its numbers (0 for an
 * empty file that does not say) and the count of numbers its writer
 * announced (0 if unknown). Either output pointer may be NULL.
 *
 * The count is a hint that a hostile file can set to anything. Use it to
 * size a first buffer, cap it by what you are willing to allocate, and
 * grow on PCODEC_DST_TOO_SMALL.
 */
pcodec_status pcodec_standalone_peek(const void *src,
                                     size_t src_len,
                                     uint8_t *number_type_out,
                                     uint64_t *n_hint_out);

/* ── Streaming ─────────────────────────────────────────────────────────── */

/* Where streaming compression puts the file: write must take all len bytes
 * and return 0, or return nonzero for a failure. */
typedef struct pcodec_writer {
  void *context;
  int (*write)(void *context, const void *bytes, size_t len);
} pcodec_writer;

/* Where streaming decompression takes the file from: read puts up to cap
 * bytes into buffer and returns how many, 0 at the end of the input, or a
 * negative number for a failure. */
typedef struct pcodec_reader {
  void *context;
  ptrdiff_t (*read)(void *context, void *buffer, size_t cap);
} pcodec_reader;

typedef struct pcodec_compressor pcodec_compressor;
typedef struct pcodec_decompressor pcodec_decompressor;

/*
 * Starts a standalone file of number_type numbers, written through
 * *writer, and stores the handle in *out (NULL on failure). n_hint is the
 * count of numbers that will be written, 0 if unknown; it goes into the
 * header as a hint for readers. The header is passed to the writer with
 * the first chunks. config->threads above one compresses that many chunks
 * at a time, on threads that live as long as the handle.
 */
pcodec_status pcodec_compressor_new(uint8_t number_type,
                                    const pcodec_chunk_config *config,
                                    uint64_t n_hint,
                                    const pcodec_writer *writer,
                                    pcodec_compressor **out);

/*
 * Compresses n more numbers as chunks of up to max_page_n numbers each and
 * passes them to the writer before returning. Each call makes chunks of its
 * own: write the numbers in pieces of max_page_n or more for the best
 * compression. After a failure the file is broken off, and every later call
 * returns the same status.
 */
pcodec_status pcodec_compressor_write(pcodec_compressor *compressor,
                                      const void *nums,
                                      size_t n);

/* Ends the file: its termination byte and chunk index. */
pcodec_status pcodec_compressor_finish(pcodec_compressor *compressor);

/* Releases the handle and its threads. NULL is ignored. */
void pcodec_compressor_free(pcodec_compressor *compressor);

/*
 * Reads the header of a standalone file through *reader and stores the
 * handle in *out (NULL on failure). The decompressor reads ahead: it may
 * take bytes past the end of the file from the reader.
 */
pcodec_status pcodec_decompressor_new(const pcodec_reader *reader,
                                      pcodec_decompressor **out);

/*
 * The type of the numbers pcodec_decompressor_read returns next (0 at the
 * end of the file) and the count of numbers the writer announced (0 if
 * unknown, and only a hint). Either output pointer may be NULL.
 */
pcodec_status pcodec_decompressor_info(pcodec_decompressor *decompressor,
                                       uint8_t *number_type_out,
                                       uint64_t *n_hint_out);

/*
 * Reads up to dst_cap numbers of number_type into dst and writes their
 * count to *n_out: fewer only at the end of the file, where it is 0, or
 * before a chunk of another type, which gives PCODEC_TYPE_MISMATCH when it
 * is reached. Any dst_cap works; multiples of 256 avoid a copy. After a
 * failure other than PCODEC_TYPE_MISMATCH and PCODEC_INVALID_ARGUMENT
 * every later call returns the same status.
 */
pcodec_status pcodec_decompressor_read(pcodec_decompressor *decompressor,
                                       uint8_t number_type,
                                       void *dst,
                                       size_t dst_cap,
                                       size_t *n_out);

/* Releases the handle. NULL is ignored. */
void pcodec_decompressor_free(pcodec_decompressor *decompressor);

/* ── Wrapped format ────────────────────────────────────────────────────── */

/*
 * The pieces a container format stores where it likes: one header per
 * file; for each chunk, its metadata and its pages, and the count of
 * numbers of each page, which the format does not store. Every piece is
 * written into a buffer of the program's, and PCODEC_DST_TOO_SMALL leaves
 * the piece unwritten.
 */
typedef struct pcodec_wrapped_chunk pcodec_wrapped_chunk;
typedef struct pcodec_wrapped_reader pcodec_wrapped_reader;
typedef struct pcodec_wrapped_chunk_reader pcodec_wrapped_chunk_reader;

/* The most bytes pcodec_wrapped_write_header writes. */
size_t pcodec_wrapped_header_size(void);

/* Writes the header of a wrapped file. */
pcodec_status pcodec_wrapped_write_header(void *dst,
                                          size_t dst_cap,
                                          size_t *written_out);

/* The most bytes the metadata and all pages of a chunk of n numbers take
 * together, however it is paged; a bound for each of them as well. */
pcodec_status pcodec_wrapped_max_chunk_size(size_t n,
                                            uint8_t number_type,
                                            size_t *size_out);

/*
 * Compresses the n >= 1 numbers at nums as one chunk in pages of up to
 * config->max_page_n numbers. chunk_checksums must be 0 (a container has
 * its own); threads is ignored.
 */
pcodec_status pcodec_wrapped_chunk_new(const void *nums,
                                       size_t n,
                                       uint8_t number_type,
                                       const pcodec_chunk_config *config,
                                       pcodec_wrapped_chunk **out);

pcodec_status pcodec_wrapped_chunk_page_count(const pcodec_wrapped_chunk *chunk,
                                              size_t *count_out);

/* The count of numbers of a page, which the container must keep. */
pcodec_status pcodec_wrapped_chunk_page_n(const pcodec_wrapped_chunk *chunk,
                                          size_t page,
                                          size_t *n_out);

pcodec_status pcodec_wrapped_chunk_write_meta(const pcodec_wrapped_chunk *chunk,
                                              void *dst,
                                              size_t dst_cap,
                                              size_t *written_out);

/* Several pages of one chunk may be written at the same time. */
pcodec_status pcodec_wrapped_chunk_write_page(const pcodec_wrapped_chunk *chunk,
                                              size_t page,
                                              void *dst,
                                              size_t dst_cap,
                                              size_t *written_out);

/* NULL is ignored. */
void pcodec_wrapped_chunk_free(pcodec_wrapped_chunk *chunk);

/* Reads a wrapped header; *consumed_out (may be NULL) gets its length. */
pcodec_status pcodec_wrapped_reader_new(const void *header,
                                        size_t header_len,
                                        size_t *consumed_out,
                                        pcodec_wrapped_reader **out);

/* NULL is ignored. Its chunk readers do not need it any more. */
void pcodec_wrapped_reader_free(pcodec_wrapped_reader *reader);

/* Reads the metadata of a chunk of number_type numbers; *consumed_out (may
 * be NULL) gets its length. */
pcodec_status pcodec_wrapped_chunk_reader_new(const pcodec_wrapped_reader *reader,
                                              uint8_t number_type,
                                              const void *meta,
                                              size_t meta_len,
                                              size_t *consumed_out,
                                              pcodec_wrapped_chunk_reader **out);

/*
 * Decodes a whole page of n numbers into dst, which must hold n of them
 * (else PCODEC_DST_TOO_SMALL, nothing written); *consumed_out (may be
 * NULL) gets the length of the page. Several pages of one chunk may be
 * decoded at the same time.
 */
pcodec_status pcodec_wrapped_chunk_reader_decode_page(const pcodec_wrapped_chunk_reader *chunk,
                                                      const void *page,
                                                      size_t page_len,
                                                      size_t n,
                                                      void *dst,
                                                      size_t dst_cap,
                                                      size_t *consumed_out);

/* NULL is ignored. */
void pcodec_wrapped_chunk_reader_free(pcodec_wrapped_chunk_reader *chunk);

#ifdef __cplusplus
}
#endif

#endif /* PCODEC_H */
