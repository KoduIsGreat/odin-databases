// Concurrency tests for the sql connection pool: DB close vs. checked-out
// connections, and cross-thread interrupt vs. connection close.
//
// These use a "probe" driver whose connections are never freed on close_conn:
// they are only marked dead. Touching a dead connection (interrupting it) is
// then detected deterministically instead of being a silent use-after-free.
package sql_tests

import "base:runtime"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import drv "database:driver"
import sql "database:sql"

PROBE_ALIVE :: 1
PROBE_DEAD :: 2

Probe_Conn :: struct {
	state: int, // atomic: PROBE_ALIVE / PROBE_DEAD
}

Probe :: struct {
	driver:            drv.Driver,
	mu:                sync.Mutex,
	conns:             [dynamic]^Probe_Conn, // every conn ever opened; freed by probe_destroy
	opened:            int, // atomic
	closed:            int, // atomic
	interrupts:        int, // atomic: interrupts that reached a live conn
	interrupt_on_dead: int, // atomic: interrupts that touched a closed conn (the bug)
	interrupt_delay:   time.Duration, // widens the interrupt-vs-close race window
}

probe_make :: proc() -> ^Probe {
	p := new(Probe, runtime.heap_allocator())
	p.conns = make([dynamic]^Probe_Conn, runtime.heap_allocator())
	p.driver = drv.Driver {
		open       = probe_open,
		close_conn = probe_close_conn,
		interrupt  = probe_interrupt,
		data       = p,
	}
	return p
}

probe_destroy :: proc(p: ^Probe) {
	for c in p.conns {
		free(c, runtime.heap_allocator())
	}
	delete(p.conns)
	free(p, runtime.heap_allocator())
}

// The driver's own globals are reached through `data`, but interrupt/close only
// get a handle, so each conn needs a way back to its probe.
Probe_Conn_Full :: struct {
	using base: Probe_Conn,
	probe:      ^Probe,
}

@(private = "file")
probe_open :: proc(data: rawptr, dsn: string, allocator: runtime.Allocator) -> (drv.Conn_Handle, drv.Error) {
	p := cast(^Probe)data
	c := new(Probe_Conn_Full, runtime.heap_allocator())
	c.probe = p
	sync.atomic_store(&c.state, PROBE_ALIVE)
	sync.mutex_lock(&p.mu)
	append(&p.conns, &c.base)
	sync.mutex_unlock(&p.mu)
	sync.atomic_add(&p.opened, 1)
	return drv.Conn_Handle(c), nil
}

@(private = "file")
probe_close_conn :: proc(h: drv.Conn_Handle) -> drv.Error {
	c := cast(^Probe_Conn_Full)h
	sync.atomic_store(&c.state, PROBE_DEAD)
	sync.atomic_add(&c.probe.closed, 1)
	return nil
}

@(private = "file")
probe_interrupt :: proc(h: drv.Conn_Handle) {
	c := cast(^Probe_Conn_Full)h
	p := c.probe
	ok := sync.atomic_load(&c.state) == PROBE_ALIVE
	if p.interrupt_delay > 0 {
		time.sleep(p.interrupt_delay)
	}
	// The conn must stay alive for the whole driver call, not just at entry.
	ok = ok && sync.atomic_load(&c.state) == PROBE_ALIVE
	if ok {
		sync.atomic_add(&p.interrupts, 1)
	} else {
		sync.atomic_add(&p.interrupt_on_dead, 1)
	}
}

// --- close vs. checked-out connections --------------------------------------

Close_Race :: struct {
	db:          ^sql.DB,
	checked_out: sync.Sema,
	checkin_at:  time.Tick, // atomic-ish: written before checkin, read after close returns
	waiter_err:  sql.Error,
	waiter_done: bool, // atomic
}

// close must not free the DB while a connection is checked out, nor while
// another thread is blocked waiting for one. It waits for checked-out
// connections to come back (closing them as they do) and wakes waiters with
// Pool_Closed, then frees.
@(test)
test_close_waits_for_checked_out_conns :: proc(t: ^testing.T) {
	p := probe_make()
	defer probe_destroy(p)

	db, err := sql.open(&p.driver, "probe")
	testing.expect_value(t, err, nil)
	sql.set_max_open_conns(db, 1)

	r := Close_Race{db = db}

	holder := thread.create_and_start_with_poly_data(&r, proc(r: ^Close_Race) {
		conn, err := sql.checkout(r.db)
		assert(err == nil)
		sync.sema_post(&r.checked_out)
		time.sleep(100 * time.Millisecond)
		r.checkin_at = time.tick_now()
		sql.checkin(&conn)
	})
	defer thread.destroy(holder)

	sync.sema_wait(&r.checked_out)

	// Blocks in checkout: max_open is 1 and the holder has it.
	waiter := thread.create_and_start_with_poly_data(&r, proc(r: ^Close_Race) {
		conn, err := sql.checkout(r.db)
		if err == nil {
			sql.checkin(&conn)
		}
		r.waiter_err = err
		sync.atomic_store(&r.waiter_done, true)
	})
	defer thread.destroy(waiter)

	time.sleep(20 * time.Millisecond) // let the waiter block

	sql.close(db)
	closed_at := time.tick_now()

	thread.join(holder)
	thread.join(waiter)

	testing.expect(t, r.checkin_at != {} && time.tick_diff(r.checkin_at, closed_at) >= 0,
		"close returned before the checked-out connection was returned")
	testing.expect(t, sync.atomic_load(&r.waiter_done), "waiter did not finish")
	testing.expect_value(t, r.waiter_err, sql.Error(sql.General_Error.Pool_Closed))
	testing.expect_value(t, sync.atomic_load(&p.closed), sync.atomic_load(&p.opened))
}

// --- interrupt vs. connection close ------------------------------------------

Interrupt_Race :: struct {
	db:      ^sql.DB,
	current: sql.Checkout_Id, // atomic: the worker's live checkout, or 0
	done:    bool, // atomic
}

// A watchdog interrupting a worker's connection must never reach the driver
// with a connection the pool has already closed. max_idle = 0 makes every
// checkin close its connection, so the race is hit on nearly every iteration.
@(test)
test_interrupt_never_touches_closed_conn :: proc(t: ^testing.T) {
	p := probe_make()
	defer probe_destroy(p)
	p.interrupt_delay = 20 * time.Microsecond

	db, err := sql.open(&p.driver, "probe")
	testing.expect_value(t, err, nil)
	defer sql.close(db)
	sql.set_max_idle_conns(db, 0)

	r := Interrupt_Race{db = db}

	worker := thread.create_and_start_with_poly_data(&r, proc(r: ^Interrupt_Race) {
		for _ in 0 ..< 2000 {
			conn, err := sql.checkout(r.db)
			assert(err == nil)
			sync.atomic_store(&r.current, conn.id)
			time.sleep(5 * time.Microsecond) // "the query"
			sync.atomic_store(&r.current, 0)
			sql.checkin(&conn)
		}
		sync.atomic_store(&r.done, true)
	})
	defer thread.destroy(worker)

	for !sync.atomic_load(&r.done) {
		if id := sync.atomic_load(&r.current); id != 0 {
			sql.interrupt(db, id)
		}
	}
	thread.join(worker)

	testing.expect(t, sync.atomic_load(&p.interrupts) > 0, "race never exercised")
	testing.expect_value(t, sync.atomic_load(&p.interrupt_on_dead), 0)
}
