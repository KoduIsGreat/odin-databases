// Package exec is an asynchronous execution layer over database:sql. It runs
// blocking database work on a pool of worker threads so a single-threaded
// caller (e.g. a non-blocking HTTP event loop) is never stalled by a query.
//
// The core idea is a Job split into two halves:
//
//   - run(j, conn): the BLOCKING work — runs on a worker thread. It may issue
//     any number of synchronous sql calls (queries, a multi-statement
//     transaction, business logic) against the connection it is handed. This
//     is plain sequential code; the "async" boundary is paid once, here.
//   - finish(j):    DELIVER the result. It must not block or touch the
//     database. By default it runs on the worker right after run, and the job
//     is then freed. A job's on_done hook replaces that default: signal_done
//     hands the job to a thread blocked in wait(); database:exec/nbio's submit
//     installs one that runs finish on the submitting event-loop thread.
//
// Connections are PINNED one-per-DB-worker via the thread pool's start/stop
// hooks (see db_worker_init / db_worker_fini). A run therefore always operates
// on a single, stable connection for its whole duration — which makes
// multi-statement transactions and connection-scoped state (last_insert_rowid,
// temp tables) correct, and makes the connection knowable to a watchdog thread
// for cancellation. The worker->connection map is published once at startup, so
// cancellation reads it without any per-submit bookkeeping.
//
// Two lanes isolate workloads: DB work and outbound I/O (calls to other
// services) draw from separate pools, so a slow external call can never starve
// queries. Fire-and-forget background work goes through a bounded admission
// gate (bg_cap) so a burst cannot saturate the pool.
//
// SQLite note: a pinned-connection executor opens one connection per worker, so
// a ":memory:" DSN gives each worker its OWN empty database. Use a file DSN (or
// a single DB worker) when workers must share data.
package exec

import "base:intrinsics"
import "core:mem"
import "core:mem/virtual"
import "core:sync"
import "core:thread"
import "core:time"

import "database:sql"

// Lane selects which worker pool a job runs on.
//   - .DB: holds a pinned database connection; for queries/transactions.
//   - .IO: holds no connection; for blocking calls to other services.
Lane :: enum {
	DB,
	IO,
}

// Job is the unit of work. Embed it as the FIRST field of your own job struct
// (`using base: exec.Job`) so a pointer to your struct can be passed where a
// ^Job is expected and recovered with a cast inside run/finish. Allocate via
// new_job so the per-job arena and owning allocator are set up.
Job :: struct {
	// --- set by the framework ---
	exec:       ^Executor,
	lane:       Lane,
	background: bool,
	arena:      virtual.Arena, // per-job scratch; scan output lives here
	done:       sync.Sema, // posted by signal_done; waited on by wait()

	// --- provided by the caller ---
	// run executes the blocking work on a worker thread. conn is the worker's
	// pinned connection on the DB lane, or nil on the IO lane.
	run:        proc(j: ^Job, conn: ^sql.Conn),
	// finish delivers the result. May be nil. Must not block or use the DB.
	finish:     proc(j: ^Job),
	// on_done, if set, takes over completion once run returns (on the worker
	// thread): it decides where finish runs and who frees the job. nil = run
	// finish on the worker, then free the job. Ignored for background jobs,
	// which always finish and free on the worker. See signal_done.
	on_done:    proc(j: ^Job),
	userdata:   rawptr, // optional handler payload (alternative to embedding). Named
	// `userdata`, not `user`, so it does not collide with common embedder field names.

	// --- result ---
	err:        sql.Error,

	// --- cancellation (atomic) ---
	cancelled:   bool,
	checkout:    sql.Checkout_Id, // the checkout run() is using, for interrupt; 0 = none
}

// Executor owns the worker pools, the pinned connections, and the background
// admission gate. Construct with executor_init; tear down with executor_shutdown.
Executor :: struct {
	db:      ^sql.DB,
	db_pool: thread.Pool,
	io_pool: thread.Pool,

	// worker->connection map, indexed by the worker's stable thread.user_index.
	// Written once per worker at startup (init hook) and once at shutdown (fini
	// hook clears it); read by cancel_all_inflight. Never written per-submit.
	// Accessed atomically on every side since init/fini and cancellation run on
	// different threads.
	worker_conns: []sql.Checkout_Id,

	draining:    bool, // atomic — stops new admission; signals cooperative cancel
	bg_inflight: int, // atomic — current detached jobs
	bg_cap:      int,
	alloc:       mem.Allocator,
}

