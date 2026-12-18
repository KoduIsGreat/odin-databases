package sqlite

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"

import drv "database:driver"
import sql3 "database:bindings/sqlite/sqlite"

// --- Driver vtable (public) ---

driver := drv.Driver {
	data         = nil,
	open         = sqlite_open,
	close_conn   = sqlite_close_conn,
	ping         = sqlite_ping,
	reset        = sqlite_reset_conn,
	exec         = sqlite_exec,
	query        = sqlite_query,
	prepare      = sqlite_prepare,
	stmt_exec    = sqlite_stmt_exec,
	stmt_query   = sqlite_stmt_query,
	stmt_close   = sqlite_stmt_close,
	stmt_reset   = sqlite_stmt_reset,
	rows_columns = sqlite_rows_columns,
	rows_next    = sqlite_rows_next,
	rows_close   = sqlite_rows_close,
	rows_err     = sqlite_rows_err,
	begin        = sqlite_begin,
	tx_commit    = sqlite_tx_commit,
	tx_rollback  = sqlite_tx_rollback,
	interrupt    = sqlite_interrupt,
}

// --- Internal wrapper types ---

Sqlite_Conn :: struct {
	db:        ^sql3.sqlite3,
	allocator: mem.Allocator,
}

Sqlite_Stmt :: struct {
	stmt: ^sql3.stmt,
	conn: ^Sqlite_Conn,
}

Sqlite_Rows :: struct {
	stmt:      ^sql3.stmt,
	conn:      ^Sqlite_Conn,
	col_count: int,
	cols:      []drv.Column, // borrowed names, allocated slice
	owns_stmt: bool, // true = finalize on close, false = reset on close
	done:      bool, // true = step already returned DONE
	err:       drv.Error, // set when step() returns an error code (not ROW/DONE)
}

// --- Helpers ---

@(private)
make_error :: proc(db: ^sql3.sqlite3) -> drv.Error {
	return drv.Driver_Error{code = int(sql3.errcode(db)), message = string(sql3.errmsg(db))}
}

// SQLite's bind_text/prepare_v2 take a (cstring, nByte) pair. SQLite uses
// nByte to determine the buffer length and does NOT require null termination
// when nByte >= 0. We therefore reinterpret the string's data pointer as a
// cstring and pass the explicit length. Safe because SQLite never reads past
// nByte bytes.
@(private)
as_cstring :: #force_inline proc "contextless" (s: string) -> cstring {
	return transmute(cstring)raw_data(s)
}

// bind_args validates the argument count against the statement's placeholders,
// then binds positionally (1-based). Returns an Arg_Error on a count mismatch
// (SQLite would otherwise raise a cryptic range error when over-supplied, or —
// worse — silently bind NULL for missing args when under-supplied), a
// Driver_Error on a failing bind, or nil on success.
@(private)
bind_args :: proc(conn: ^Sqlite_Conn, stmt: ^sql3.stmt, args: []drv.Value) -> drv.Error {
	if expected := int(sql3.bind_parameter_count(stmt)); expected != len(args) {
		return drv.Arg_Error{kind = .Wrong_Count, args_expected = expected, args_got = len(args)}
	}
	for val, i in args {
		idx := i32(i + 1) // SQLite bind is 1-indexed
		rc: i32
		#partial switch v in val {
		case bool:
			rc = sql3.bind_int64(stmt, idx, 1 if v else 0)
		case i64:
			rc = sql3.bind_int64(stmt, idx, v)
		case f64:
			rc = sql3.bind_double(stmt, idx, v)
		case string:
			rc = sql3.bind_text(stmt, idx, as_cstring(v), i32(len(v)), sql3.TRANSIENT)
		case []byte:
			rc = sql3.bind_blob(stmt, idx, rawptr(raw_data(v)), i32(len(v)), sql3.TRANSIENT)
		case time.Time:
			// ISO-8601 TEXT with nanosecond precision: "YYYY-MM-DD HH:MM:SS.NNNNNNNNN".
			// SQLite's date functions ignore the fractional seconds suffix, so this
			// stays compatible while preserving sub-second precision on round-trip.
			buf: [29]u8
			yr, mo, dy := time.date(v)
			hr, mn, sc := time.clock(v)
			ns := time.time_to_unix_nano(v) % i64(1e9)
			if ns < 0 {ns += i64(1e9)}
			s := fmt.bprintf(
				buf[:],
				"%4d-%02d-%02d %02d:%02d:%02d.%09d",
				yr, int(mo), dy, hr, mn, sc, ns,
			)
			rc = sql3.bind_text(stmt, idx, as_cstring(s), i32(len(s)), sql3.TRANSIENT)
		case drv.Null:
			rc = sql3.bind_null(stmt, idx)
		case:
			rc = sql3.bind_null(stmt, idx)
		}
		if rc != sql3.OK {return make_error(conn.db)}
	}
	return nil
}

