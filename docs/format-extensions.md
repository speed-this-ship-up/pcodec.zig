# Format extensions

pcodec.zig reads and writes the pco format: wrapped format versions 0 to 4.1
and standalone versions 0 to 3. Unless an extension is asked for, every byte
it writes is plain pco 4.1 that the reference implementation reads.

Three additions go beyond pco. Each is off by default, each marks the file so
that a reader that does not know it refuses the file instead of misreading
it, and none changes how plain files are written or read.

| Extension | Turned on by | Marker |
|---|---|---|
| Grid delta | `DeltaSpec.try_grid`, `--delta grid:…` | wrapped minor version `0x81` |
| Chunk checksums | `CompressOptions.chunk_checksums`, `--checksum` | standalone version `0x81` |
| Media container | `pcodec media-compress` | its own magic, `pcom` |

The reference implementation rejects the first two: it treats `0x81` as a
standalone version it does not know, and a grid delta as an unknown delta
encoding.

A fourth addition, the chunk index, is of another kind: it is written by
default, after the end of the file, where the reference implementation does
not look, so a file with it is still plain pco to that implementation
(`--no-index`, `CompressOptions.index = false` leave it out).

## Versioning

The high bit of a version byte, `0x80`, marks the pcodec.zig dialect. The low
seven bits are the revision of the extensions, starting at 1. This document
describes revision 1, which is built on wrapped format 4.1 and standalone
version 3.

* **Wrapped format.** The header is the major version, 4, and the minor
  version. A minor version with the high bit set makes the file extended.
  Only extended files may contain what this document adds to chunk metadata.
* **Standalone format.** The version byte after the magic `pco!` has the high
  bit set if the file uses a standalone extension. The header of such a file
  has one more byte, the flags, right before the wrapped header.

The two markers are independent. A file with checksums and no grid delta has
standalone version `0x81` and wrapped version 4.1; a file with a grid delta
and no checksums has standalone version 3 and wrapped version 4.`0x81`.

A reader accepts revisions 1 up to the newest it knows and refuses every
other one, revision 0 included. This differs on purpose from the minor
versions of plain pco, which a reader accepts and reads as far as it
understands them: nothing promises that the additions of a later revision
can be told apart from the data of an earlier one.

## Grid delta

For data laid out as a row-major grid: images, rasters, simulation fields.
Every latent is predicted from three neighbours that are already decoded:

    up_left  up
    left     x

`left` is `stride` latents back, `up` is `row_len` back and `up_left` is
`row_len + stride` back. `stride` is the count of interleaved channels, so
that a pixel's red is predicted from red.

### Metadata

The delta encoding of a chunk starts with a 4-bit variant. Pco defines the
variants 0 to 3; the grid delta is variant 15, the far end of the range. It
is valid only in an extended file. Its fields follow the variant:

| Field | Bits | Meaning |
|---|---|---|
| `row_len - 1` | 24 | latents per row, 1 to 16777216 |
| `stride - 1` | 8 | interleaved channels, 1 to 256 |
| `predictor` | 2 | 0 plane, 1 median edge detector; 2 and 3 are invalid |
| `secondary_uses_delta` | 1 | whether the secondary latent variable is delta encoded too |

`stride` must not exceed `row_len`. Like every pco delta encoding, the grid
delta applies to the primary latent variable and, if the bit says so, to the
secondary one.

### Prediction

All arithmetic is in the latent type and wraps.

* **plane**: `left + up - up_left`.
* **median edge detector**, the predictor of LOCO-I and JPEG-LS: with
  `lo = min(left, up)` and `hi = max(left, up)`, the prediction is `lo` if
  `up_left >= hi`, `hi` if `up_left <= lo`, and `left + up - up_left`
  otherwise. It follows an edge where the plane predictor smears it.

A neighbour before the start of the page reads as zero. A page therefore
stores no delta state, needs no knowledge of other pages, and may begin
anywhere in the grid.

The stored latent is `x - prediction`, re-centred the way pco re-centres
every delta: the middle of the latent range, `2^(bits - 1)`, is added, so
that small differences of either sign stay close together.

The decoder computes `stored - 2^(bits - 1) + prediction` in page order.

## Chunk checksums

Pco has no integrity check: a damaged file usually decodes without an error,
to wrong numbers. With this extension every chunk of a standalone file is
followed by a checksum, and a mismatch is reported as corruption.

The header of an extended standalone file, in order:

| Field | Size |
|---|---|
| magic `pco!` | 4 bytes |
| standalone version, `0x81` | 1 byte |
| uniform number type, or 0 | 1 byte |
| count hint: 6 bits of length minus one, then that many bits; zero-padded to a byte | 1 to 9 bytes |
| flags | 1 byte |
| wrapped header | 2 bytes |