// executor_init starts the worker pools. It pins one connection per DB worker
// and sets the sql pool's max_open to db_workers so those checkouts neither
// block nor exceed the budget. io_workers handle the IO lane (no connection).
// bg_cap caps in-flight fire-and-forget jobs. How each job's result is
// delivered is up to whoever submits it (see Job.on_done), so one executor can
// serve event loops, blocking callers and background work at once.
executor_init :: proc(
	ex: ^Executor,
	db: ^sql.DB,
	db_workers: int,
	io_workers: int,
	bg_cap: int,
	allocator := context.allocator,
) {
	ex.db = db
	ex.bg_cap = bg_cap
	ex.alloc = allocator
	ex.worker_conns = make([]sql.Checkout_Id, db_workers, allocator)

	// One pinned connection per DB worker.
	sql.set_max_open_conns(db, db_workers)

	thread.pool_init(&ex.db_pool, allocator, db_workers, db_worker_init, ex, db_worker_fini, ex)
	thread.pool_init(&ex.io_pool, allocator, io_workers)
	thread.pool_start(&ex.db_pool)
	thread.pool_start(&ex.io_pool)
}

// db_worker_init runs once per DB worker, before it processes any task. It
// checks out the worker's pinned connection and publishes its checkout id. Because
// the init hook completes before the worker's task loop begins, any job that
// later runs on this worker is guaranteed to see tls_ok == true.
@(private)
db_worker_init :: proc(t: ^thread.Thread, data: rawptr) {
	ex := cast(^Executor)data
	conn, err := sql.checkout(ex.db)
	if err != nil {
		// Leave tls_ok false: jobs on this worker fail fast (conn_unavailable).
		return
	}
	tls_conn = conn
	tls_ok = true
	intrinsics.atomic_store(&ex.worker_conns[t.user_index], conn.id)
}

// db_worker_fini runs once per DB worker at shutdown (during pool join) and
// returns the pinned connection to the pool — so by the time the join completes,
// every connection is checked in and sql.close is safe.
@(private)
db_worker_fini :: proc(t: ^thread.Thread, data: rawptr) {
	ex := cast(^Executor)data
	if tls_ok {
		sql.checkin(&tls_conn)
		tls_ok = false
	}
	intrinsics.atomic_store(&ex.worker_conns[t.user_index], sql.Checkout_Id(0))
}

// The worker's pinned connection lives in thread-local storage. DB-pool workers
// set it in their init hook; IO-pool workers (and any non-pool thread) leave it
// zero, so tls_ok stays false and run() receives a nil conn there.
@(thread_local) tls_conn: sql.Conn
@(thread_local) tls_ok: bool

// worker_entry is the single task body for every job. It points the context
// (and temp) allocator at the job's arena (so scan output and scratch are
// reclaimed with the job),
// publishes the checkout id for cancellation, runs the work, then routes
// completion: background jobs finish-and-free here; other jobs go to their
// on_done hook, or finish-and-free here when they have none.
@(private)
worker_entry :: proc(t: thread.Task) {
	job := cast(^Job)t.data

	// Both allocators point at the job's arena: results and scratch are
	// reclaimed with the job. The temp allocator matters too: libraries default
	// to it (sqlbuilder predicates, fmt.tprintf), and the worker thread's own
	// temp arena is never freed, so it would grow with every job.
	ctx := context
	ctx.allocator = virtual.arena_allocator(&job.arena)
	ctx.temp_allocator = ctx.allocator
	context = ctx

	conn: ^sql.Conn = nil
	if tls_ok {
		conn = &tls_conn
		intrinsics.atomic_store(&job.checkout, tls_conn.id)
	}

	// A job cancelled while still queued (e.g. its deadline already answered)
	// is skipped: its result would be discarded anyway. Only an individual
	// cancel counts; a draining executor still finishes queued work.
	if job.run != nil && !intrinsics.atomic_load(&job.cancelled) {
		job.run(job, conn)
	}

	intrinsics.atomic_store(&job.checkout, 0)

	// Keep this pool's completed-task list bounded. pool_do_work appends one
	// record per task to tasks_done and only pool_pop_done removes them, so a
	// long-running server (which never calls drain/reap itself) would otherwise
	// leak one Task record per request. Drain here, before complete() — while
	// job is still valid — reaping the pool this worker belongs to.
	reap_pool(pool_for(job.exec, job.lane))

	complete(job)
}

@(private)
complete :: proc(job: ^Job) {
	if job.background {
		ex := job.exec
		finish_and_destroy(job)
		intrinsics.atomic_sub(&ex.bg_inflight, 1)
		return
	}
	if job.on_done != nil {
		job.on_done(job)
		return
	}
	finish_and_destroy(job)
}

