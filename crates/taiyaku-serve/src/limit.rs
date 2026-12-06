//! A priority semaphore for work this server bounds by how many run at once
//! rather than by how many are asked for.
//!
//! `cover.rs`'s `GENERATION_LIMIT` uses [`PrioritySemaphore`] so active reader
//! pages preempt prefetch and background thumbnail/cover decodes, and waiters
//! dropped on client disconnect cancel immediately without consuming a permit.

use std::collections::VecDeque;
use std::future::Future;
use std::pin::Pin;
use std::sync::Mutex;
use std::task::{Context, Poll};

use tokio::sync::oneshot;

/// Decode/generation queue priority: lower discriminant wins.
///
/// Strict: a waiter in a lower lane is served only when no higher lane has
/// one, so a steady stream of reading pages can hold back tiles and covers
/// indefinitely. That is the point: a page a reader is waiting on is worth more
/// than a strip they may never open.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) enum Priority {
    Active = 0,
    Prefetch = 1,
    Background = 2,
}

impl Priority {
    const fn lane(self) -> usize {
        self as usize
    }
}

/// Derives queue priority from request headers without changing cache keys.
///
/// Only lowers `Priority::Active` to `Priority::Prefetch`, and only for the
/// app's own `X-Taiyaku-Priority: low`. The RFC 9218 `Priority` header is not
/// read: a browser sets it by its own reckoning on any request, a page on
/// screen included, and a proxy may pass it on, so reading it could put a page
/// the reader is waiting on in the prefetch lane. Never adds a `Vary` header
/// for `X-Taiyaku-Priority`.
pub(crate) fn request_priority(headers: &axum::http::HeaderMap, default: Priority) -> Priority {
    if default == Priority::Active
        && headers
            .get("x-taiyaku-priority")
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.trim().eq_ignore_ascii_case("low"))
    {
        return Priority::Prefetch;
    }
    default
}

#[derive(Debug)]
struct PriorityState {
    available: usize,
    waiters: [VecDeque<oneshot::Sender<()>>; 3],
}

/// Async- and sync-capable priority semaphore with cancellation on waiter drop.
#[derive(Debug)]
pub(crate) struct PrioritySemaphore {
    state: Mutex<PriorityState>,
}

impl PrioritySemaphore {
    pub(crate) const fn new(permits: usize) -> Self {
        Self {
            state: Mutex::new(PriorityState {
                available: permits,
                waiters: [VecDeque::new(), VecDeque::new(), VecDeque::new()],
            }),
        }
    }

    /// A permit if one is free now, for tests that must hold every permit
    /// without waiting on the runtime.
    #[cfg(test)]
    pub(crate) fn try_acquire(&self) -> Option<PriorityPermit<'_>> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.available > 0 {
            state.available -= 1;
            Some(PriorityPermit { semaphore: self })
        } else {
            None
        }
    }

    /// Acquire a permit asynchronously in priority order (`Active`, then
    /// `Prefetch`, then `Background`). Dropping the returned future before
    /// completion cancels the waiter cleanly without leaking a permit.
    pub(crate) fn acquire(&self, priority: Priority) -> PriorityAcquire<'_> {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if state.available > 0 {
            state.available -= 1;
            return PriorityAcquire {
                semaphore: self,
                rx: None,
                granted: true,
                completed: false,
            };
        }
        let (tx, rx) = oneshot::channel();
        state.waiters[priority.lane()].push_back(tx);
        PriorityAcquire {
            semaphore: self,
            rx: Some(rx),
            granted: false,
            completed: false,
        }
    }

    /// Blocks this thread until a permit is free, for tests that hold permits
    /// from plain threads.
    ///
    /// **Never on the runtime**: `blocking_recv` panics there. Production
    /// waits through [`Self::acquire`], whose waiter a dropped request
    /// cancels; a parked thread could not be.
    #[cfg(test)]
    pub(crate) fn acquire_blocking(&self, priority: Priority) -> PriorityPermit<'_> {
        let rx = {
            let mut state = self
                .state
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            if state.available > 0 {
                state.available -= 1;
                return PriorityPermit { semaphore: self };
            }
            let (tx, rx) = oneshot::channel();
            state.waiters[priority.lane()].push_back(tx);
            rx
        };
        // The sender sits in `waiters` until `release` sends on it, and the
        // semaphore outlives this borrow, so it is never dropped unsent.
        rx.blocking_recv()
            .expect("a waiter's sender is only ever consumed by sending");
        PriorityPermit { semaphore: self }
    }

    /// How many waiters are queued and still wanted, in every lane: a waiter
    /// whose request was dropped is not counted. For tests that must know a
    /// request has reached the queue before they let a permit go.
    #[cfg(test)]
    pub(crate) fn waiting(&self) -> usize {
        let state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state
            .waiters
            .iter()
            .flatten()
            .filter(|waiter| !waiter.is_closed())
            .count()
    }

    fn release(&self) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        for lane in &mut state.waiters {
            while let Some(waiter) = lane.pop_front() {
                if waiter.send(()).is_ok() {
                    return;
                }
                // Waiter dropped before waking; skip without consuming a permit.
            }
        }
        state.available += 1;
    }
}

#[derive(Debug)]
pub(crate) struct PriorityAcquire<'a> {
    semaphore: &'a PrioritySemaphore,
    rx: Option<oneshot::Receiver<()>>,
    granted: bool,
    completed: bool,
}

impl<'a> Future for PriorityAcquire<'a> {
    type Output = PriorityPermit<'a>;

    fn poll(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        if self.granted {
            self.completed = true;
            return Poll::Ready(PriorityPermit {
                semaphore: self.semaphore,
            });
        }
        let rx = self
            .rx
            .as_mut()
            .expect("pending PriorityAcquire always holds receiver");
        match Pin::new(rx).poll(cx) {
            Poll::Ready(Ok(())) => {
                self.granted = true;
                self.completed = true;
                self.rx = None;
                Poll::Ready(PriorityPermit {
                    semaphore: self.semaphore,
                })
            }
            Poll::Ready(Err(_)) => {
                unreachable!("a waiter's sender is only ever consumed by sending")
            }
            Poll::Pending => Poll::Pending,
        }
    }
}

impl Drop for PriorityAcquire<'_> {
    fn drop(&mut self) {
        if self.completed {
            return;
        }
        if self.granted {
            self.semaphore.release();
            return;
        }
        if let Some(mut rx) = self.rx.take() {
            // Close receiver first so a concurrent release() sees send() fail;
            // if release() already sent before close(), return the permit now.
            rx.close();
            if rx.try_recv().is_ok() {
                self.semaphore.release();
            }
        }
    }
}

#[derive(Debug)]
pub(crate) struct PriorityPermit<'a> {
    semaphore: &'a PrioritySemaphore,
}

impl Drop for PriorityPermit<'_> {
    fn drop(&mut self) {
        self.semaphore.release();
    }
}

#[cfg(test)]
mod tests;
