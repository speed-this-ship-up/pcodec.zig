/*
 * The two functions of ClickHouse's PCO codec (contrib/pcodec-cmake/include/
 * pco.h in ClickHouse), handed to one of two implementations linked into the
 * same server: ClickHouse's Rust wrapper of pco, its functions renamed with
 * the prefix rust_, or pcodec.zig (tools/clickhouse/pco_shim.zig, prefix
 * zig_). PCO_IMPL=zig in the environment of the server chooses pcodec.zig,
 * anything else the Rust one; it is read once. Built by
 * tools/clickhouse-bench.sh into a copy of ClickHouse, so that both run in
 * the same binary.
 */
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

int32_t rust_pco_compress(uint8_t, const uint8_t *, uint64_t, int32_t, uint8_t *, uint64_t, uint64_t *);
int32_t rust_pco_decompress(uint32_t, uint8_t, const uint8_t *, uint64_t, uint8_t *, uint64_t, uint64_t);
int32_t zig_pco_compress(uint8_t, const uint8_t *, uint64_t, int32_t, uint8_t *, uint64_t, uint64_t *);
int32_t zig_pco_decompress(uint32_t, uint8_t, const uint8_t *, uint64_t, uint8_t *, uint64_t, uint64_t);

static int zig_impl = 0;

__attribute__((constructor)) static void init_pco_impl(void)
{
    const char * value = getenv("PCO_IMPL");
    zig_impl = value != NULL && strcmp(value, "zig") == 0;
}

int32_t pco_compress(uint8_t number_type, const uint8_t * src, uint64_t n_values, int32_t compression_level,
    uint8_t * dst, uint64_t dst_capacity, uint64_t * out_size)
{
    if (zig_impl)
        return zig_pco_compress(number_type, src, n_values, compression_level, dst, dst_capacity, out_size);
    return rust_pco_compress(number_type, src, n_values, compression_level, dst, dst_capacity, out_size);
}

int32_t pco_decompress(uint32_t element_width, uint8_t expected_number_type, const uint8_t * src, uint64_t src_size,
    uint8_t * dst, uint64_t n_values, uint64_t dst_capacity)
{
    if (zig_impl)
        return zig_pco_decompress(element_width, expected_number_type, src, src_size, dst, n_values, dst_capacity);
    return rust_pco_decompress(element_width, expected_number_type, src, src_size, dst, n_values, dst_capacity);
}