@(private)
finish_and_destroy :: proc(job: ^Job) {
	if job.finish != nil {
		job.finish(job)
	}
	job_destroy(job)
}

// signal_done is an on_done hook for blocking callers: it wakes the thread in
// wait(job) and leaves the job intact (finish is NOT run). The waiter reads
// job.err and its outputs, then frees it with job_destroy. Scanned results
// live in the job's arena, so read (or copy) them before destroying.
//
//   j := exec.new_job(&ex, My_Job)
//   j.run = my_run
//   j.on_done = exec.signal_done
//   if !exec.submit_db(&ex, &j.base) { exec.job_destroy(&j.base); return }
//   exec.wait(&j.base)
//   defer exec.job_destroy(&j.base)
signal_done :: proc(job: ^Job) {
	sync.sema_post(&job.done)
}

// wait blocks until a job whose on_done is signal_done has completed.
wait :: proc(job: ^Job) {
	sync.sema_wait(&job.done)
}

// new_job allocates a job of your type T (which must embed Job as its first
// field), wiring its owning allocator, executor, and per-job arena. Set run/
// finish and any inputs, then hand &job.base to a submit_* proc.
new_job :: proc(ex: ^Executor, $T: typeid) -> ^T {
	j := new(T, ex.alloc)
	base := cast(^Job)j
	base.exec = ex
	_ = virtual.arena_init_growing(&base.arena)
	return j
}

// job_allocator returns the job's arena allocator: memory that lives exactly as
// long as the job. run() already allocates there by default (context.allocator
// points at it on the worker). Use it explicitly to copy a job's inputs before
// submitting, when they come from memory that may die first, e.g. an HTTP
// request a deadline can answer (and free) while run() is still reading.
// Owned by one thread at a time: the submitter, then the worker, then whoever
// completes the job.
job_allocator :: proc(job: ^Job) -> mem.Allocator {
	return virtual.arena_allocator(&job.arena)
}

// job_destroy releases a job's arena and the job itself. Called automatically
// by the default completion and the background path; call it yourself after
// wait() (signal_done), or when a submit_* call rejected the job.
job_destroy :: proc(job: ^Job) {
	alloc := job.exec.alloc
	virtual.arena_destroy(&job.arena)
	free(job, alloc)
}

// --- Submission ---

// submit_db queues a job on the DB lane. Returns false if the executor is
// draining (the caller then owns the job — job_destroy it).
submit_db :: proc(ex: ^Executor, job: ^Job) -> bool {
	return dispatch(ex, job, .DB, false)
}

// submit_io queues a job on the IO lane (no database connection). Returns false
// if draining.
submit_io :: proc(ex: ^Executor, job: ^Job) -> bool {
	return dispatch(ex, job, .IO, false)
}

// submit_bg queues detached, fire-and-forget work on the given lane, bounded by
// bg_cap in-flight jobs. Returns false if draining or at capacity — the caller
// then owns the job and decides whether to drop, defer, or shed load. Background
// jobs report via their finish (logging), not a response, and must own their
// inputs (never the request arena of whatever submitted them).
submit_bg :: proc(ex: ^Executor, job: ^Job, lane: Lane) -> bool {
	if intrinsics.atomic_load(&ex.draining) {
		return false
	}
	// Non-blocking admission: claim a slot or reject.
	for {
		cur := intrinsics.atomic_load(&ex.bg_inflight)
		if cur >= ex.bg_cap {
			return false
		}
		if _, ok := intrinsics.atomic_compare_exchange_weak(&ex.bg_inflight, cur, cur + 1); ok {
			break
		}
	}
	if !dispatch(ex, job, lane, true) {
		intrinsics.atomic_sub(&ex.bg_inflight, 1) // dispatch rejected — release the slot
		return false
	}
	return true
}

@(private)
dispatch :: proc(ex: ^Executor, job: ^Job, lane: Lane, background: bool) -> bool {
	if intrinsics.atomic_load(&ex.draining) {
		return false
	}
	// job.exec was already set by new_job; only lane/background are per-submit.
	job.lane = lane
	job.background = background
	thread.pool_add_task(pool_for(ex, lane), ex.alloc, worker_entry, job)
	return true
}

@(private)
pool_for :: proc(ex: ^Executor, lane: Lane) -> ^thread.Pool {
	return &ex.db_pool if lane == .DB else &ex.io_pool
}

// --- Cancellation ---

// is_cancelled reports whether a job has been individually cancelled or the
// executor is draining. Long-running run() bodies should poll it between steps
// to bail out early (cooperative cancellation).
is_cancelled :: proc(job: ^Job) -> bool {
	return intrinsics.atomic_load(&job.cancelled) || intrinsics.atomic_load(&job.exec.draining)
}

