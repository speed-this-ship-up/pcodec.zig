//! Command-line harness around the reference pco library.
//!
//!   pco-ref compress   <dtype> <level> <mode> <delta> <chunk_n> <in.bin> <out.pco>
//!   pco-ref decompress <dtype> <in.pco> <out.bin>
//!   pco-ref bench      <dtype> <level> <mode> <delta> <chunk_n> <iters> <in.bin>
//!
//! Numbers are raw little-endian. `mode` is one of auto, classic, dict,
//! imult:<base>, fmult:<base>, fquant:<k>; `delta` is one of auto, none,
//! consec:<order>, lookback, conv1:<order>.

use std::time::Instant;
use std::{env, fs, process};

use half::f16;
use pco::data_types::Number;
use pco::standalone::{simple_compress, simple_decompress, simple_decompress_into};
use pco::{ChunkConfig, DeltaSpec, ModeSpec, PagingSpec};

fn fail(msg: &str) -> ! {
  eprintln!("pco-ref: {}", msg);
  process::exit(2)
}

fn parse_mode(text: &str) -> ModeSpec {
  let (name, arg) = text.split_once(':').unwrap_or((text, ""));
  match name {
    "auto" => ModeSpec::Auto,
    "classic" => ModeSpec::Classic,
    "dict" => ModeSpec::TryDict,
    "imult" => ModeSpec::TryIntMult(arg.parse().unwrap_or_else(|_| fail("bad int mult base"))),
    "fmult" => ModeSpec::TryFloatMult(arg.parse().unwrap_or_else(|_| fail("bad float mult base"))),
    "fquant" => ModeSpec::TryFloatQuant(arg.parse().unwrap_or_else(|_| fail("bad quant k"))),
    _ => fail("unknown mode"),
  }
}

fn parse_delta(text: &str) -> DeltaSpec {
  let (name, arg) = text.split_once(':').unwrap_or((text, ""));
  match name {
    "auto" => DeltaSpec::Auto,
    "none" => DeltaSpec::NoOp,
    "lookback" => DeltaSpec::TryLookback,
    "consec" => DeltaSpec::TryConsecutive(arg.parse().unwrap_or_else(|_| fail("bad order"))),
    "conv1" => DeltaSpec::TryConv1(arg.parse().unwrap_or_else(|_| fail("bad order"))),
    _ => fail("unknown delta"),
  }
}

fn config(level: &str, mode: &str, delta: &str, chunk_n: &str) -> ChunkConfig {
  ChunkConfig::default()
    .with_compression_level(level.parse().unwrap_or_else(|_| fail("bad level")))
    .with_mode_spec(parse_mode(mode))
    .with_delta_spec(parse_delta(delta))
    .with_paging_spec(PagingSpec::EqualPagesUpTo(
      chunk_n.parse().unwrap_or_else(|_| fail("bad chunk_n")),
    ))
    .with_enable_8_bit(true)
}

trait Raw: Number {
  const SIZE: usize;
  fn from_le(bytes: &[u8]) -> Self;
  fn put_le(self, dst: &mut Vec<u8>);
}

macro_rules! impl_raw {
  ($($t:ty),*) => {$(
    impl Raw for $t {
      const SIZE: usize = std::mem::size_of::<$t>();
      fn from_le(bytes: &[u8]) -> Self { <$t>::from_le_bytes(bytes.try_into().unwrap()) }
      fn put_le(self, dst: &mut Vec<u8>) { dst.extend_from_slice(&self.to_le_bytes()) }
    }
  )*};
}
impl_raw!(u8, u16, u32, u64, i8, i16, i32, i64, f32, f64, f16);

fn read_nums<T: Raw>(path: &str) -> Vec<T> {
  let bytes = fs::read(path).unwrap_or_else(|e| fail(&format!("cannot read {}: {}", path, e)));
  if bytes.len() % T::SIZE != 0 {
    fail("input size is not a multiple of the number size");
  }
  bytes.chunks_exact(T::SIZE).map(T::from_le).collect()
}

