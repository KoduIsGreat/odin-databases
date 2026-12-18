package exec

import "base:intrinsics"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import "database:sql"
import sqlite "database:drivers/sqlite"

// --- test 1: a job runs blocking sql and a waiter reads its result ---

Setup_Job :: struct {
	using base: Job,
	n:          i64,
}

setup_run :: proc(jb: ^Job, conn: ^sql.Conn) {
	j := cast(^Setup_Job)jb
	if _, e := sql.exec(conn, "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER)"); e != nil {
		j.err = e
		return
	}
	for v in ([]i64{10, 20, 30}) {
		if _, e := sql.exec(conn, "INSERT INTO t (v) VALUES (?)", v); e != nil {
			j.err = e
			return
		}
	}
	row := sql.query_row(conn, "SELECT count(*) FROM t")
	defer sql.close_row(&row)
	n: i64
	if e := sql.scan(&row, &n); e != nil {
		j.err = e
		return
	}
	j.n = n
}

@(test)
test_submit_and_wait :: proc(t: ^testing.T) {
	db, oerr := sql.open(&sqlite.driver, ":memory:")
	testing.expect_value(t, oerr, nil)

	ex: Executor
	executor_init(&ex, db, 1, 1, 4)
	defer executor_shutdown(&ex)

	j := new_job(&ex, Setup_Job)
	j.on_done = signal_done
	j.run = setup_run
	testing.expect(t, submit_db(&ex, &j.base))

	wait(&j.base)
	testing.expect_value(t, j.err, nil)
	testing.expect_value(t, j.n, i64(3))
	job_destroy(&j.base)
}

// --- test 2: a multi-statement transaction runs on one pinned connection ---

Tx_Job :: struct {
	using base: Job,
	n:          i64,
}

tx_run :: proc(jb: ^Job, conn: ^sql.Conn) {
	j := cast(^Tx_Job)jb
	if _, e := sql.exec(conn, "CREATE TABLE t (id INTEGER PRIMARY KEY)"); e != nil {
		j.err = e
		return
	}
	tx, terr := sql.begin(conn)
	if terr != nil {
		j.err = terr
		return
	}
	if _, e := sql.exec(&tx, "INSERT INTO t (id) VALUES (1)"); e != nil {
		sql.rollback(&tx)
		j.err = e
		return
	}
	if _, e := sql.exec(&tx, "INSERT INTO t (id) VALUES (2)"); e != nil {
		sql.rollback(&tx)
		j.err = e
		return
	}
	if e := sql.commit(&tx); e != nil {
		j.err = e
		return
	}
	row := sql.query_row(conn, "SELECT count(*) FROM t")
	defer sql.close_row(&row)
	n: i64
	if e := sql.scan(&row, &n); e != nil {
		j.err = e
		return
	}
	j.n = n
}

@(test)
test_multi_step_tx :: proc(t: ^testing.T) {
	db, oerr := sql.open(&sqlite.driver, ":memory:")
	testing.expect_value(t, oerr, nil)

	ex: Executor
	executor_init(&ex, db, 1, 1, 4)
	defer executor_shutdown(&ex)

	j := new_job(&ex, Tx_Job)
	j.on_done = signal_done
	j.run = tx_run
	testing.expect(t, submit_db(&ex, &j.base))

	wait(&j.base)
	testing.expect_value(t, j.err, nil)
	testing.expect_value(t, j.n, i64(2))
	job_destroy(&j.base)
}

// --- test 3: cooperative cancellation makes a long run bail early ---

Cancel_Job :: struct {
	using base: Job,
	iters:      int,
	bailed:     bool,
}

cancel_run :: proc(jb: ^Job, conn: ^sql.Conn) {
	j := cast(^Cancel_Job)jb
	for i in 0 ..< 200 {
		if is_cancelled(jb) {
			j.bailed = true
			return
		}
		j.iters = i + 1
		time.sleep(2 * time.Millisecond)
	}
}

