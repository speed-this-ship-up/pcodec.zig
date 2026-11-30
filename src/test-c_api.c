/*
 * Checks from the C side that the header matches the library: the layout
 * of the configuration, the numbering of the enums, and a round trip each
 * through the one-call, the streaming and the wrapped functions. The
 * behaviour of the functions is tested in test-c_api.zig.
 */
#include "pcodec.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(sizeof(pcodec_chunk_config) == 24, "pcodec_chunk_config layout");
_Static_assert(offsetof(pcodec_chunk_config, max_page_n) == 8, "pcodec_chunk_config layout");
_Static_assert(offsetof(pcodec_chunk_config, bins) == 18, "pcodec_chunk_config layout");
_Static_assert(offsetof(pcodec_chunk_config, threads) == 20, "pcodec_chunk_config layout");
_Static_assert(PCODEC_IO_ERROR == 7, "pcodec_status numbering");
_Static_assert(offsetof(pcodec_error_info, byte_offset) == 16, "pcodec_error_info layout");
_Static_assert(offsetof(pcodec_error_info, reason_name) == 32, "pcodec_error_info layout");

/* A growing buffer as the writer, and a cursor over it as the reader. */
typedef struct {
  unsigned char *bytes;
  size_t len, cap, pos;
} memory;

static int memory_write(void *context, const void *bytes, size_t len) {
  memory *m = context;
  if (m->len + len > m->cap) {
    size_t cap = (m->len + len) * 2;
    unsigned char *grown = realloc(m->bytes, cap);
    if (grown == NULL) return 1;
    m->bytes = grown;
    m->cap = cap;
  }
  memcpy(m->bytes + m->len, bytes, len);
  m->len += len;
  return 0;
}

static ptrdiff_t memory_read(void *context, void *buffer, size_t cap) {
  memory *m = context;
  size_t n = m->len - m->pos < cap ? m->len - m->pos : cap;
  if (n > 1000) n = 1000; /* short reads, as from a pipe */
  memcpy(buffer, m->bytes + m->pos, n);
  m->pos += n;
  return (ptrdiff_t)n;
}