fn write_nums<T: Raw>(path: &str, nums: &[T]) {
  let mut bytes = Vec::with_capacity(nums.len() * T::SIZE);
  for &num in nums {
    num.put_le(&mut bytes);
  }
  fs::write(path, bytes).unwrap_or_else(|e| fail(&format!("cannot write {}: {}", path, e)));
}

fn compress<T: Raw>(config: &ChunkConfig, src: &str, dst: &str) {
  let nums = read_nums::<T>(src);
  let compressed = simple_compress(&nums, config).unwrap_or_else(|e| fail(&e.to_string()));
  fs::write(dst, compressed).unwrap_or_else(|e| fail(&e.to_string()));
}

fn decompress<T: Raw>(src: &str, dst: &str) {
  let compressed = fs::read(src).unwrap_or_else(|e| fail(&e.to_string()));
  let nums = simple_decompress::<T>(&compressed).unwrap_or_else(|e| fail(&e.to_string()));
  write_nums(dst, &nums);
}

fn bench<T: Raw>(config: &ChunkConfig, iters: usize, src: &str) {
  let nums = read_nums::<T>(src);
  let mut compress_ns = u128::MAX;
  let mut decompress_ns = u128::MAX;
  let mut compressed = Vec::new();
  // Decompression writes into a buffer allocated once, so that the timing
  // covers the codec and not the allocator or page faults.
  let mut decompressed = nums.clone();
  for _ in 0..iters.max(1) {
    let start = Instant::now();
    compressed = simple_compress(&nums, config).unwrap_or_else(|e| fail(&e.to_string()));
    compress_ns = compress_ns.min(start.elapsed().as_nanos());
    let start = Instant::now();
    let progress =
      simple_decompress_into(&compressed, &mut decompressed).unwrap_or_else(|e| fail(&e.to_string()));
    decompress_ns = decompress_ns.min(start.elapsed().as_nanos());
    if progress.n_processed != nums.len() {
      fail("round trip changed the count of numbers");
    }
  }
  println!(
    "{{\"n\":{},\"compressed_bytes\":{},\"compress_ns\":{},\"decompress_ns\":{}}}",
    nums.len(),
    compressed.len(),
    compress_ns,
    decompress_ns
  );
}

macro_rules! dispatch {
  ($dtype:expr, $f:ident($($arg:expr),*)) => {
    match $dtype {
      "u8" => $f::<u8>($($arg),*),
      "u16" => $f::<u16>($($arg),*),
      "u32" => $f::<u32>($($arg),*),
      "u64" => $f::<u64>($($arg),*),
      "i8" => $f::<i8>($($arg),*),
      "i16" => $f::<i16>($($arg),*),
      "i32" => $f::<i32>($($arg),*),
      "i64" => $f::<i64>($($arg),*),
      "f16" => $f::<f16>($($arg),*),
      "f32" => $f::<f32>($($arg),*),
      "f64" => $f::<f64>($($arg),*),
      _ => fail("unknown dtype"),
    }
  };
}

fn main() {
  let args: Vec<String> = env::args().collect();
  let a: Vec<&str> = args.iter().map(String::as_str).collect();
  match a.as_slice() {
    [_, "compress", dtype, level, mode, delta, chunk_n, src, dst] => {
      let config = config(level, mode, delta, chunk_n);
      dispatch!(*dtype, compress(&config, src, dst))
    }
    [_, "decompress", dtype, src, dst] => dispatch!(*dtype, decompress(src, dst)),
    [_, "bench", dtype, level, mode, delta, chunk_n, iters, src] => {
      let config = config(level, mode, delta, chunk_n);
      let iters = iters.parse().unwrap_or_else(|_| fail("bad iters"));
      dispatch!(*dtype, bench(&config, iters, src))
    }
    _ => fail("usage: pco-ref compress|decompress|bench ... (see src/main.rs)"),
  }
}