@(test)
test_cooperative_cancel :: proc(t: ^testing.T) {
	db, oerr := sql.open(&sqlite.driver, ":memory:")
	testing.expect_value(t, oerr, nil)

	ex: Executor
	executor_init(&ex, db, 1, 1, 4)
	defer executor_shutdown(&ex)

	j := new_job(&ex, Cancel_Job)
	j.on_done = signal_done
	j.run = cancel_run
	testing.expect(t, submit_db(&ex, &j.base))

	time.sleep(20 * time.Millisecond)
	cancel(&j.base)

	wait(&j.base)
	testing.expect(t, j.bailed)
	testing.expect(t, j.iters < 200)
	job_destroy(&j.base)
}

// --- test 4: background admission is bounded by bg_cap ---

Bg_Job :: struct {
	using base: Job,
}

bg_run :: proc(jb: ^Job, conn: ^sql.Conn) {
	gate := cast(^sync.Sema)jb.userdata
	sync.sema_wait(gate) // hold the slot until the test releases us
}

@(test)
test_bg_bounded :: proc(t: ^testing.T) {
	db, oerr := sql.open(&sqlite.driver, ":memory:")
	testing.expect_value(t, oerr, nil)

	ex: Executor
	executor_init(&ex, db, 1, 2, 2) // bg_cap = 2
	defer executor_shutdown(&ex)

	gate: sync.Sema

	j1 := new_job(&ex, Bg_Job); j1.run = bg_run; j1.userdata = &gate
	j2 := new_job(&ex, Bg_Job); j2.run = bg_run; j2.userdata = &gate
	j3 := new_job(&ex, Bg_Job); j3.run = bg_run; j3.userdata = &gate

	testing.expect(t, submit_bg(&ex, &j1.base, .IO))
	testing.expect(t, submit_bg(&ex, &j2.base, .IO))
	testing.expect(t, !submit_bg(&ex, &j3.base, .IO)) // at capacity → rejected
	job_destroy(&j3.base) // never submitted; the caller owns it

	sync.sema_post(&gate, 2) // release the two in-flight background jobs
	testing.expect(t, drain(&ex, 2 * time.Second))
}

// --- test 5: by default finish runs on the worker and the job is freed ---

Inc_Job :: struct {
	using base: Job,
}

inc_run :: proc(jb: ^Job, conn: ^sql.Conn) {}

inc_finish :: proc(jb: ^Job) {
	p := cast(^int)jb.userdata
	intrinsics.atomic_add(p, 1)
}

@(test)
test_default_completion :: proc(t: ^testing.T) {
	db, oerr := sql.open(&sqlite.driver, ":memory:")
	testing.expect_value(t, oerr, nil)

	ex: Executor
	executor_init(&ex, db, 2, 1, 4)
	defer executor_shutdown(&ex)

	counter: int
	for _ in 0 ..< 5 {
		j := new_job(&ex, Inc_Job)
		j.run = inc_run
		j.finish = inc_finish
		j.userdata = &counter
		testing.expect(t, submit_db(&ex, &j.base))
	}

	testing.expect(t, drain(&ex, 2 * time.Second))
	testing.expect_value(t, intrinsics.atomic_load(&counter), 5)
}

// --- test 6: graceful shutdown drains queued work instead of dropping it ---

Sleep_Job :: struct {
	using base: Job,
}

sleep_run :: proc(jb: ^Job, conn: ^sql.Conn) {
	time.sleep(20 * time.Millisecond)
	p := cast(^int)jb.userdata
	intrinsics.atomic_add(p, 1)
}

@(test)
test_graceful_shutdown_drains_queue :: proc(t: ^testing.T) {
	db, oerr := sql.open(&sqlite.driver, ":memory:")
	testing.expect_value(t, oerr, nil)

	ex: Executor
	executor_init(&ex, db, 2, 1, 16) // 2 DB workers

	counter: int
	N :: 10
	for _ in 0 ..< N {
		j := new_job(&ex, Sleep_Job)
		j.run = sleep_run
		j.userdata = &counter
		testing.expect(t, submit_db(&ex, &j.base))
	}

	// 10 jobs over 2 workers means ~8 are queued; a graceful shutdown must let
	// them all run rather than dropping the backlog.
	executor_shutdown(&ex, 5 * time.Second)
	testing.expect_value(t, intrinsics.atomic_load(&counter), N)
}