@(private)
read_values :: proc(stmt: ^sql3.stmt, dest: []drv.Value, cols: []drv.Column) {
	for i in 0 ..< len(cols) {
		col := i32(i)
		is_time := cols[i].type_id == typeid_of(time.Time)

		switch sql3.column_type(stmt, col) {
		case sql3.INTEGER:
			if is_time {
				// Unix epoch seconds → time.Time
				unix_sec := sql3.column_int64(stmt, col)
				dest[i] = time.Time {
					_nsec = unix_sec * i64(1e9),
				}
			} else {
				dest[i] = sql3.column_int64(stmt, col)
			}
		case sql3.FLOAT:
			dest[i] = sql3.column_double(stmt, col)
		case sql3.TEXT:
			ptr := sql3.column_text(stmt, col)
			nbytes := sql3.column_bytes(stmt, col)
			s := string((cast([^]u8)ptr)[:nbytes])
			if is_time {
				if t, ok := parse_datetime(s); ok {
					dest[i] = t
				} else {
					dest[i] = s // fall back to string
				}
			} else {
				dest[i] = s
			}
		case sql3.BLOB:
			ptr := sql3.column_blob(stmt, col)
			nbytes := sql3.column_bytes(stmt, col)
			dest[i] = (cast([^]byte)ptr)[:nbytes]
		case sql3.NULL:
			dest[i] = drv.Null{}
		}
	}
}

// Parse "YYYY-MM-DD HH:MM:SS[.fractional]" into time.Time. The fractional
// suffix is optional and may be any number of digits (only the first 9 are
// significant for nanoseconds). No timezone parsing.
@(private)
parse_datetime :: proc(s: string) -> (t: time.Time, ok: bool) {
	if len(s) < 19 {return {}, false}
	if s[4] != '-' || s[7] != '-' || s[13] != ':' || s[16] != ':' {return {}, false}
	if s[10] != ' ' && s[10] != 'T' {return {}, false}

	year := parse_int(s[0:4]) or_return
	month := parse_int(s[5:7]) or_return
	day := parse_int(s[8:10]) or_return
	hour := parse_int(s[11:13]) or_return
	min := parse_int(s[14:16]) or_return
	sec := parse_int(s[17:19]) or_return

	base := time.datetime_to_time(
		i64(year), i64(month), i64(day),
		i64(hour), i64(min), i64(sec),
	) or_return

	// Optional ".fff..." — parse up to 9 digits, scale to nanoseconds.
	if len(s) > 20 && s[19] == '.' {
		nanos := 0
		scale := i64(1e9)
		i := 20
		for i < len(s) && i < 29 {
			ch := s[i]
			if ch < '0' || ch > '9' {break}
			nanos = nanos * 10 + int(ch - '0')
			scale /= 10
			i += 1
		}
		// Pad to nanoseconds if the caller wrote fewer than 9 digits.
		base._nsec += i64(nanos) * scale
	}
	return base, true
}

@(private)
parse_int :: proc(s: string) -> (int, bool) {
	n := 0
	for ch in s {
		if ch < '0' || ch > '9' {return 0, false}
		n = n * 10 + int(ch - '0')
	}
	return n, true
}

