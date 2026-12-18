package sqlite

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

import sql "database:sql"

Busy_Ctx :: struct {
	db:     ^sql.DB,
	locked: sync.Sema,
}

// Two connections to one file database: while one holds the write lock, a
// write on the other must wait for it (busy timeout) instead of failing at once
// with SQLITE_BUSY ("database is locked"). Pooled connections and the exec
// executor (one connection per worker) write concurrently all the time.
@(test)
test_concurrent_writer_waits_for_lock :: proc(t: ^testing.T) {
	path := fmt.tprintf("%s/odin_sqlite_busy_%d.db", os.temp_directory(context.temp_allocator) or_else "/tmp", time.tick_now()._nsec)
	defer os.remove(path)

	db, err := sql.open(&driver, path)
	testing.expect_value(t, err, nil)
	defer sql.close(db)
	_, e := sql.exec(db, "CREATE TABLE t (x INTEGER)")
	testing.expect_value(t, e, nil)

	ctx := Busy_Ctx{db = db}
	holder := thread.create_and_start_with_poly_data(&ctx, proc(ctx: ^Busy_Ctx) {
		tx, err := sql.begin(ctx.db)
		assert(err == nil)
		_, e := sql.exec(&tx, "INSERT INTO t (x) VALUES (1)") // takes the write lock
		assert(e == nil)
		sync.sema_post(&ctx.locked)
		time.sleep(100 * time.Millisecond)
		assert(sql.commit(&tx) == nil)
	})
	defer thread.destroy(holder)

	sync.sema_wait(&ctx.locked)
	_, e = sql.exec(db, "INSERT INTO t (x) VALUES (2)") // second pooled connection
	testing.expect_value(t, e, nil)
	thread.join(holder)

	row := sql.query_row(db, "SELECT count(*) FROM t")
	defer sql.close_row(&row)
	n: i64
	sql.scan(&row, &n)
	testing.expect_value(t, n, i64(2))
}