Bit 0 of the flags turns chunk checksums on. The other bits must be zero; a
reader refuses a file in which they are not.

A chunk is then:

| Field | Size |
|---|---|
| number type | 1 byte |
| count of numbers minus one | 3 bytes |
| chunk metadata | variable |
| page | variable |
| CRC-32C | 4 bytes, little-endian |

The checksum is CRC-32C (Castagnoli, as in iSCSI and ext4: reflected
polynomial `0x82F63B78`, initial value and final XOR `0xFFFFFFFF`) of every
byte of the chunk before it, from the number type to the last byte of the
page. The CRC-32C of the ASCII string `123456789` is `0xE3069283`.

The file header and the termination byte are not covered. The decoder
verifies a chunk once it has decoded all of it; numbers handed out earlier,
when a chunk is read in parts, come from a chunk not yet verified.

## Chunk index

A standalone file does not record where a chunk ends, nor which numbers it
holds: a reader finds out by decoding it. The chunk index records both, so
that the chunks can be decoded on several threads and a range of numbers
read without the chunks before it (`src/chunk_index.zig`).

It follows the termination byte of the file. The reference implementation
stops reading there, so it reads a file with the index exactly as one
without; the differential test checks that on every dataset. The reader of
pcodec.zig finds the index from the end of the file:

| Field | Size |
|---|---|
| entries | (chunks + 1) × 16 bytes |
| CRC-32C of the entries | 4 bytes, little-endian |
| count of entries | 4 bytes, little-endian |
| version, 1 | 1 byte |
| reserved, zero | 3 bytes |
| magic `pcoindex` | 8 bytes |

Entry `i` holds two little-endian u64: the byte offset in the file of chunk
`i`, and the index in the file of its first number. The last entry gives
the offset of the termination byte and the count of numbers in the file.
The CRC-32C is the one of the chunk checksums.

A file whose last 8 bytes are not the magic has no index; the last byte of a
file without one is the termination byte, zero, which the magic cannot end
with. An index that is there is checked in full before it is used: its
checksum; the first chunk starting where the header ends; every chunk
longer than 3 bytes and holding 1 to 2^24 numbers, each after the one
before; the last entry pointing at the termination byte, which comes right
before the entries. A chunk read through the index must also hold what the
index says, in count and in bytes. Anything else is corruption
(`Reason.invalid_index`). The tool, which reads a whole file from the
start, accepts after the termination byte only the index of the chunks it
read, byte for byte, and refuses anything else, as before.

## Media container

`pcodec media-compress` stores binary PGM and PPM images and PCM WAV audio.
It is a container of the command-line tool, not part of the library. A
`.pcom` file keeps everything of the original that is not sample data
verbatim and the samples as a standalone pco stream, and
`pcodec media-decompress` restores the original file bit for bit.

Integers are little-endian.

| Field | Size |
|---|---|
| magic `pcom` | 4 bytes |
| container version, 1 | 1 byte |
| kind: 1 netpbm, 2 WAV | 1 byte |
| number type of the samples, a pco type byte | 1 byte |
| bytes per sample in the original | 1 byte |
| byte order of the samples in the original: 0 little, 1 big | 1 byte |
| reserved, zero | 3 bytes |
| prefix length | 4 bytes |
| prefix: the original file up to its samples | variable |
| suffix length | 4 bytes |
| suffix: the original file after its samples | variable |
| sample count | 8 bytes |
| CRC-32C of every byte before it | 4 bytes |
| standalone pco stream of the samples, with chunk checksums | to the end |

The checksum of the header and those of the chunks leave no byte that could
change and give another file: a damaged `.pcom` file is an error. So is one
whose stream holds fewer or more samples than the count, or is followed by
anything.

Samples are compressed as follows:

| Original | Number type | Delta encoding |
|---|---|---|
| PGM or PPM, 8 bits | `u8` | grid: row = width × channels, stride = channels |
| PGM or PPM, 16 bits, big-endian | `u16` | the same |
| WAV PCM, 8 bits | `u8` | grid over the channels of a frame, or automatic for mono |
| WAV PCM, 16 bits | `i16` | the same |
| WAV PCM, 24 or 32 bits | `i32` | the same |
| WAV IEEE float, 32 or 64 bits | `f32`, `f64` | the same |

For interleaved audio the grid delta is used with `row_len = stride =
channels`. `left` and `up` are then the same sample, the previous one of the
channel, and `up_left` is the one before it: the median edge detector
predicts the previous sample, and the plane predictor extrapolates the last
two linearly. The compressor takes whichever leaves smaller differences.

Files larger than 1 GiB are refused: media files are processed in memory.
A sample count beyond what such a file can hold is refused when reading. An
image with more than 2^24 samples in a row, the reach of the grid delta, is
compressed with the automatic choice of delta instead.