// --- test 7: the pool's completed-task list stays bounded (no per-request leak) ---

noop_run :: proc(jb: ^Job, conn: ^sql.Conn) {}

@(test)
test_done_list_bounded :: proc(t: ^testing.T) {
	db, oerr := sql.open(&sqlite.driver, ":memory:")
	testing.expect_value(t, oerr, nil)

	WORKERS :: 2
	ex: Executor
	executor_init(&ex, db, WORKERS, 1, 4)
	defer executor_shutdown(&ex)

	N :: 60
	for _ in 0 ..< N {
		j := new_job(&ex, Inc_Job)
		j.run = noop_run
		testing.expect(t, submit_db(&ex, &j.base))
	}

	// Wait for everything to run WITHOUT calling drain/reap (those would also
	// clear the done list and mask a leak). Workers reap their own pool per task,
	// so the leftover done-records should be a small constant (≤ one per worker
	// for the last task each ran), never ~N.
	for thread.pool_num_outstanding(&ex.db_pool) > 0 {
		time.sleep(1 * time.Millisecond)
	}
	done := thread.pool_num_done(&ex.db_pool)
	testing.expect(t, done <= WORKERS, "completed-task list grew unbounded — worker reap missing")
}

// --- a job cancelled while still queued never runs ---

Queued_Job :: struct {
	using base: Job,
	ran:        bool, // atomic
}

queued_blocker_run :: proc(jb: ^Job, conn: ^sql.Conn) {
	gate := cast(^sync.Sema)jb.userdata
	sync.sema_wait(gate) // occupy the only DB worker until released
}

queued_run :: proc(jb: ^Job, conn: ^sql.Conn) {
	j := cast(^Queued_Job)jb
	intrinsics.atomic_store(&j.ran, true)
}

@(test)
test_cancelled_before_start_skips_run :: proc(t: ^testing.T) {
	db, oerr := sql.open(&sqlite.driver, ":memory:")
	testing.expect_value(t, oerr, nil)

	ex: Executor
	executor_init(&ex, db, 1, 1, 4)
	defer executor_shutdown(&ex)

	gate: sync.Sema
	blocker := new_job(&ex, Queued_Job)
	blocker.on_done = signal_done
	blocker.run = queued_blocker_run
	blocker.userdata = &gate
	testing.expect(t, submit_db(&ex, &blocker.base))

	j := new_job(&ex, Queued_Job)
	j.on_done = signal_done
	j.run = queued_run
	testing.expect(t, submit_db(&ex, &j.base)) // queued behind the blocker
	cancel(&j.base) // e.g. its deadline fired while it waited

	sync.sema_post(&gate)
	wait(&blocker.base)
	wait(&j.base) // still completes (on_done runs)...
	testing.expect(t, !intrinsics.atomic_load(&j.ran)) // ...without running
	job_destroy(&blocker.base)
	job_destroy(&j.base)
}

// --- run's temp allocations are reclaimed with the job, not leaked per worker ---

Temp_Job :: struct {
	using base: Job,
	temp_is_job_arena: bool,
}

temp_run :: proc(jb: ^Job, conn: ^sql.Conn) {
	j := cast(^Temp_Job)jb
	// Libraries (e.g. sqlbuilder predicates) allocate on context.temp_allocator
	// by default; on a long-lived worker that must not be the thread's own
	// never-freed temp arena.
	j.temp_is_job_arena = context.temp_allocator.data == job_allocator(jb).data
}

@(test)
test_run_temp_allocator_is_job_scoped :: proc(t: ^testing.T) {
	db, oerr := sql.open(&sqlite.driver, ":memory:")
	testing.expect_value(t, oerr, nil)

	ex: Executor
	executor_init(&ex, db, 1, 1, 4)
	defer executor_shutdown(&ex)

	j := new_job(&ex, Temp_Job)
	j.run = temp_run
	j.on_done = signal_done
	testing.expect(t, submit_db(&ex, &j.base))
	wait(&j.base)
	testing.expect(t, j.temp_is_job_arena)
	job_destroy(&j.base)
}
