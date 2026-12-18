package sql

import "core:sync"

// Conn is an explicitly checked-out connection from the pool.
// The caller owns it and must return it with checkin().
// All operations on a Conn use its underlying connection directly —
// no pool interaction until checkin.
Conn :: struct {
	db:     ^DB,
	handle: Conn_Handle,
	driver: ^Driver,
	// id names this checkout. Hand it to another thread for interrupt; it
	// goes stale (interrupt becomes a no-op) once the Conn is checked in.
	id:     Checkout_Id,
	_pc:    ^Pool_Conn,
}

// checkout acquires a connection from the pool.
// The caller must call checkin() when done.
checkout :: proc(db: ^DB) -> (Conn, Error) {
	pc, err := pool_acquire(db)
	if err != nil {return {}, err}
	return Conn{db = db, handle = pc.handle, driver = db.driver, id = pc.checkout, _pc = pc}, nil
}

// checkin returns a connection to the pool.
checkin :: proc(conn: ^Conn) -> Error {
	pool_release(conn.db, conn._pc)
	conn^ = {} // zero out to prevent use-after-checkin
	return nil
}

@(private)
conn_exec :: proc(
	conn: ^Conn,
	query_str: string,
	args: ..Value,
	loc := #caller_location,
) -> (
	Result,
	Error,
) {
	result, err := conn.driver.exec(conn.handle, query_str, args)
	if err != nil {return {}, with_query(err, query_str, loc)}
	return result, nil
}

@(private)
conn_query :: proc(
	conn: ^Conn,
	query_str: string,
	args: ..Value,
	loc := #caller_location,
) -> (
	Rows,
	Error,
) {
	handle, err := conn.driver.query(conn.handle, query_str, args)
	if err != nil {return {}, with_query(err, query_str, loc)}

	// Rows from an explicit Conn do NOT release the connection.
	// The caller manages the Conn lifecycle separately.
	return Rows {
			db = nil,
			handle = handle,
			driver = conn.driver,
			query = query_str,
			loc = loc,
		}, nil
}

// --- Advisory locking ---
//
// A session-scoped, application-defined lock for coordinating work (e.g. schema
// migrations) across processes. The lock is tied to this connection, so hold
// the same Conn for the duration and release with advisory_unlock on it. See
// the driver contract for details.

// supports_advisory_lock reports whether the connection's driver implements
// advisory locking. Callers that need cross-process coordination should branch
// on this rather than assuming a lock was taken.
supports_advisory_lock :: proc(conn: ^Conn) -> bool {
	return conn.driver.lock != nil && conn.driver.unlock != nil
}

// advisory_lock acquires the driver's advisory lock on this connection,
// blocking until it is granted. It is a no-op (returns nil) if the driver does
// not support locking — check supports_advisory_lock first if that distinction
// matters.
advisory_lock :: proc(conn: ^Conn, key: i64) -> Error {
	if conn.driver.lock == nil {return nil}
	return conn.driver.lock(conn.handle, key)
}

// advisory_unlock releases a lock previously taken with advisory_lock on the
// same connection. No-op (returns nil) if the driver does not support locking.
advisory_unlock :: proc(conn: ^Conn, key: i64) -> Error {
	if conn.driver.unlock == nil {return nil}
	return conn.driver.unlock(conn.handle, key)
}

// --- Cancellation ---
//
// interrupt aborts whatever statement is currently running on a checked-out
// connection, from another thread: a watchdog/event-loop thread aborts a slow
// query running on a worker. The interrupted call returns a Driver_Error. No-op
// if the driver does not support it (check supports_interrupt). See the driver
// contract.
//
// It takes a Checkout_Id (Conn.id) rather than a Conn_Handle because the
// connection is owned by another thread, which may check it in at any moment.
// A raw handle cannot survive that: the pool may close the connection (freeing
// the handle) or give it to the next checkout (whose query a late interrupt
// would wrongly abort). A Checkout_Id is only honoured while that exact
// checkout is live, and checkin waits for an in-flight interrupt on it to
// return before the connection is closed or reused.

// supports_interrupt reports whether the DB's driver can abort a running query.
supports_interrupt :: proc(db: ^DB) -> bool {
	return db.driver.interrupt != nil
}

// interrupt aborts any statement currently executing under checkout id. Safe
// to call from any thread, and racing the owner's checkin: once that checkout
// has been returned, it is a no-op. Not valid after sql.close(db) has returned.
//
// Driver caveat: PostgreSQL's cancel is processed asynchronously by the
// server, so a cancel sent just as a query finishes can still abort the next
// statement on the same session; libpq and every other PG client share this
// protocol limitation.
interrupt :: proc(db: ^DB, id: Checkout_Id) {
	if db.driver.interrupt == nil || id == 0 {return}

	sync.mutex_lock(&db.mu)
	pc, ok := db.active[id]
	if !ok {
		sync.mutex_unlock(&db.mu)
		return
	}
	// Pin the checkout so checkin waits for us; call the driver without the
	// pool lock (a networked cancel may block on connect).
	pc.interrupting += 1
	handle := pc.handle
	sync.mutex_unlock(&db.mu)

	db.driver.interrupt(handle)

	sync.mutex_lock(&db.mu)
	pc.interrupting -= 1
	if pc.interrupting == 0 {
		sync.cond_broadcast(&db.cond)
	}
	sync.mutex_unlock(&db.mu)
}
