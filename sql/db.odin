package sql

import "core:mem"
import "core:sync"
import "core:time"

// --- Overloaded public API ---
// These dispatch on the first parameter type (^DB, ^Conn, ^Tx).

exec :: proc {
	db_exec,
	conn_exec,
	tx_exec,
}
query :: proc {
	db_query,
	conn_query,
	tx_query,
}
prepare :: proc {
	conn_prepare,
	tx_prepare,
}
begin :: proc {
	db_begin,
	conn_begin,
}
query_row :: proc {
	db_query_row,
	conn_query_row,
	tx_query_row,
}

// --- DB ---

// DB is a database handle with an underlying connection pool.
// It is safe to use from multiple threads. The allocator passed to open must
// therefore be thread-safe too (the default heap allocator is; an arena is not).
//
// Pool semantics:
//   - max_open = 0 (default): unlimited; acquire never blocks.
//   - max_open > 0: acquire blocks on a condvar when the cap is reached.
//     wait_timeout caps the block (0 = wait forever); Pool_Error.Timeout is
//     returned once it expires.
//
// Every open connection is tracked by a Pool_Conn entry, and every checkout of
// one gets a unique Checkout_Id. interrupt goes through that id (never a raw
// handle), so it can only reach a connection that is still checked out by the
// checkout it names; see interrupt.
DB :: struct {
	driver:        ^Driver,
	dsn:           string,
	allocator:     mem.Allocator,

	// Pool state — protected by mu. cond is broadcast on every state change
	// (release, close, cap change, interrupt done): it has several kinds of
	// waiters (acquirers, close, releasers waiting out an interrupt), so a
	// single signal could wake the wrong one.
	mu:            sync.Mutex,
	cond:          sync.Cond,
	free_conns:    [dynamic]^Pool_Conn,
	active:        map[Checkout_Id]^Pool_Conn, // checked-out connections
	next_checkout: Checkout_Id,
	num_open:      int, // being opened, idle, or checked out; drops only once fully closed
	waiters:       int, // threads blocked in pool_acquire's cond wait
	max_open:      int,
	max_idle:      int,
	max_lifetime:  time.Duration,
	wait_timeout:  time.Duration,
	closed:        bool,
}

// Checkout_Id identifies one checkout of a pooled connection. It is unique for
// the lifetime of the DB (never reused), so it goes stale the moment that
// checkout is returned — unlike a Conn_Handle, which the next checkout of the
// same connection (or, after close, an unrelated new connection) shares.
Checkout_Id :: distinct u64

// Pool_Conn is the pool's record of one open connection. Stable address from
// open until the connection is closed.
@(private)
Pool_Conn :: struct {
	handle:       Conn_Handle,
	created_at:   time.Time,
	checkout:     Checkout_Id, // current checkout, 0 while idle
	interrupting: int, // in-flight interrupt calls into the driver (under db.mu)
}

// open creates a new DB handle. No connections are opened until first use.
// The provided allocator is used for pool internals and driver connections,
// from whichever thread opens a connection, so it must be thread-safe.
// Scan output (cloned strings and []byte) uses context.allocator at the
// call site, so callers can control scan memory separately (e.g. with an arena).
open :: proc(driver: ^Driver, dsn: string, allocator := context.allocator) -> (^DB, Error) {
	db := new(DB, allocator)
	db.driver = driver
	db.dsn = dsn
	db.allocator = allocator
	db.max_open = 0 // unlimited
	db.max_idle = 2
	db.free_conns = make([dynamic]^Pool_Conn, allocator)
	db.active = make(map[Checkout_Id]^Pool_Conn, allocator)
	return db, nil
}

// close closes the database and frees it.
//
// New checkouts fail with Pool_Closed from the moment close starts, and
// threads already blocked waiting for a connection are woken with Pool_Closed.
// Idle connections are closed immediately. Connections still checked out (a
// Conn, an open Rows, a Tx) are closed as they are returned: close BLOCKS
// until every one of them has been, so the DB is never freed under a thread
// still using it. Returning them after close has started is therefore allowed
// and required; using the DB in any way after close has returned is not.
close :: proc(db: ^DB) -> Error {
	sync.mutex_lock(&db.mu)
	if db.closed {
		sync.mutex_unlock(&db.mu)
		return General_Error.Pool_Closed
	}
	db.closed = true
	idle := db.free_conns
	db.free_conns = nil
	sync.cond_broadcast(&db.cond) // wake acquirers so they observe `closed`
	sync.mutex_unlock(&db.mu)

	// Idle connections are unreachable by anyone else now; close them
	// without holding the lock.
	for pc in idle {
		pool_close_conn(db, pc)
	}
	delete(idle)

	sync.mutex_lock(&db.mu)
	db.num_open -= len(idle)
	for db.num_open > 0 || db.waiters > 0 {
		sync.cond_wait(&db.cond, &db.mu)
	}
	sync.mutex_unlock(&db.mu)

	delete(db.active)
	free(db, db.allocator)
	return nil
}

