use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

/// Cache-line padded atomic index to avoid false sharing between the Core Audio
/// IOProc producer thread and the Rust DSP consumer thread.
#[repr(align(64))]
struct CachePaddedUsize(AtomicUsize);

/// Lock-free, wait-free single-producer / single-consumer (SPSC) float32 PCM ring buffer.
///
/// All storage is allocated once in `SpscRingBuffer::new`. Neither `push_slice` nor
/// `pop_slice` ever allocates, locks, or blocks.
pub struct SpscRingBuffer {
    buf: Box<[UnsafeCell<f32>]>,
    capacity: usize,
    mask: usize,
    write_pos: CachePaddedUsize,
    read_pos: CachePaddedUsize,
    last_push_host_time_ns: AtomicU64,
    total_pushed: AtomicU64,
    total_dropped: AtomicU64,
}

// SAFETY: SPSC protocol guarantees only the producer writes to slots in [write_pos, read_pos + cap)
// and publishes via Release store on `write_pos`; only the consumer reads slots in [read_pos, write_pos)
// after Acquire load on `write_pos` and publishes via Release store on `read_pos`.
unsafe impl Send for SpscRingBuffer {}
unsafe impl Sync for SpscRingBuffer {}

impl SpscRingBuffer {
    /// Allocate a new ring buffer with power-of-two capacity >= `min_capacity` (minimum 256).
    pub fn new(min_capacity: usize) -> Self {
        let capacity = min_capacity.max(256).next_power_of_two();
        let mut storage = Vec::with_capacity(capacity);
        for _ in 0..capacity {
            storage.push(UnsafeCell::new(0.0f32));
        }
        Self {
            buf: storage.into_boxed_slice(),
            capacity,
            mask: capacity - 1,
            write_pos: CachePaddedUsize(AtomicUsize::new(0)),
            read_pos: CachePaddedUsize(AtomicUsize::new(0)),
            last_push_host_time_ns: AtomicU64::new(0),
            total_pushed: AtomicU64::new(0),
            total_dropped: AtomicU64::new(0),
        }
    }

    #[inline]
    pub fn capacity(&self) -> usize {
        self.capacity
    }

    /// Producer-side wait-free push. Drops excess samples if buffer is full.
    #[inline]
    pub fn push_slice(&self, samples: &[f32], host_time_ns: u64) -> usize {
        let write = self.write_pos.0.load(Ordering::Relaxed);
        let read = self.read_pos.0.load(Ordering::Acquire);
        let used = write.wrapping_sub(read);
        let free = self.capacity.saturating_sub(used);
        let to_write = samples.len().min(free);
        let dropped = samples.len() - to_write;

        if to_write > 0 {
            let start = write & self.mask;
            let first = to_write.min(self.capacity - start);
            let second = to_write - first;

            // SAFETY: Single producer owns slots [write, write + to_write).
            unsafe {
                let base = self.buf.as_ptr() as *mut f32;
                std::ptr::copy_nonoverlapping(samples.as_ptr(), base.add(start), first);
                if second > 0 {
                    std::ptr::copy_nonoverlapping(samples.as_ptr().add(first), base, second);
                }
            }

            self.last_push_host_time_ns
                .store(host_time_ns, Ordering::Relaxed);
            self.total_pushed
                .fetch_add(to_write as u64, Ordering::Relaxed);
            self.write_pos
                .0
                .store(write.wrapping_add(to_write), Ordering::Release);
        }

        if dropped > 0 {
            self.total_dropped
                .fetch_add(dropped as u64, Ordering::Relaxed);
        }

        to_write
    }

    /// Consumer-side wait-free pop. Returns `(samples_read, last_push_host_time_ns)`.
    #[inline]
    pub fn pop_slice(&self, out: &mut [f32]) -> (usize, u64) {
        let read = self.read_pos.0.load(Ordering::Relaxed);
        let write = self.write_pos.0.load(Ordering::Acquire);
        let avail = write.wrapping_sub(read);
        let to_read = out.len().min(avail);

        let host_time_ns = self.last_push_host_time_ns.load(Ordering::Relaxed);

        if to_read > 0 {
            let start = read & self.mask;
            let first = to_read.min(self.capacity - start);
            let second = to_read - first;

            // SAFETY: Single consumer owns slots [read, read + to_read) after Acquire on write_pos.
            unsafe {
                let base = self.buf.as_ptr() as *const f32;
                std::ptr::copy_nonoverlapping(base.add(start), out.as_mut_ptr(), first);
                if second > 0 {
                    std::ptr::copy_nonoverlapping(base, out.as_mut_ptr().add(first), second);
                }
            }

            self.read_pos
                .0
                .store(read.wrapping_add(to_read), Ordering::Release);
        }

        (to_read, host_time_ns)
    }

    #[inline]
    pub fn available(&self) -> usize {
        let write = self.write_pos.0.load(Ordering::Acquire);
        let read = self.read_pos.0.load(Ordering::Acquire);
        write.wrapping_sub(read)
    }

    #[inline]
    pub fn dropped(&self) -> u64 {
        self.total_dropped.load(Ordering::Relaxed)
    }

    #[inline]
    pub fn total_pushed(&self) -> u64 {
        self.total_pushed.load(Ordering::Relaxed)
    }
}