// Build column metadata. Names are COPIED: SQLite's column_name pointer is
// only valid until the statement is re-prepared, which sqlite3_step does
// automatically on its first call when a bound parameter can change the plan
// (e.g. LIKE ? on an indexed column), so a name borrowed here, before the
// first step, can dangle. Free with destroy_columns.
@(private)
build_columns :: proc(
	stmt: ^sql3.stmt,
	col_count: int,
	allocator: mem.Allocator,
) -> []drv.Column {
	cols := make([]drv.Column, col_count, allocator)
	for i in 0 ..< col_count {
		col := i32(i)
		// type_id is best-effort metadata derived from the column's *declared*
		// type via SQLite affinity rules. column_decltype returns nil for an
		// expression column (e.g. COUNT(*), a literal) — those keep type_id = 0
		// (unknown), since SQLite has no static type for them. Only the
		// datetime case affects read_values; the rest is metadata for callers
		// that inspect columns() (e.g. tools/querygen describe).
		tid: typeid
		if decltype := sql3.column_decltype(stmt, col); decltype != nil {
			tid = decltype_to_typeid(string(decltype))
		}
		cols[i] = drv.Column {
			name     = strings.clone_from_cstring(sql3.column_name(stmt, col), allocator),
			type_id  = tid,
			nullable = true,
		}
	}
	return cols
}

@(private)
destroy_columns :: proc(cols: []drv.Column, allocator: mem.Allocator) {
	for c in cols {
		delete(c.name, allocator)
	}
	delete(cols, allocator)
}

// decltype_to_typeid maps a SQLite declared column type to the Odin typeid the
// driver produces when scanning, via SQLite affinity rules + datetime
// detection. It mirrors tools/schemagen's decltype_to_odin (which produces the
// equivalent type *names* for codegen). A non-empty decltype always maps to
// some type — NUMERIC / unrecognized affinities default to f64, matching the
// scan layer, which coerces an integral i64 into a float destination.
@(private)
decltype_to_typeid :: proc(decltype: string) -> typeid {
	if is_datetime_decltype(decltype) {return typeid_of(time.Time)}

	up := strings.to_upper(decltype, context.temp_allocator)
	switch {
	// JSON has NUMERIC affinity but is stored/returned as TEXT (json1) or, for
	// JSONB, as a BLOB. Handle it before the affinity rules.
	case strings.contains(up, "JSONB"):
		return typeid_of([]u8)
	case strings.contains(up, "JSON"):
		return typeid_of(string)
	// BOOLEAN has NUMERIC affinity but is read as INTEGER 0/1; the scan layer
	// coerces i64 → bool. Check before INT (BOOL contains no "INT").
	case strings.contains(up, "BOOL"):
		return typeid_of(bool)
	case strings.contains(up, "INT"):
		return typeid_of(i64)
	case strings.contains(up, "CHAR"), strings.contains(up, "CLOB"), strings.contains(up, "TEXT"):
		return typeid_of(string)
	case strings.contains(up, "BLOB"):
		return typeid_of([]u8)
	case strings.contains(up, "REAL"), strings.contains(up, "FLOA"), strings.contains(up, "DOUB"):
		return typeid_of(f64)
	case:
		return typeid_of(f64) // NUMERIC / unrecognized
	}
}