#define CHECK(condition)                                                        \
  do {                                                                          \
    if (!(condition)) {                                                         \
      fprintf(stderr, "%s:%d: check failed: %s\n", __FILE__, __LINE__, #condition); \
      return 1;                                                                 \
    }                                                                           \
  } while (0)

int main(void) {
  enum { N = 10000 };
  CHECK(pcodec_abi_version() == PCODEC_ABI_VERSION);

  double *nums = malloc(N * sizeof(double));
  double *back = malloc(N * sizeof(double));
  CHECK(nums != NULL && back != NULL);
  for (size_t i = 0; i < N; i++) nums[i] = (double)(i % 97) * 0.25;

  pcodec_chunk_config config;
  pcodec_chunk_config_init(&config);
  CHECK(config.struct_size == sizeof(config) && config.compression_level == 8);
  config.max_page_n = 3000;
  config.chunk_checksums = 1;

  size_t cap = 0;
  CHECK(pcodec_standalone_max_compressed_size(N, PCODEC_F64, &config, &cap) == PCODEC_OK);
  unsigned char *file = malloc(cap);
  CHECK(file != NULL);
  size_t file_len = 0;
  CHECK(pcodec_standalone_compress(nums, N, PCODEC_F64, &config, file, cap, &file_len) == PCODEC_OK);
  CHECK(file_len > 0 && file_len <= cap && file_len < N * sizeof(double) / 4);

  uint8_t number_type = 0;
  uint64_t n_hint = 0;
  CHECK(pcodec_standalone_peek(file, file_len, &number_type, &n_hint) == PCODEC_OK);
  CHECK(number_type == PCODEC_F64 && n_hint == N);

  size_t n = 0;
  CHECK(pcodec_standalone_decompress(file, file_len, PCODEC_F64, back, N, &n) == PCODEC_OK);
  CHECK(n == N && memcmp(nums, back, N * sizeof(double)) == 0);

  /* Each failure has its own status. */
  CHECK(pcodec_standalone_decompress(file, file_len, PCODEC_F64, back, N - 1, &n) == PCODEC_DST_TOO_SMALL);
  CHECK(n == N - 1);
  CHECK(pcodec_standalone_decompress(file, file_len, PCODEC_I64, back, N, &n) == PCODEC_TYPE_MISMATCH);
  CHECK(pcodec_standalone_decompress(file, file_len / 2, PCODEC_F64, back, N, &n) == PCODEC_INSUFFICIENT_DATA);
  file[file_len / 2] ^= 0x40;
  CHECK(pcodec_standalone_decompress(file, file_len, PCODEC_F64, back, N, &n) == PCODEC_CORRUPT);
  pcodec_error_info info = {sizeof info, 0, 0, 0, 0, 0, NULL};
  CHECK(pcodec_last_error(&info) == PCODEC_OK);
  CHECK(info.status == PCODEC_CORRUPT && info.reason != PCODEC_REASON_NONE && info.reason_name != NULL);
  CHECK(info.byte_offset > 0 && info.chunk >= 0);
  CHECK(pcodec_standalone_compress(NULL, N, PCODEC_F64, NULL, file, cap, &file_len) == PCODEC_INVALID_ARGUMENT);
  CHECK(strcmp(pcodec_status_message(PCODEC_DST_TOO_SMALL), "destination too small") == 0);

  /* Streaming, in pieces, on two threads; read back 1000 at a time. */
  config.threads = 2;
  memory stream = {0};
  pcodec_writer writer = {&stream, memory_write};
  pcodec_compressor *compressor = NULL;
  CHECK(pcodec_compressor_new(PCODEC_F64, &config, N, &writer, &compressor) == PCODEC_OK);
  CHECK(pcodec_compressor_write(compressor, nums, 4000) == PCODEC_OK);
  CHECK(pcodec_compressor_write(compressor, nums + 4000, N - 4000) == PCODEC_OK);
  CHECK(pcodec_compressor_finish(compressor) == PCODEC_OK);
  pcodec_compressor_free(compressor);
  pcodec_reader reader = {&stream, memory_read};
  pcodec_decompressor *decompressor = NULL;
  CHECK(pcodec_decompressor_new(&reader, &decompressor) == PCODEC_OK);
  memset(back, 0, N * sizeof(double));
  size_t done = 0;
  do {
    CHECK(pcodec_decompressor_read(decompressor, PCODEC_F64, back + done, N - done < 1000 ? N - done : 1000, &n) == PCODEC_OK);
    done += n;
  } while (n > 0);
  pcodec_decompressor_free(decompressor);
  CHECK(done == N && memcmp(nums, back, N * sizeof(double)) == 0);
  free(stream.bytes);

  /* The wrapped format: one chunk of several pages. */
  config.threads = 0;
  config.chunk_checksums = 0;
  unsigned char header[16];
  size_t header_len = 0, meta_len = 0, page_count = 0, consumed = 0;
  CHECK(pcodec_wrapped_header_size() <= sizeof header);
  CHECK(pcodec_wrapped_write_header(header, sizeof header, &header_len) == PCODEC_OK);
  pcodec_wrapped_chunk *chunk = NULL;
  CHECK(pcodec_wrapped_chunk_new(nums, N, PCODEC_F64, &config, &chunk) == PCODEC_OK);
  CHECK(pcodec_wrapped_chunk_write_meta(chunk, file, cap, &meta_len) == PCODEC_OK);
  pcodec_wrapped_reader *wrapped_reader = NULL;
  pcodec_wrapped_chunk_reader *chunk_reader = NULL;
  CHECK(pcodec_wrapped_reader_new(header, header_len, &consumed, &wrapped_reader) == PCODEC_OK && consumed == header_len);
  CHECK(pcodec_wrapped_chunk_reader_new(wrapped_reader, PCODEC_F64, file, meta_len, &consumed, &chunk_reader) == PCODEC_OK);
  CHECK(pcodec_wrapped_chunk_page_count(chunk, &page_count) == PCODEC_OK && page_count == 4);
  memset(back, 0, N * sizeof(double));
  done = 0;
  for (size_t page = 0; page < page_count; page++) {
    size_t page_n = 0, page_len = 0;
    CHECK(pcodec_wrapped_chunk_page_n(chunk, page, &page_n) == PCODEC_OK);
    CHECK(pcodec_wrapped_chunk_write_page(chunk, page, file, cap, &page_len) == PCODEC_OK);
    CHECK(pcodec_wrapped_chunk_reader_decode_page(chunk_reader, file, page_len, page_n, back + done, page_n, &consumed) == PCODEC_OK);
    done += page_n;
  }
  CHECK(done == N && memcmp(nums, back, N * sizeof(double)) == 0);
  pcodec_wrapped_chunk_reader_free(chunk_reader);
  pcodec_wrapped_reader_free(wrapped_reader);
  pcodec_wrapped_chunk_free(chunk);

  free(file);
  free(back);
  free(nums);
  puts("C interface: ok");
  return 0;
}
