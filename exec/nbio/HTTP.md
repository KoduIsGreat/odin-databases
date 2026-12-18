# Serving `core:http/server` with `database:exec/nbio`

`core:http/server` runs one `core:nbio` event loop per server thread, and handlers must never block it.
`database:exec` runs the blocking database work on worker threads; `database:exec/nbio` delivers each result back onto the loop thread that owns the request, where the response is written.
A complete, runnable version is [`examples/http`](../../examples/http) (`just http-example run`).

## The shape

Each request becomes a job that embeds `exec_nbio.Request`.

| Callback | Thread | Does |
|---|---|---|
| `run(job, conn)` | DB worker | plain blocking `sql` calls on the worker's pinned connection |
| `finish(job)` | the request's loop | writes the response from the job's outputs |
| `on_timeout(r)` | the request's loop | writes the 504 when the deadline fires first |

Exactly one of `finish` and `on_timeout` runs, so neither needs a guard.
When the deadline wins, the in-flight query is interrupted (`sql.interrupt`), and a job still queued is skipped entirely.

```odin
Http_Job :: struct {
	using req: xn.Request,
	ctx:       ^http.Ctx, // parked until finish/on_timeout responds
}

Get_User_Job :: struct {
	using base: Http_Job,
	id:         i64,
	users:      [dynamic]User, // allocated in the job's arena
}

get_user_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) {
	j := cast(^Get_User_Job)jb
	j.users, j.err = get_users(conn, j.id)
}

get_user_finish :: proc(jb: ^exec.Job) {
	j := cast(^Get_User_Job)jb
	context.temp_allocator = http.temp_allocator(j.ctx) // raw nbio callback
	if j.err != nil { respond_status(j.ctx, .Internal_Server_Error); return }
	if len(j.users) == 0 { respond_status(j.ctx, .Not_Found); return }
	http.respond_json(j.ctx, j.users[0])
}

respond_timeout :: proc(r: ^xn.Request) {
	ctx := (cast(^Http_Job)r).ctx
	context.temp_allocator = http.temp_allocator(ctx)
	respond_status(ctx, .Gateway_Timeout)
}

handle_get_user :: proc(ex: rawptr, ctx: ^http.Ctx) {
	ex := cast(^exec.Executor)ex
	id, ok := http.route_param_int(ctx, "id")
	if !ok { respond_status(ctx, .Bad_Request); return }

	j := exec.new_job(ex, Get_User_Job)
	j.ctx, j.id = ctx, i64(id)
	j.run, j.finish, j.on_timeout = get_user_run, get_user_finish, respond_timeout
	if !xn.submit_db(ex, &j.req, 5 * time.Second) { // 5s deadline
		respond_status(ctx, .Service_Unavailable)   // executor draining
		exec.job_destroy(&j.job)                    // rejected: we still own it
	}
}
```

Register handlers with the executor as user data (`http.handler(&ex, handle_get_user)`), so no global is needed.

## Memory

The job (and its arena, the default `context.allocator` inside `run`) is heap-allocated by `exec.new_job`, not on the request's allocators.
That is deliberate: a deadline answers the request early, after which `core:http` may reuse or free the request's memory while the worker is still running.
Scanned results therefore live in the job's arena; `finish` copies what it sends (`respond_json` marshals into the request's allocator).
The bridge frees the job after `finish`, or, for a job whose deadline answered, when the worker lets go of it.

## Lifecycle and shutdown

One executor serves every server loop: `submit` binds each request to the loop of the calling thread.
A job whose deadline answered never touches its loop again, so a server may drain and destroy its loops while such a job is still running.

Shut down in this order:

1. `http.shutdown` / `shutdown_async` (e.g. on SIGTERM): `listen_and_serve` returns once every in-flight request has been answered.
2. `exec.executor_shutdown(&ex, grace)`: finishes queued work, interrupts what outlives `grace`, joins the workers, closes the DB.

## Caveats

- With pinned connections, a SQLite `:memory:` DSN gives each worker its own empty database; use a file DSN.
- A `run` that ignores `exec.is_cancelled` on a driver without interrupt support keeps its worker busy past the deadline; the client still gets its 504 on time.