// Check if a SQLite declared type name indicates a datetime column.
// Matches any decltype whose first token (case-insensitive) is DATETIME,
// DATE, TIMESTAMP, or TIME — so DATETIME(6), `TIMESTAMP WITH TIME ZONE`,
// etc., are recognized.
@(private)
is_datetime_decltype :: proc(decltype: string) -> bool {
	// First token only — stop at a space, paren, or other non-alpha.
	end := 0
	for end < len(decltype) {
		ch := decltype[end]
		if !((ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')) {break}
		end += 1
	}
	if end == 0 || end > 16 {return false}

	buf: [16]u8
	for i in 0 ..< end {
		ch := decltype[i]
		buf[i] = ch - 32 if ch >= 'a' && ch <= 'z' else ch
	}
	tok := string(buf[:end])
	return tok == "DATETIME" || tok == "TIMESTAMP" || tok == "DATE" || tok == "TIME"
}

// --- Connection lifecycle ---

@(private)
sqlite_open :: proc(
	driver_data: rawptr,
	dsn: string,
	allocator: mem.Allocator,
) -> (
	drv.Conn_Handle,
	drv.Error,
) {
	cdsn := strings.clone_to_cstring(dsn, allocator)
	defer mem.free(rawptr(cdsn), allocator)

	db: ^sql3.sqlite3
	rc := sql3.open(cdsn, &db)
	if rc != sql3.OK {
		return nil, drv.Driver_Error{code = int(rc), message = "sqlite: failed to open"}
	}

	// Wait for a lock held by another connection instead of failing at once
	// with SQLITE_BUSY: pooled connections (and database:exec, one connection
	// per worker) write concurrently. Same default as common Go drivers.
	sql3.busy_timeout(db, BUSY_TIMEOUT_MS)

	conn := new(Sqlite_Conn, allocator)
	conn.db = db
	conn.allocator = allocator
	return drv.Conn_Handle(conn), nil
}

// BUSY_TIMEOUT_MS is how long a statement waits for another connection's lock
// before returning SQLITE_BUSY. Override per connection with
// `PRAGMA busy_timeout = <ms>`.
BUSY_TIMEOUT_MS :: 5000

@(private)
sqlite_close_conn :: proc(handle: drv.Conn_Handle) -> drv.Error {
	conn := cast(^Sqlite_Conn)handle
	rc := sql3.close(conn.db)
	alloc := conn.allocator
	mem.free(conn, alloc)
	if rc != sql3.OK {
		return drv.Driver_Error{code = int(rc), message = "sqlite: close failed"}
	}
	return nil
}

@(private)
sqlite_ping :: proc(handle: drv.Conn_Handle) -> drv.Error {
	return nil
}

@(private)
sqlite_reset_conn :: proc(handle: drv.Conn_Handle) -> drv.Error {
	return nil
}

// sqlite_interrupt aborts any statement running on this connection. Safe to
// call from another thread (sqlite3_interrupt sets an atomic flag); the
// in-flight step() then returns SQLITE_INTERRUPT, surfaced as a Driver_Error.
@(private)
sqlite_interrupt :: proc(handle: drv.Conn_Handle) {
	conn := cast(^Sqlite_Conn)handle
	sql3.interrupt(conn.db)
}

// --- Direct exec / query ---

@(private)
sqlite_exec :: proc(
	handle: drv.Conn_Handle,
	query_str: string,
	args: []drv.Value,
) -> (
	drv.Result,
	drv.Error,
) {
	conn := cast(^Sqlite_Conn)handle

	// Parameterless statements may contain several statements separated by
	// ';' (e.g. migration / DDL scripts). prepare_v2 only compiles the first
	// one and reports the unconsumed remainder via pzTail, so loop until the
	// buffer is drained. The reported Result reflects the final statement.
	// This mirrors the Postgres driver, where parameterless exec uses the
	// simple-query protocol and multi-statement DDL works.
	if len(args) == 0 {
		last: drv.Result
		remaining := query_str
		for len(remaining) > 0 {
			stmt: ^sql3.stmt
			tail: cstring
			rc := sql3.prepare_v2(conn.db, as_cstring(remaining), i32(len(remaining)), &stmt, &tail)
			if rc != sql3.OK {
				return {}, make_error(conn.db)
			}
			// Advance past whatever prepare_v2 consumed (tail points into
			// the same buffer, just past the compiled statement).
			consumed := int(transmute(uintptr)tail - uintptr(raw_data(remaining)))
			remaining = remaining[consumed:]
			if stmt == nil {
				continue // trailing whitespace / comment-only chunk
			}
			// No args were supplied, so a statement with placeholders is a caller
			// mistake — SQLite would otherwise step it with every parameter NULL.
			if expected := int(sql3.bind_parameter_count(stmt)); expected != 0 {
				sql3.finalize(stmt)
				return {}, drv.Arg_Error{kind = .Wrong_Count, args_expected = expected, args_got = 0}
			}
			rc = sql3.step(stmt)
			sql3.finalize(stmt)
			if rc != sql3.DONE && rc != sql3.ROW {
				return {}, make_error(conn.db)
			}
			last = drv.Result {
				last_insert_id = sql3.last_insert_rowid(conn.db),
				rows_affected  = i64(sql3.changes(conn.db)),
			}
		}
		return last, nil
	}

	stmt: ^sql3.stmt
	rc := sql3.prepare_v2(conn.db, as_cstring(query_str), i32(len(query_str)), &stmt, nil)
	if rc != sql3.OK {
		return {}, make_error(conn.db)
	}
	defer sql3.finalize(stmt)

	if berr := bind_args(conn, stmt, args); berr != nil {
		return {}, berr
	}

	rc = sql3.step(stmt)
	if rc != sql3.DONE && rc != sql3.ROW {
		return {}, make_error(conn.db)
	}

	return drv.Result {
			last_insert_id = sql3.last_insert_rowid(conn.db),
			rows_affected = i64(sql3.changes(conn.db)),
		},
		nil
}

@(private)
sqlite_query :: proc(
	handle: drv.Conn_Handle,
	query_str: string,
	args: []drv.Value,
) -> (
	drv.Rows_Handle,
	drv.Error,
) {
	conn := cast(^Sqlite_Conn)handle

	stmt: ^sql3.stmt
	rc := sql3.prepare_v2(conn.db, as_cstring(query_str), i32(len(query_str)), &stmt, nil)
	if rc != sql3.OK {
		return nil, make_error(conn.db)
	}

	if berr := bind_args(conn, stmt, args); berr != nil {
		sql3.finalize(stmt)
		return nil, berr
	}

	ncols := int(sql3.column_count(stmt))
	rows := new(Sqlite_Rows, conn.allocator)
	rows.stmt = stmt
	rows.conn = conn
	rows.col_count = ncols
	rows.cols = build_columns(stmt, ncols, conn.allocator)
	rows.owns_stmt = true
	return drv.Rows_Handle(rows), nil
}

// --- Prepared statements ---

@(private)
sqlite_prepare :: proc(
	handle: drv.Conn_Handle,
	query_str: string,
) -> (
	drv.Stmt_Handle,
	drv.Error,
) {
	conn := cast(^Sqlite_Conn)handle

	stmt: ^sql3.stmt
	rc := sql3.prepare_v2(conn.db, as_cstring(query_str), i32(len(query_str)), &stmt, nil)
	if rc != sql3.OK {
		return nil, make_error(conn.db)
	}

	wrapper := new(Sqlite_Stmt, conn.allocator)
	wrapper.stmt = stmt
	wrapper.conn = conn
	return drv.Stmt_Handle(wrapper), nil
}

@(private)
sqlite_stmt_exec :: proc(handle: drv.Stmt_Handle, args: []drv.Value) -> (drv.Result, drv.Error) {
	wrapper := cast(^Sqlite_Stmt)handle

	if berr := bind_args(wrapper.conn, wrapper.stmt, args); berr != nil {
		return {}, berr
	}

	rc := sql3.step(wrapper.stmt)
	if rc != sql3.DONE && rc != sql3.ROW {
		return {}, make_error(wrapper.conn.db)
	}

	return drv.Result {
			last_insert_id = sql3.last_insert_rowid(wrapper.conn.db),
			rows_affected = i64(sql3.changes(wrapper.conn.db)),
		},
		nil
}

@(private)
sqlite_stmt_query :: proc(
	handle: drv.Stmt_Handle,
	args: []drv.Value,
) -> (
	drv.Rows_Handle,
	drv.Error,
) {
	wrapper := cast(^Sqlite_Stmt)handle

	if berr := bind_args(wrapper.conn, wrapper.stmt, args); berr != nil {
		return nil, berr
	}

	ncols := int(sql3.column_count(wrapper.stmt))
	rows := new(Sqlite_Rows, wrapper.conn.allocator)
	rows.stmt = wrapper.stmt
	rows.conn = wrapper.conn
	rows.col_count = ncols
	rows.cols = build_columns(wrapper.stmt, ncols, wrapper.conn.allocator)
	rows.owns_stmt = false // prepared stmt → reset on close, don't finalize
	return drv.Rows_Handle(rows), nil
}

@(private)
sqlite_stmt_close :: proc(handle: drv.Stmt_Handle) -> drv.Error {
	wrapper := cast(^Sqlite_Stmt)handle
	rc := sql3.finalize(wrapper.stmt)
	mem.free(wrapper, wrapper.conn.allocator)
	if rc != sql3.OK {
		return drv.Driver_Error{code = int(rc), message = "sqlite: finalize failed"}
	}
	return nil
}

@(private)
sqlite_stmt_reset :: proc(handle: drv.Stmt_Handle) -> drv.Error {
	wrapper := cast(^Sqlite_Stmt)handle
	rc := sql3.reset(wrapper.stmt)
	if rc != sql3.OK {
		return make_error(wrapper.conn.db)
	}
	return nil
}

// --- Rows ---

@(private)
sqlite_rows_columns :: proc(handle: drv.Rows_Handle) -> []drv.Column {
	rows := cast(^Sqlite_Rows)handle
	return rows.cols
}

@(private)
sqlite_rows_next :: proc(handle: drv.Rows_Handle, dest: []drv.Value) -> bool {
	rows := cast(^Sqlite_Rows)handle
	if rows.done {return false}

	rc := sql3.step(rows.stmt)
	if rc == sql3.ROW {
		read_values(rows.stmt, dest, rows.cols)
		return true
	}

	rows.done = true
	if rc != sql3.DONE { 	// ROW handled above; anything else is an error
		rows.err = make_error(rows.conn.db)
	}
	return false
}

@(private)
sqlite_rows_err :: proc(handle: drv.Rows_Handle) -> drv.Error {
	return (cast(^Sqlite_Rows)handle).err
}

@(private)
sqlite_rows_close :: proc(handle: drv.Rows_Handle) -> drv.Error {
	rows := cast(^Sqlite_Rows)handle

	rc: i32
	if rows.owns_stmt {
		rc = sql3.finalize(rows.stmt)
	} else {
		rc = sql3.reset(rows.stmt)
	}

	alloc := rows.conn.allocator
	destroy_columns(rows.cols, alloc)
	mem.free(rows, alloc)

	if rc != sql3.OK {
		return drv.Driver_Error{code = int(rc), message = "sqlite: rows close failed"}
	}
	return nil
}

// --- Transactions ---

@(private)
sqlite_begin :: proc(handle: drv.Conn_Handle, opts: drv.Tx_Options) -> (drv.Tx_Handle, drv.Error) {
	conn := cast(^Sqlite_Conn)handle

	begin_sql: cstring
	switch opts.isolation {
	case .Serializable:
		begin_sql = "BEGIN EXCLUSIVE"
	case .Read_Committed, .Repeatable_Read:
		begin_sql = "BEGIN IMMEDIATE"
	case .Default, .Read_Uncommitted:
		begin_sql = "BEGIN"
	}

	rc := sql3.exec(conn.db, begin_sql, nil, nil, nil)
	if rc != sql3.OK {
		return nil, make_error(conn.db)
	}

	return drv.Tx_Handle(conn), nil
}

@(private)
sqlite_tx_commit :: proc(handle: drv.Tx_Handle) -> drv.Error {
	conn := cast(^Sqlite_Conn)handle
	rc := sql3.exec(conn.db, "COMMIT", nil, nil, nil)
	if rc != sql3.OK {
		return make_error(conn.db)
	}
	return nil
}

@(private)
sqlite_tx_rollback :: proc(handle: drv.Tx_Handle) -> drv.Error {
	conn := cast(^Sqlite_Conn)handle
	rc := sql3.exec(conn.db, "ROLLBACK", nil, nil, nil)
	if rc != sql3.OK {
		return make_error(conn.db)
	}
	return nil
}
