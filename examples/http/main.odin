// A real HTTP server backed by database:exec + database:exec/nbio + core:http/server.
//
//   odin run examples/http -collection:database=.     (or: just http-example run)
//
// Listens on 127.0.0.1:8080 (set PORT to change). Then:
//   curl 127.0.0.1:8080/users        -> [{"id":1,"name":"Alice","age":30},{"id":2,...}]
//   curl 127.0.0.1:8080/users/1      -> {"id":1,"name":"Alice","age":30}
//   curl 127.0.0.1:8080/users/999    -> 404
//   curl 127.0.0.1:8080/slow         -> 504 after ~200ms (deadline + query cancel)
//
// Ctrl-C drains in-flight requests, then the executor, then closes the DB.
//
// The server runs one nbio event loop per core. A single shared executor serves
// all of them: each request's blocking query runs on a DB worker thread, and the
// response is written back on the loop thread that owns the request (the bridge
// routes each completion to the loop it was submitted from).
package http_example

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:terminal"
import "core:time"

import http "core:http/server"

import sqlite "database:drivers/sqlite"
import "database:exec"
import xn "database:exec/nbio"
import sql "database:sql"
import sb "database:sqlbuilder"

DB_PATH :: "/tmp/odin_http_example.db"

User :: struct {
	id:   i64,
	name: string,
	age:  int,
}

Users := struct {
	_info: sb.Table_Info,
	id:    sb.Column(i64),
	name:  sb.Column(string),
	age:   sb.Column(int),
} {
	_info = {name = "users"},
	id = {base = {table = "users", name = "id", type_id = i64}},
	name = {base = {table = "users", name = "name", type_id = string}},
	age = {base = {table = "users", name = "age", type_id = int}},
}

// get_users returns every user, or only the one with `id` when one is given.
// Runs on a DB worker; results are allocated with `allocator` (the job's arena
// by default, since the executor points context.allocator at it).
get_users :: proc(
	conn: ^sql.Conn,
	id: Maybe(i64) = nil,
	allocator := context.allocator,
) -> (
	users: [dynamic]User,
	err: sql.Error,
) {
	b: sb.Builder
	sb.init(&b)
	defer sb.destroy(&b)
	sb.select(&b, &Users.id, &Users.name, &Users.age)
	sb.from(&b, Users)
	if id, ok := id.?; ok {
		sb.where_(&b, sb.eq(Users.id, id))
	}
	sb.order_by(&b, sb.asc(Users.id))
	q, args := sb.to_query(&b)

	rows := sql.query(conn, q, ..args) or_return
	defer sql.rows_close(&rows)

	context.allocator = allocator // scan clones strings with context.allocator
	users = make([dynamic]User, allocator)
	for sql.next(&rows) {
		u: User
		sql.scan(&rows, &u.id, &u.name, &u.age) or_return
		append(&users, u)
	}
	return users, sql.rows_err(&rows)
}

// --- GET /users and GET /users/:id : DB-backed lookups with a deadline ---

// Http_Job is the base of every job here: the bridge's Request plus the
// request context, which stays parked until finish or on_timeout responds.
Http_Job :: struct {
	using req: xn.Request,
	ctx:       ^http.Ctx,
}

Get_Users_Job :: struct {
	using base: Http_Job,
	id:        Maybe(i64),
	users:     [dynamic]User, // lives in the job's arena
}

get_users_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) {
	j := cast(^Get_Users_Job)jb
	j.users, j.err = get_users(conn, j.id)
}

get_users_finish :: proc(jb: ^exec.Job) {
	j := cast(^Get_Users_Job)jb
	// Raw nbio callbacks run with the loop's tick-scoped temp allocator.
	context.temp_allocator = http.temp_allocator(j.ctx)

	if j.err != nil {
		log.errorf("get_users: %s", sql.err_to_string(j.err))
		respond_status(j.ctx, .Internal_Server_Error)
		return
	}
	if _, single := j.id.?; single {
		if len(j.users) == 0 {
			respond_status(j.ctx, .Not_Found)
			return
		}
		respond_json(j.ctx, j.users[0])
		return
	}
	respond_json(j.ctx, j.users[:])
}

handle_list_users :: proc(ex: rawptr, ctx: ^http.Ctx) {
	submit_get_users(cast(^exec.Executor)ex, ctx, nil)
}

handle_get_user :: proc(ex: rawptr, ctx: ^http.Ctx) {
	id, ok := http.route_param_int(ctx, "id")
	if !ok {
		respond_status(ctx, .Bad_Request)
		return
	}
	submit_get_users(cast(^exec.Executor)ex, ctx, i64(id))
}

