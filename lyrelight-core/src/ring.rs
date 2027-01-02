//! Lock-free SPSC float32 PCM ring. The Core Audio IOProc is the only producer.

use std::cell::UnsafeCell;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

#[repr(align(64))]
struct PaddedUsize(AtomicUsize);

/// Single-producer / single-consumer ring. Storage is allocated once.
/// `push` and `pop` never allocate, lock, or block.
pub struct SpscRingBuffer {
    buf: Box<[UnsafeCell<f32>]>,
    capacity: usize,
    mask: usize,
    write_pos: PaddedUsize,
    read_pos: PaddedUsize,
    last_push_host_time_ns: AtomicU64,
    total_pushed: AtomicU64,
    total_dropped: AtomicU64,
}

// SAFETY: SPSC protocol. Producer owns [write, read+cap) and publishes with
// Release on write_pos. Consumer owns [read, write) after Acquire on write_pos.
unsafe impl Send for SpscRingBuffer {}
unsafe impl Sync for SpscRingBuffer {}

impl SpscRingBuffer {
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
            write_pos: PaddedUsize(AtomicUsize::new(0)),
            read_pos: PaddedUsize(AtomicUsize::new(0)),
            last_push_host_time_ns: AtomicU64::new(0),
            total_pushed: AtomicU64::new(0),
            total_dropped: AtomicU64::new(0),
        }
    }

    pub fn capacity(&self) -> usize {
        self.capacity
    }

    /// Wait-free producer push. Excess samples are dropped.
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

    /// Wait-free consumer pop. Returns `(samples_read, last_push_host_time_ns)`.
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

    pub fn available(&self) -> usize {
        let write = self.write_pos.0.load(Ordering::Acquire);
        let read = self.read_pos.0.load(Ordering::Acquire);
        write.wrapping_sub(read)
    }

    pub fn dropped(&self) -> u64 {
        self.total_dropped.load(Ordering::Relaxed)
    }

    pub fn total_pushed(&self) -> u64 {
        self.total_pushed.load(Ordering::Relaxed)
    }
}
