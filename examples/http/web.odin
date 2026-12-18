package http_example

import "core:encoding/json"
import "core:log"
import "core:time"

import http "core:http/server"

import "database:exec"
import xn "database:exec/nbio"
import sql "database:sql"

// The glue between core:http/server handlers and database:exec. Every route
// follows the same shape:
//
//   handler (loop thread)  parse + validate the request, copy inputs into a job
//   run     (DB worker)    blocking sql on the worker's connection
//   respond (loop thread)  write the response from the job's outputs
//
// Errors from run are mapped to a status here, so respond only sees success.

DEFAULT_DEADLINE :: 5 * time.Second

// Http_Job is the base of every job: embed it first (`using base: Http_Job`).
Http_Job :: struct {
	using req: xn.Request,
	ctx:       ^http.Ctx, // parked until respond (or the deadline) answers
	respond:   proc(j: ^Http_Job), // loop thread; only called when run succeeded
}

// new_http_job allocates a job of type T for this request. Copy any request
// data run() needs into exec.job_allocator(&j.job) (see submit).
new_http_job :: proc(ex: ^exec.Executor, ctx: ^http.Ctx, $T: typeid) -> ^T {
	j := exec.new_job(ex, T)
	j.ctx = ctx
	return j
}

// submit queues j's run on a DB worker with a deadline. On the deadline the
// client gets a 504 and the running query is interrupted.
//
// run must only read inputs owned by the job (its fields, or memory from
// exec.job_allocator): once the deadline answers, the request and everything
// allocated for it are freed while run may still be going.
submit :: proc(
	ex: ^exec.Executor,
	j: ^Http_Job,
	run: proc(j: ^exec.Job, conn: ^sql.Conn),
	respond: proc(j: ^Http_Job),
	deadline := DEFAULT_DEADLINE,
) {
	j.run = run
	j.respond = respond
	j.finish = finish_http
	j.on_timeout = timeout_http
	if !xn.submit_db(ex, &j.req, deadline) {
		respond_error(j.ctx, .Service_Unavailable, "shutting down")
		exec.job_destroy(&j.job)
	}
}

@(private = "file")
finish_http :: proc(jb: ^exec.Job) {
	j := cast(^Http_Job)jb
	// Raw nbio callbacks run with the loop's tick-scoped temp allocator; use
	// the request's instead, since responses keep references to what they send.
	context.temp_allocator = http.temp_allocator(j.ctx)
	if j.err != nil {
		respond_sql_error(j.ctx, j.err)
		return
	}
	j.respond(j)
}

@(private = "file")
timeout_http :: proc(r: ^xn.Request) {
	j := cast(^Http_Job)r
	context.temp_allocator = http.temp_allocator(j.ctx)
	respond_error(j.ctx, .Gateway_Timeout, "deadline exceeded")
}

// respond_sql_error maps a database error to a status. The detailed error
// (with the query) is logged, never sent to the client.
respond_sql_error :: proc(ctx: ^http.Ctx, err: sql.Error) {
	#partial switch e in err {
	case sql.General_Error:
		#partial switch e {
		case .No_Row:
			respond_error(ctx, .Not_Found, "not found")
			return
		case .Pool_Timeout, .Pool_Exhausted, .Pool_Closed:
			respond_error(ctx, .Service_Unavailable, "database unavailable")
			return
		}
	}
	log.errorf("%s %s: %s", http.method_string(ctx.req.line.method), ctx.req.line.target, sql.err_to_string(err))
	respond_error(ctx, .Internal_Server_Error, "internal error")
}

respond_json :: proc(ctx: ^http.Ctx, v: any, status := http.Status.OK) {
	ctx.res.status = status
	if err := http.respond_json(ctx, v); err != nil {
		log.errorf("marshal response: %v", err)
		ctx.res.status = .Internal_Server_Error
		http.respond(ctx)
	}
}

respond_error :: proc(ctx: ^http.Ctx, status: http.Status, msg: string) {
	respond_json(ctx, struct {
		error: string,
	}{msg}, status)
}

respond_status :: proc(ctx: ^http.Ctx, status: http.Status) {
	ctx.res.status = status
	http.respond(ctx)
}

// read_json decodes the request body (route it through http.body_parser)
// into a T on the request's temp allocator, answering 400 itself on failure.
read_json :: proc(ctx: ^http.Ctx, $T: typeid) -> (v: T, ok: bool) {
	body, body_ok := http.body_parser_collect(ctx)
	if !body_ok || json.unmarshal(body, &v, allocator = context.temp_allocator) != nil {
		respond_error(ctx, .Bad_Request, "invalid JSON body")
		return {}, false
	}
	return v, true
}
