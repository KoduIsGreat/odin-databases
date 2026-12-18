// Package exec_nbio bridges database:exec to core:nbio event loops (and so to
// core:http/server, which runs one per server thread). A worker runs the
// blocking query; the result is then delivered back onto the loop thread that
// submitted the request, where finish writes the response. An optional
// per-request deadline answers early (on_timeout, e.g. a 504) and interrupts
// the in-flight query.
//
// It depends on core:nbio but NOT on any HTTP library: finish() is where a
// handler writes its response, on_timeout() where it writes its 504.
//
// Threading contract:
//
//   - submit, finish, on_timeout and the deadline all run on the LOOP thread
//     that submitted; run() runs on a worker thread.
//   - Exactly one of finish and on_timeout runs, decided by an atomic race
//     between the worker returning and the deadline firing:
//       * worker first: the completion is posted to the loop with
//         nbio.next_tick_poly (safe from another thread) and finish runs there.
//         The request is still unanswered at that point, so whatever owns the
//         loop (e.g. an HTTP server draining in-flight requests) keeps it alive
//         until the completion has run.
//       * deadline first: on_timeout answers on the loop, and the job is
//         ABANDONED: when the worker returns it never touches the loop again,
//         which may be gone by then (a server is free to drain and destroy it
//         once every request has been answered). The job is freed by whichever
//         of the worker and the deadline callback lets go of it last.
//
// Embed Request as the first field of your handler job, exactly as you would
// embed exec.Job directly.
package exec_nbio

import "core:nbio"
import "core:sync"
import "core:time"

import "database:exec"

// Request is the job base for nbio-driven handlers.
//
// `loop` is set by submit() to the loop of the calling (handler) thread, so
// this works unchanged whether the server runs one nbio loop or one per core:
// each completion is routed back to the loop that owns its request.
Request :: struct {
	using job:  exec.Job,
	loop:       ^nbio.Event_Loop, // set by submit() to the calling thread's loop
	deadline:   ^nbio.Operation, // armed deadline timer, or nil (loop thread only)
	state:      Request_State, // atomic; see the package doc
	holders:    int, // atomic; abandoned path only: worker + deadline callback
	// on_timeout runs on the loop thread when the deadline fires before the
	// job finished. finish will NOT run for this job; the job is freed by its
	// worker later. Must not touch job outputs (the worker may still be
	// writing them).
	on_timeout: proc(r: ^Request),
}

Request_State :: enum u32 {
	Running, // submitted; neither the worker nor the deadline has finished it
	Done, // the worker won: completion posted to the loop, finish will run
	Abandoned, // the deadline won: on_timeout runs, the last holder frees the job
}

// completer returns an exec.Completer that delivers each finished job back onto
// the loop that submitted it, so a single shared executor can serve any number
// of nbio loops. REQUIRES every job submitted under it to embed Request as its
// first field (and to be submitted via submit/submit_db/submit_io).
//
// The shared executor's allocator must be thread-safe when more than one loop
// submits concurrently, and because abandoned jobs are freed on a worker (the
// default heap allocator is fine).
completer :: proc() -> exec.Completer {
	return exec.Completer{data = nil, notify = on_worker_complete}
}

// submit arms the request and queues it on the given lane. dur > 0 sets a
// deadline: if it elapses before the job finishes, on_timeout runs on the loop
// thread and the in-flight query is interrupted; finish then never runs. MUST
// be called on a thread with a running nbio loop.
//
// Returns false if the executor rejected the job (draining). On false the
// caller still owns the job and MUST free it with exec.job_destroy(&r.job); on
// true, the bridge frees it (after finish, or on its worker if abandoned).
submit :: proc(
	ex: ^exec.Executor,
	r: ^Request,
	lane: exec.Lane,
	dur: time.Duration = 0,
) -> bool {
	r.loop = nbio.current_thread_event_loop()
	sync.atomic_store(&r.state, .Running)
	sync.atomic_store(&r.holders, 2)

	if dur > 0 {
		r.deadline = nbio.timeout_poly(dur, r, on_deadline, r.loop)
	}

	ok: bool
	switch lane {
	case .DB:
		ok = exec.submit_db(ex, &r.job)
	case .IO:
		ok = exec.submit_io(ex, &r.job)
	}

	if !ok {
		if r.deadline != nil {
			nbio.remove(r.deadline)
			r.deadline = nil
		}
		return false
	}
	return true
}

// submit_db / submit_io are lane-specific conveniences over submit.
submit_db :: proc(ex: ^exec.Executor, r: ^Request, dur: time.Duration = 0) -> bool {
	return submit(ex, r, .DB, dur)
}

submit_io :: proc(ex: ^exec.Executor, r: ^Request, dur: time.Duration = 0) -> bool {
	return submit(ex, r, .IO, dur)
}

// on_worker_complete runs on a WORKER thread when run() returns.
@(private)
on_worker_complete :: proc(data: rawptr, job: ^exec.Job) {
	r := cast(^Request)job
	if _, won := sync.atomic_compare_exchange_strong(&r.state, Request_State.Running, Request_State.Done); won {
		// The request is still unanswered, so its loop is still alive.
		nbio.next_tick_poly(r, on_loop_finish, l = r.loop)
		return
	}
	// Abandoned: the deadline answered and the loop may be gone. Never touch
	// it; just let go of the job.
	release_abandoned(r)
}

// release_abandoned drops one of the two holders of an abandoned job (its
// worker, and the deadline callback while it runs on_timeout); the last one
// frees it. Thread-safe.
@(private)
release_abandoned :: proc(r: ^Request) {
	if sync.atomic_sub(&r.holders, 1) == 1 {
		exec.job_destroy(&r.job)
	}
}

// on_loop_finish runs on the LOOP thread for a job the worker finished before
// its deadline. It is terminal: it cancels the pending deadline, runs finish,
// and frees the job.
@(private)
on_loop_finish :: proc(op: ^nbio.Operation, r: ^Request) {
	if r.deadline != nil {
		nbio.remove(r.deadline)
		r.deadline = nil
	}
	if r.finish != nil {
		r.finish(&r.job)
	}
	exec.job_destroy(&r.job)
}

// on_deadline runs on the LOOP thread when the deadline elapses.
@(private)
on_deadline :: proc(op: ^nbio.Operation, r: ^Request) {
	r.deadline = nil // it fired; nothing to remove later
	if _, won := sync.atomic_compare_exchange_strong(&r.state, Request_State.Running, Request_State.Abandoned); !won {
		// The worker finished first and its completion is already queued on
		// this loop: on_loop_finish will run finish and free the job.
		return
	}
	// We still hold the job, so it stays valid until release_abandoned below
	// even if the worker returns meanwhile.
	exec.cancel(&r.job) // cooperative flag + interrupt the running query
	if r.on_timeout != nil {
		r.on_timeout(r)
	}
	release_abandoned(r)
}
