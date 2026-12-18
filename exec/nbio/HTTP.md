# Serving `core:http/server` with `database:exec/nbio`

`core:http/server` runs one `core:nbio` event loop per server thread, and handlers must never block it.
`database:exec` runs the blocking database work on worker threads; `database:exec/nbio` delivers each result back onto the loop thread that owns the request, where the response is written.
[`examples/http`](../../examples/http) is a complete JSON API built this way (`just http-example run`); this page explains its shape.

## The shape

Each route is three steps on two kinds of thread:

| Step | Thread | Does |
|---|---|---|
| handler | the request's loop | parse and validate the request, copy inputs into a job, submit it |
| `run(job, conn)` | DB worker | plain blocking `sql` calls on the worker's pinned connection |
| `finish(job)` | the request's loop | write the response from the job's outputs |

`exec_nbio.submit_db(ex, &job.req, deadline)` sets this up.
If the deadline passes first, `on_timeout` runs instead of `finish` (write a 504) and the in-flight query is interrupted (`sql.interrupt`); a job still queued is skipped entirely.
Exactly one of `finish` and `on_timeout` runs, so neither needs a guard.

The example factors the per-route boilerplate into [`web.odin`](../../examples/http/web.odin): an `Http_Job` base (`xn.Request` plus the `^http.Ctx`), a `submit` that installs a shared `finish` (rebinds the request's temp allocator, maps `sql` errors to a status, then calls the route's `respond`) and a shared 504 `on_timeout`.
A route then reads like this:

```odin
User_Job :: struct {
	using base: Http_Job,
	id:         i64,
	user:       User,
}

handle_get_user :: proc(ex: rawptr, ctx: ^http.Ctx) {
	id, ok := route_id(ctx) // answers 400 itself
	if !ok {return}
	j := new_http_job(cast(^exec.Executor)ex, ctx, User_Job)
	j.id = id
	submit(j.exec, &j.base, get_user_run, user_respond)
}

get_user_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) { // DB worker
	j := cast(^User_Job)jb
	j.user, j.err = find_user(conn, j.id) // No_Row -> 404 in the shared finish
}

user_respond :: proc(jb: ^Http_Job) { // loop thread, success only
	j := cast(^User_Job)jb
	respond_json(j.ctx, j.user)
}
```

Register handlers with the executor as user data (`http.handler(&ex, handle_get_user)`), so no global is needed.

## Memory: who owns what

- The job, and its arena, are heap-allocated by `exec.new_job`, never on the request's allocators.
  A deadline answers the request early, after which `core:http` frees the request's memory while the worker may still be running.
- So `run` must only read inputs the job owns: copy request strings (query params, decoded JSON) into `exec.job_allocator(&j.job)` before submitting.
- Inside `run`, both `context.allocator` and `context.temp_allocator` are the job's arena: scanned rows and library scratch (e.g. sqlbuilder predicates) are freed with the job.
- `finish` copies what it sends: `respond_json` marshals into the request's allocator.
- The bridge frees the job after `finish`, or, for a job whose deadline answered, once neither the worker nor the deadline callback holds it.

## Lifecycle and shutdown

One executor serves every server loop: `submit` binds each request to the loop of the calling thread.
A job whose deadline answered never touches its loop again, so the server may drain and destroy its loops while such a job is still running.

Shut down in this order:

1. `http.shutdown` / `shutdown_async` (e.g. on SIGTERM): `listen_and_serve` returns once every in-flight request has been answered.
2. `exec.executor_shutdown(&ex, grace)`: finishes queued work, interrupts what outlives `grace`, joins the workers, closes the DB.

## SQLite notes

- With pinned connections, a `:memory:` DSN gives each worker its own empty database; use a file.
- Enable WAL (`PRAGMA journal_mode = WAL`, persistent per file) so readers don't block the writer.
- The driver waits up to 5s for another connection's lock (`BUSY_TIMEOUT_MS`) instead of failing with "database is locked".
