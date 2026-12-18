// A JSON API over SQLite on core:http/server, with the blocking database work
// on database:exec workers so the event loops never stall.
//
//   just http-example run          (or: odin run examples/http -collection:database=.)
//
// Configuration (environment):
//   PORT          listen port on 127.0.0.1           (default 8080)
//   DATABASE_URL  sqlite URL; migrated on startup    (default sqlite:///tmp/odin_http_example.db)
//
// Routes:
//   GET    /users?name=<prefix>&limit=<n>&offset=<n>   list (prefix filter, pagination)
//   GET    /users/:id                                  get one        (404 if missing)
//   POST   /users       {"name":"Ada","age":36}        create         (201 + Location)
//   PUT    /users/:id   {"name":"Ada","age":37}        replace        (404 if missing)
//   DELETE /users/:id                                  delete         (204, 404 if missing)
//   GET    /report?n=<count>                           slow query; large n -> 504 + interrupt
//
// Invalid input gets 400 (malformed) or 422 (fails validation); every error
// body is {"error": "..."}. Each request has a deadline (5s; 1s for /report).
//
// Files:
//   web.odin       glue: jobs, submit with deadline, error -> status mapping
//   users.odin     the users resource: handlers, queries, transactions
//   report.odin    a long-running query interrupted by its deadline
//   migrations/    schema, embedded into migrations.gen.odin by migragen
//   *.gen.odin     generated (`just gen-http-example`); don't edit
//
// SIGTERM / Ctrl-C shuts down gracefully: stop accepting, answer every
// in-flight request, then stop the executor, then close the database.
package http_example

import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:terminal"
import "core:time"

import http "core:http/server"

import dburl "database:dburl"
import "database:exec"
import migrate "database:migrate"
import sql "database:sql"

DEFAULT_PORT :: 8080
DEFAULT_DATABASE_URL :: "sqlite:///tmp/odin_http_example.db"

DB_WORKERS :: 4
IO_WORKERS :: 1 // this service makes no outbound calls
BG_CAP :: 16

main :: proc() {
	context.logger = log.create_console_logger(.Info)
	defer log.destroy_console_logger(context.logger)

	port, port_ok := env_int("PORT", DEFAULT_PORT)
	if !port_ok {
		log.fatal("PORT must be a number")
		os.exit(2)
	}
	url := os.lookup_env("DATABASE_URL", context.allocator) or_else DEFAULT_DATABASE_URL

	db, err := open_database(url)
	if err != "" {
		log.fatalf("database: %s", err)
		os.exit(1)
	}

	// One executor serves every server thread: each request's result comes
	// back to the loop of the thread that submitted it.
	ex: exec.Executor
	exec.executor_init(&ex, db, DB_WORKERS, IO_WORKERS, BG_CAP)

	r := http.router_make()
	defer http.router_destroy(r)
	http.route_get(&r, "/users", http.handler(&ex, handle_list_users))
	http.route_post(&r, "/users", http.body_parser, http.handler(&ex, handle_create_user))
	http.route_get(&r, "/users/:id", http.handler(&ex, handle_get_user))
	http.route_put(&r, "/users/:id", http.body_parser, http.handler(&ex, handle_update_user))
	http.route_delete(&r, "/users/:id", http.handler(&ex, handle_delete_user))
	http.route_get(&r, "/report", http.handler(&ex, handle_report))

	s := http.server_make({port = port, handlers = {http.logged, http.router(&r)}})

	terminal.set_termination_handler(proc "contextless" (s: rawptr) -> bool {
		return http.shutdown_async((^http.Server)(s))
	}, &s)
	defer terminal.set_termination_handler(nil, nil)

	log.infof("listening on http://127.0.0.1:%d (database %s)", port, url)
	if serr := http.listen_and_serve(&s); serr != nil { 	// returns once drained
		log.errorf("server: %v", serr)
	}

	// No request is waiting on a job any more. Let queued work finish (up to
	// 5s, then interrupt), join the workers, close the database.
	exec.executor_shutdown(&ex, 5 * time.Second)
	log.info("stopped")
}

// open_database opens url, enables WAL so readers don't block the writer (the
// executor runs DB_WORKERS connections), and applies pending migrations.
open_database :: proc(url: string) -> (db: ^sql.DB, err: string) {
	derr: dburl.Error
	db, derr = dburl.open_url(url)
	if derr != nil {
		return nil, dburl.error_to_string(derr)
	}
	if _, e := sql.exec(db, "PRAGMA journal_mode = WAL"); e != nil {
		sql.close(db)
		return nil, sql.err_to_string(e)
	}
	applied, merr := migrate.up(db, MIGRATIONS)
	if merr != nil {
		sql.close(db)
		return nil, fmt.tprintf("migrate: %v", merr)
	}
	if applied > 0 {
		log.infof("applied %d migration(s)", applied)
	}
	return db, ""
}

env_int :: proc(key: string, default: int) -> (int, bool) {
	s, ok := os.lookup_env(key, context.temp_allocator)
	if !ok {
		return default, true
	}
	return strconv.parse_int(s)
}
