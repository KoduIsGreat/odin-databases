package sqlite

import "core:testing"

import sql "database:sql"

// SQLite may re-prepare a statement on its first step when a bound parameter
// can change the plan, e.g. LIKE ? against an indexed column (the LIKE
// optimization). That frees column-name pointers taken before the step, so the
// driver must not hand out borrowed names captured at prepare time.
@(test)
test_column_names_survive_reprepare :: proc(t: ^testing.T) {
	db, err := sql.open(&driver, ":memory:")
	testing.expect_value(t, err, nil)
	defer sql.close(db)

	_, e := sql.exec(
		db,
		"CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT NOT NULL);" +
		"CREATE INDEX users_name ON users (name);" +
		"INSERT INTO users (name) VALUES ('Ada'), ('Alan'), ('Grace');",
	)
	testing.expect_value(t, e, nil)

	rows, qerr := sql.query(db, "SELECT users.id, users.name FROM users WHERE users.name LIKE ? ORDER BY users.id", "A%")
	testing.expect_value(t, qerr, nil)
	defer sql.rows_close(&rows)

	n := 0
	for sql.next(&rows) {
		testing.expect_value(t, sql.row_col_name(&rows, 0), "id")
		testing.expect_value(t, sql.row_col_name(&rows, 1), "name")
		n += 1
	}
	testing.expect_value(t, n, 2)
}
