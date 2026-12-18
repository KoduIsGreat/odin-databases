package http_example

import "core:time"

import http "core:http/server"

import "database:exec"
import sql "database:sql"

// GET /report?n=<count> runs a deliberately expensive query: a recursive CTE
// generating n rows. Small n answers quickly; a large n (try 200000000) runs
// past the 1s deadline, so the client gets a 504 and the query is interrupted
// in SQLite (sqlite3_interrupt) instead of running to completion on its worker.

REPORT_DEADLINE :: 1 * time.Second
REPORT_MAX_N :: 1_000_000_000

Report :: struct {
	n:     i64,
	count: i64,
	sum:   i64,
}

Report_Job :: struct {
	using base: Http_Job,
	report:     Report,
}

handle_report :: proc(ex: rawptr, ctx: ^http.Ctx) {
	n, ok, set := http.query_get_int(ctx, "n")
	if !set {
		n, ok = 1_000_000, true
	}
	if !ok || n < 1 || n > REPORT_MAX_N {
		respond_error(ctx, .Bad_Request, "n must be between 1 and 1000000000")
		return
	}
	j := new_http_job(cast(^exec.Executor)ex, ctx, Report_Job)
	j.report.n = i64(n)
	submit(j.exec, &j.base, report_run, report_respond, REPORT_DEADLINE)
}

report_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) {
	j := cast(^Report_Job)jb
	// Raw SQL: the builder has no recursive-CTE-with-arithmetic shorthand.
	row := sql.query_row(
		conn,
		`WITH RECURSIVE seq(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM seq WHERE x < ?)
		 SELECT count(*), sum(x) FROM seq`,
		j.report.n,
	)
	defer sql.close_row(&row)
	j.err = sql.scan(&row, &j.report.count, &j.report.sum)
}

report_respond :: proc(jb: ^Http_Job) {
	j := cast(^Report_Job)jb
	respond_json(j.ctx, j.report)
}
