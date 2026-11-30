//! The result of a read into a caller-supplied destination.

pub const Progress = struct {
    /// How many numbers were written to the destination.
    n_processed: usize = 0,
    /// Whether the page, chunk or file was read to its end.
    finished: bool = false,
};
