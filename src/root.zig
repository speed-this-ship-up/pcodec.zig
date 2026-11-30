//! pcodec: lossless compression of numerical sequences in the pco format.
//!
//! * `standalone` reads and writes self-contained `.pco` files.
//! * `wrapped` exposes the header, chunk and page components for embedding
//!   in another format.
//! * `parallel` compresses the chunks of a standalone file concurrently.

pub const chunk_index = @import("chunk_index.zig");
pub const checksum = @import("checksum.zig");
pub const constants = @import("constants.zig");
pub const describe = @import("describe.zig");
pub const errors = @import("errors.zig");
pub const number = @import("number.zig");
pub const parallel = @import("parallel.zig");
pub const standalone = @import("standalone.zig");
pub const wrapped = @import("wrapped.zig");

pub const ChunkConfig = @import("chunk_config.zig").ChunkConfig;
pub const ModeSpec = @import("chunk_config.zig").ModeSpec;
pub const DeltaSpec = @import("chunk_config.zig").DeltaSpec;
pub const PagingSpec = @import("chunk_config.zig").PagingSpec;
pub const BinSpec = @import("chunk_config.zig").BinSpec;
pub const Diagnostics = errors.Diagnostics;
pub const NumberType = number.NumberType;
pub const LatentType = number.LatentType;
pub const Progress = @import("progress.zig").Progress;
pub const Source = @import("io/source.zig").Source;
pub const WorkMemory = @import("work_memory.zig").WorkMemory;
pub const PageScratch = @import("decompress/chunk.zig").PageScratch;
pub const FormatVersion = @import("meta/format_version.zig").FormatVersion;
pub const ChunkMeta = @import("meta/chunk_meta.zig").ChunkMeta;
pub const Mode = @import("meta/mode.zig").Mode;
pub const DeltaEncoding = @import("meta/delta_encoding.zig").DeltaEncoding;

/// The count of numbers per batch, the smallest unit of decompression.
pub const full_batch_n = constants.full_batch_n;