submit_get_users :: proc(ex: ^exec.Executor, ctx: ^http.Ctx, id: Maybe(i64)) {
	j := exec.new_job(ex, Get_Users_Job)
	j.ctx = ctx
	j.id = id
	j.run = get_users_run
	j.finish = get_users_finish
	j.on_timeout = respond_timeout

	if !xn.submit_db(ex, &j.req, 5 * time.Second) {
		respond_status(ctx, .Service_Unavailable) // executor draining
		exec.job_destroy(&j.job)
	}
}

// --- GET /slow : demonstrates the deadline (504) + cooperative cancellation ---

Slow_Job :: struct {
	using base: Http_Job,
}

slow_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) {
	for _ in 0 ..< 100 { 	// ~1s of work, but cooperatively cancellable
		if exec.is_cancelled(jb) {return}
		time.sleep(10 * time.Millisecond)
	}
}

slow_finish :: proc(jb: ^exec.Job) {
	j := cast(^Slow_Job)jb
	context.temp_allocator = http.temp_allocator(j.ctx)
	http.respond_plain(j.ctx, "done\n")
}

handle_slow :: proc(ex: rawptr, ctx: ^http.Ctx) {
	ex := cast(^exec.Executor)ex
	j := exec.new_job(ex, Slow_Job)
	j.ctx = ctx
	j.run = slow_run
	j.finish = slow_finish
	j.on_timeout = respond_timeout

	if !xn.submit_db(ex, &j.req, 200 * time.Millisecond) { 	// short deadline
		respond_status(ctx, .Service_Unavailable)
		exec.job_destroy(&j.job)
	}
}

// --- helpers ---

// respond_timeout is every job's on_timeout (all embed Http_Job first).
respond_timeout :: proc(r: ^xn.Request) {
	ctx := (cast(^Http_Job)r).ctx
	context.temp_allocator = http.temp_allocator(ctx)
	respond_status(ctx, .Gateway_Timeout)
}

respond_json :: proc(ctx: ^http.Ctx, v: any) {
	if err := http.respond_json(ctx, v); err != nil {
		log.errorf("marshal response: %v", err)
		respond_status(ctx, .Internal_Server_Error)
	}
}

respond_status :: proc(ctx: ^http.Ctx, status: http.Status) {
	ctx.res.status = status
	http.respond(ctx)
}

seed_db :: proc() -> sql.Error {
	db := sql.open(&sqlite.driver, DB_PATH) or_return
	defer sql.close(db)
	sql.exec(db, "DROP TABLE IF EXISTS users") or_return
	sql.exec(db, "CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, age INTEGER)") or_return
	sql.exec(db, "INSERT INTO users (id, name, age) VALUES (?, ?, ?)", i64(1), "Alice", i64(30)) or_return
	sql.exec(db, "INSERT INTO users (id, name, age) VALUES (?, ?, ?)", i64(2), "Bob", i64(25)) or_return
	return nil
}

main :: proc() {
	context.logger = log.create_console_logger(.Info)

	if err := seed_db(); err != nil {
		fmt.eprintfln("seed: %s", sql.err_to_string(err))
		return
	}

	db, oerr := sql.open(&sqlite.driver, DB_PATH)
	if oerr != nil {
		fmt.eprintfln("open: %s", sql.err_to_string(oerr))
		return
	}

	// One shared executor for every server loop: xn.submit_db routes each
	// result back to the loop of the request that submitted it.
	ex: exec.Executor
	exec.executor_init(&ex, db, 4, 4, 16) // 4 DB workers, 4 IO, bg cap 16

	r := http.router_make()
	defer http.router_destroy(r)
	http.route_get(&r, "/users", http.handler(&ex, handle_list_users))
	http.route_get(&r, "/users/:id", http.handler(&ex, handle_get_user))
	http.route_get(&r, "/slow", http.handler(&ex, handle_slow))

	port := 8080
	if p, ok := os.lookup_env("PORT", context.temp_allocator); ok {
		port, ok = strconv.parse_int(p)
		if !ok {
			fmt.eprintfln("invalid PORT %q", p)
			return
		}
	}
	s := http.server_make({port = port, handlers = {http.logged, http.router(&r)}})

	terminal.set_termination_handler(proc "contextless" (s: rawptr) -> bool {
		return http.shutdown_async((^http.Server)(s))
	}, &s)
	defer terminal.set_termination_handler(nil, nil)

	fmt.printfln("listening on http://127.0.0.1:%d", port)
	err := http.listen_and_serve(&s) // returns once in-flight requests have drained
	if err != nil {
		fmt.eprintfln("server error: %v", err)
	}

	// The server has drained, so no request is waiting on a job: stop the
	// executor (finishing anything still queued, up to 5s), then the DB.
	exec.executor_shutdown(&ex, 5 * time.Second)
}