// --- Pool configuration ---

set_max_open_conns :: proc(db: ^DB, n: int) {
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)
	db.max_open = n
	sync.cond_broadcast(&db.cond) // raising the cap may unblock waiters
}

// set_max_idle_conns updates the idle cap and closes any excess connections.
set_max_idle_conns :: proc(db: ^DB, n: int) {
	sync.mutex_lock(&db.mu)
	db.max_idle = n
	to_close: [dynamic]^Pool_Conn
	for len(db.free_conns) > n {
		append(&to_close, pop(&db.free_conns))
	}
	sync.mutex_unlock(&db.mu)

	pool_close_idle(db, to_close[:])
	delete(to_close)
}

set_conn_max_lifetime :: proc(db: ^DB, d: time.Duration) {
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)
	db.max_lifetime = d
}

// set_conn_wait_timeout caps how long pool_acquire will block when max_open
// is reached. 0 (default) means wait forever; any positive duration returns
// Pool_Error.Timeout once exceeded.
set_conn_wait_timeout :: proc(db: ^DB, d: time.Duration) {
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)
	db.wait_timeout = d
}

// prune_idle closes every idle connection in the pool. Connections that
// are currently checked out are unaffected.
prune_idle :: proc(db: ^DB) {
	sync.mutex_lock(&db.mu)
	to_close := db.free_conns
	db.free_conns = make([dynamic]^Pool_Conn, db.allocator)
	sync.mutex_unlock(&db.mu)

	pool_close_idle(db, to_close[:])
	delete(to_close)
}

// --- Convenience operations (auto checkout/checkin) ---

ping :: proc(db: ^DB) -> Error {
	pc, err := pool_acquire(db)
	if err != nil {return err}
	defer pool_release(db, pc)
	return db.driver.ping(pc.handle)
}

@(private)
db_exec :: proc(
	db: ^DB,
	query_str: string,
	args: ..Value,
	loc := #caller_location,
) -> (
	Result,
	Error,
) {
	pc, err := pool_acquire(db)
	if err != nil {return {}, err}
	defer pool_release(db, pc)
	result, eerr := db.driver.exec(pc.handle, query_str, args)
	if eerr != nil {return {}, with_query(eerr, query_str, loc)}
	return result, nil
}

// Convenience query — the returned Rows owns the connection and
// releases it back to the pool on rows_close().
@(private)
db_query :: proc(
	db: ^DB,
	query_str: string,
	args: ..Value,
	loc := #caller_location,
) -> (
	Rows,
	Error,
) {
	pc, cerr := pool_acquire(db)
	if cerr != nil {return {}, cerr}

	handle, qerr := db.driver.query(pc.handle, query_str, args)
	if qerr != nil {
		pool_release(db, pc)
		return {}, with_query(qerr, query_str, loc)
	}

	return Rows {
			db         = db, // non-nil = Rows owns the conn
			_pc        = pc,
			handle     = handle,
			driver     = db.driver,
			query      = query_str,
			loc        = loc,
		}, nil
}

// --- Connection pool internals ---

// pool_acquire checks out a connection: an idle one (LIFO) if available,
// else a newly opened one. The returned entry is registered as checked out
// under a fresh Checkout_Id and must be handed back to pool_release or
// pool_discard exactly once.
//
// When max_open is reached the call blocks on db.cond until a release
// signals it, the DB is closed, or wait_timeout expires (0 = forever).
@(private)
pool_acquire :: proc(db: ^DB) -> (^Pool_Conn, Error) {
	sync.mutex_lock(&db.mu)
	defer sync.mutex_unlock(&db.mu)

	deadline: time.Time
	have_deadline := false

	for {
		if db.closed {
			return nil, General_Error.Pool_Closed
		}

		now := time.now()

		// Try to reuse a pooled connection (LIFO — freshest first).
		// Skip + close any that exceeded max_lifetime.
		for len(db.free_conns) > 0 {
			pc := pop(&db.free_conns)
			if db.max_lifetime > 0 && time.diff(pc.created_at, now) > db.max_lifetime {
				// Closing under the lock is acceptable — close_conn is a
				// quick C call, and releasing the lock here would re-open
				// the race for other acquirers. An idle conn has no
				// checkout, so no interrupt can be in flight on it.
				pool_close_conn(db, pc)
				db.num_open -= 1
				continue
			}
			pool_lease(db, pc)
			return pc, nil
		}

		if db.max_open == 0 || db.num_open < db.max_open {
			db.num_open += 1 // reserve the slot; close waits for it
			driver := db.driver
			sync.mutex_unlock(&db.mu)
			handle, err := driver.open(driver.data, db.dsn, db.allocator)
			pc: ^Pool_Conn
			if err == nil {
				pc = new(Pool_Conn, db.allocator)
				pc.handle = handle
				pc.created_at = now
			}
			sync.mutex_lock(&db.mu)
			if err != nil {
				db.num_open -= 1
				sync.cond_broadcast(&db.cond)
				return nil, err
			}
			if db.closed {
				// close started while we were opening: don't hand out a
				// connection from a closing DB.
				sync.mutex_unlock(&db.mu)
				pool_close_conn(db, pc)
				sync.mutex_lock(&db.mu)
				db.num_open -= 1
				sync.cond_broadcast(&db.cond)
				return nil, General_Error.Pool_Closed
			}
			pool_lease(db, pc)
			return pc, nil
		}

		// max_open reached — block on cond until a release or close. Counted
		// in db.waiters so close can't free the DB (and the mutex/cond in it)
		// before this thread has left the wait.
		db.waiters += 1
		timed_out := false
		if db.wait_timeout > 0 {
			if !have_deadline {
				deadline = time.time_add(now, db.wait_timeout)
				have_deadline = true
			}
			remaining := time.diff(now, deadline)
			if remaining <= 0 {
				timed_out = true
			} else {
				_ = sync.cond_wait_with_timeout(&db.cond, &db.mu, remaining)
			}
		} else {
			sync.cond_wait(&db.cond, &db.mu)
		}
		db.waiters -= 1
		if db.closed {
			sync.cond_broadcast(&db.cond) // close may be waiting on waiters == 0
		}
		if timed_out {
			return nil, General_Error.Pool_Timeout
		}
		// Loop re-checks closed, free list, and deadline.
	}
}