// cancel requests cancellation of a single job. Safe to call from any thread.
//   - Still queued: run() is skipped when a worker picks it up; completion
//     still happens as usual (on_done / finish), so the job is not leaked.
//   - Running: sets the cooperative flag (see is_cancelled) and, if the job is
//     mid-query on a connection whose driver supports it, interrupts that query
//     (which returns a driver error). A driver without interrupt support
//     relies on the cooperative flag alone.
//
// LIFETIME: only valid while the executor is running. Do not call cancel (or
// otherwise act on a job) after executor_shutdown has returned — shutdown closes
// the connections, so interrupting one would touch freed memory. In the nbio
// bridge this means the loop must stop processing deadlines before the executor
// is shut down (the usual order: stop the server loop, then executor_shutdown).
cancel :: proc(job: ^Job) {
	intrinsics.atomic_store(&job.cancelled, true)
	if id := intrinsics.atomic_load(&job.checkout); id != 0 {
		sql.interrupt(job.exec.db, id)
	}
}

// cancel_all_inflight interrupts every pinned connection. Used at shutdown to
// unstick workers running slow queries so the pool can join promptly.
@(private)
cancel_all_inflight :: proc(ex: ^Executor) {
	for i in 0 ..< len(ex.worker_conns) {
		if id := intrinsics.atomic_load(&ex.worker_conns[i]); id != 0 {
			sql.interrupt(ex.db, id)
		}
	}
}

// --- Lifecycle ---

// drain waits until no jobs are queued or running on either pool, or until the
// timeout elapses. Returns true if fully drained. Call it before
// executor_shutdown for a graceful stop that lets queued work complete rather
// than dropping it. reap() is called along the way to release finished Task
// records.
drain :: proc(ex: ^Executor, timeout: time.Duration) -> bool {
	start := time.tick_now()
	for thread.pool_num_outstanding(&ex.db_pool) > 0 ||
	    thread.pool_num_outstanding(&ex.io_pool) > 0 {
		if time.tick_since(start) >= timeout {
			return false
		}
		reap(ex)
		time.sleep(1 * time.Millisecond)
	}
	reap(ex)
	return true
}

// reap discards finished Task bookkeeping from both pools. Workers already reap
// their own pool after each task (see worker_entry), so this is mostly used by
// drain/shutdown to clear the residue; our Job memory is freed separately on
// completion.
reap :: proc(ex: ^Executor) {
	reap_pool(&ex.db_pool)
	reap_pool(&ex.io_pool)
}

@(private)
reap_pool :: proc(p: ^thread.Pool) {
	for {
		if _, ok := thread.pool_pop_done(p); !ok {
			break
		}
	}
}

// executor_shutdown stops the executor and closes the database. It marks the
// executor draining (rejecting new submits), then either stops immediately or
// drains gracefully depending on `grace`:
//
//   - grace == 0 (default): interrupt in-flight queries and stop. Queued-but-
//     unstarted tasks are dropped (their job memory is not reclaimed).
//   - grace  > 0: let the workers finish queued + in-flight work for up to
//     `grace`. If they don't finish in time, escalate — interrupt running
//     queries and allow the interrupted ones a final `grace` to return — so the
//     queue empties and nothing is dropped.
//
// It then joins both pools (which runs the fini hooks that check every pinned
// connection back in) and only THEN calls sql.close, since closing frees the DB
// while a live worker could still touch it.
//
// The final pool_join is unconditional: a run() that never returns (an IO-lane
// job that ignores is_cancelled, or a DB query in a driver without interrupt
// support) can still block shutdown indefinitely, since a worker thread cannot
// be force-killed. Escalation only unsticks DB queries the driver can interrupt.
executor_shutdown :: proc(ex: ^Executor, grace: time.Duration = 0) {
	intrinsics.atomic_store(&ex.draining, true)

	if grace > 0 {
		if !drain(ex, grace) {
			cancel_all_inflight(ex) // escalate: unstick slow queries
			drain(ex, grace) // let the interrupted ones return so the queue empties
		}
	} else {
		cancel_all_inflight(ex)
	}

	thread.pool_join(&ex.db_pool)
	thread.pool_join(&ex.io_pool)

	reap(ex)

	sql.close(ex.db) // safe only after the joins: no worker can touch db now

	thread.pool_destroy(&ex.db_pool)
	thread.pool_destroy(&ex.io_pool)
	delete(ex.worker_conns, ex.alloc)
}