// pool_lease registers pc as checked out under a fresh id. Caller holds db.mu.
@(private)
pool_lease :: proc(db: ^DB, pc: ^Pool_Conn) {
	db.next_checkout += 1
	pc.checkout = db.next_checkout
	db.active[pc.checkout] = pc
}

// pool_unlease ends pc's checkout: from here on interrupt can no longer find
// it, and once the wait below returns no interrupt is still inside the driver
// on it either — so the connection can safely be closed or handed to the next
// checkout (a late interrupt must not abort someone else's query). Caller
// holds db.mu; the wait may release it temporarily.
@(private)
pool_unlease :: proc(db: ^DB, pc: ^Pool_Conn) {
	delete_key(&db.active, pc.checkout)
	pc.checkout = 0
	for pc.interrupting > 0 {
		sync.cond_wait(&db.cond, &db.mu)
	}
}

// pool_close_conn closes the driver connection and frees its entry. Does not
// touch pool accounting; callers adjust num_open (under db.mu) after it.
@(private)
pool_close_conn :: proc(db: ^DB, pc: ^Pool_Conn) {
	db.driver.close_conn(pc.handle)
	free(pc, db.allocator)
}

// pool_close_idle closes connections already removed from the free list, then
// accounts for them. Called without db.mu held.
@(private)
pool_close_idle :: proc(db: ^DB, conns: []^Pool_Conn) {
	if len(conns) == 0 {return}
	for pc in conns {
		pool_close_conn(db, pc)
	}
	sync.mutex_lock(&db.mu)
	db.num_open -= len(conns)
	sync.cond_broadcast(&db.cond)
	sync.mutex_unlock(&db.mu)
}

// pool_release ends a checkout and returns the connection to the idle list,
// or closes it if the DB is closing or the idle list is full.
@(private)
pool_release :: proc(db: ^DB, pc: ^Pool_Conn) {
	sync.mutex_lock(&db.mu)
	pool_unlease(db, pc)

	if !db.closed && len(db.free_conns) < db.max_idle {
		append(&db.free_conns, pc)
		sync.cond_broadcast(&db.cond)
		sync.mutex_unlock(&db.mu)
		return
	}
	sync.mutex_unlock(&db.mu)
	pool_close_checked_in(db, pc)
}

// pool_discard ends a checkout and closes the connection unconditionally
// instead of returning it to the pool. Used when the connection is known to
// be in a bad state (e.g. a failed commit / rollback) and must not be reused.
@(private)
pool_discard :: proc(db: ^DB, pc: ^Pool_Conn) {
	sync.mutex_lock(&db.mu)
	pool_unlease(db, pc)
	sync.mutex_unlock(&db.mu)
	pool_close_checked_in(db, pc)
}

// pool_close_checked_in closes an unleased connection, and only then drops it
// from num_open: a closing DB waits for num_open == 0, so it must not be
// freed while this thread still needs db.mu / db.driver. Called without db.mu.
@(private)
pool_close_checked_in :: proc(db: ^DB, pc: ^Pool_Conn) {
	pool_close_conn(db, pc)
	sync.mutex_lock(&db.mu)
	db.num_open -= 1
	sync.cond_broadcast(&db.cond)
	sync.mutex_unlock(&db.mu)
}
