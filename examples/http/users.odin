package http_example

import "core:fmt"
import "core:strings"

import http "core:http/server"

import "database:exec"
import sql "database:sql"
import sb "database:sqlbuilder"

// User is both the row type and the JSON shape. The annotations drive the
// generators (`just gen-http-example`): scangen emits scan(&rows, &user),
// schemagen emits the typed `Users` column descriptors used below.
//+sql:scan
//+sql:table users
User :: struct {
	id:   i64,
	name: string,
	age:  int,
}

// User_Input is the body of POST /users and PUT /users/:id.
User_Input :: struct {
	name: string,
	age:  int,
}

MAX_NAME_LEN :: 100
MAX_PAGE :: 100

// validate answers 422 itself and returns false when the input is invalid.
validate :: proc(ctx: ^http.Ctx, input: User_Input) -> bool {
	msg: string
	switch {
	case strings.trim_space(input.name) == "":
		msg = "name is required"
	case len(input.name) > MAX_NAME_LEN:
		msg = fmt.tprintf("name is longer than %d bytes", MAX_NAME_LEN)
	case input.age < 0 || input.age > 150:
		msg = "age must be between 0 and 150"
	case:
		return true
	}
	respond_error(ctx, .Unprocessable_Content, msg)
	return false
}

// --- queries (run on DB workers; generic over ^sql.Conn and ^sql.Tx) ---

find_user :: proc(q: $Q, id: i64) -> (u: User, err: sql.Error) {
	b: sb.Builder
	sb.init(&b)
	defer sb.destroy(&b)
	sb.select(&b, &Users.id, &Users.name, &Users.age)
	sb.from(&b, Users)
	sb.where_(&b, sb.eq(Users.id, id))
	query, args := sb.to_query(&b)

	row := sql.query_row(q, query, ..args)
	defer sql.close_row(&row)
	scan(&row, &u) or_return // No_Row -> 404
	return u, nil
}

// --- GET /users?name=<prefix>&limit=<n>&offset=<n> ---

List_Users_Job :: struct {
	using base:  Http_Job,
	name_prefix: string, // "" = no filter; owned by the job
	limit:       int,
	offset:      int,
	users:       [dynamic]User,
}

handle_list_users :: proc(ex: rawptr, ctx: ^http.Ctx) {
	limit, limit_ok, limit_set := http.query_get_int(ctx, "limit")
	offset, offset_ok, offset_set := http.query_get_int(ctx, "offset")
	if limit_set && (!limit_ok || limit < 1 || limit > MAX_PAGE) {
		respond_error(ctx, .Bad_Request, fmt.tprintf("limit must be between 1 and %d", MAX_PAGE))
		return
	}
	if offset_set && (!offset_ok || offset < 0) {
		respond_error(ctx, .Bad_Request, "offset must be >= 0")
		return
	}

	j := new_http_job(cast(^exec.Executor)ex, ctx, List_Users_Job)
	j.limit = limit if limit_set else 20
	j.offset = offset if offset_set else 0
	if name, ok := http.query_get(ctx, "name"); ok && name != "" {
		j.name_prefix = strings.clone(name, exec.job_allocator(&j.job))
	}
	submit(j.exec, &j.base, list_users_run, list_users_respond)
}

list_users_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) {
	j := cast(^List_Users_Job)jb

	b: sb.Builder
	sb.init(&b)
	defer sb.destroy(&b)
	sb.select(&b, &Users.id, &Users.name, &Users.age)
	sb.from(&b, Users)
	if j.name_prefix != "" {
		// Typed predicates have no LIKE ... ESCAPE, so this one uses the raw
		// escape hatch: match the prefix literally, even if it contains % or _.
		sb.raw_where(&b, "users.name LIKE ? ESCAPE '\\'", like_prefix(j.name_prefix))
	}
	sb.order_by(&b, sb.asc(Users.id))
	sb.limit(&b, j.limit)
	sb.offset(&b, j.offset)
	query, args := sb.to_query(&b)

	rows, err := sql.query(conn, query, ..args)
	if err != nil {
		j.err = err
		return
	}
	defer sql.rows_close(&rows)
	for sql.next(&rows) {
		u: User
		if j.err = scan(&rows, &u); j.err != nil {
			return
		}
		append(&j.users, u)
	}
	j.err = sql.rows_err(&rows)
}

list_users_respond :: proc(jb: ^Http_Job) {
	j := cast(^List_Users_Job)jb
	respond_json(j.ctx, j.users[:])
}

// like_prefix escapes LIKE's wildcards in s and appends one, for
// `LIKE ? ESCAPE '\'`.
like_prefix :: proc(s: string) -> string {
	b := strings.builder_make()
	for r in s {
		if r == '%' || r == '_' || r == '\\' {
			strings.write_byte(&b, '\\')
		}
		strings.write_rune(&b, r)
	}
	strings.write_byte(&b, '%')
	return strings.to_string(b)
}

// --- GET /users/:id ---

User_Job :: struct {
	using base: Http_Job,
	id:         i64,
	input:      User_Input, // POST/PUT only; strings owned by the job
	user:       User,
}

handle_get_user :: proc(ex: rawptr, ctx: ^http.Ctx) {
	id, ok := route_id(ctx)
	if !ok {return}
	j := new_http_job(cast(^exec.Executor)ex, ctx, User_Job)
	j.id = id
	submit(j.exec, &j.base, get_user_run, user_respond)
}

get_user_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) {
	j := cast(^User_Job)jb
	j.user, j.err = find_user(conn, j.id)
}

user_respond :: proc(jb: ^Http_Job) {
	j := cast(^User_Job)jb
	respond_json(j.ctx, j.user)
}

// --- POST /users ---

handle_create_user :: proc(ex: rawptr, ctx: ^http.Ctx) {
	input, ok := read_json(ctx, User_Input)
	if !ok || !validate(ctx, input) {return}
	j := new_http_job(cast(^exec.Executor)ex, ctx, User_Job)
	j.input = clone_input(input, exec.job_allocator(&j.job))
	submit(j.exec, &j.base, create_user_run, create_user_respond)
}

create_user_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) {
	j := cast(^User_Job)jb
	j.user, j.err = create_user(conn, j.input)
}

// create_user inserts and reads the row back in one transaction.
create_user :: proc(conn: ^sql.Conn, input: User_Input) -> (u: User, err: sql.Error) {
	tx := sql.begin(conn) or_return
	defer if err != nil {sql.rollback(&tx)}

	b: sb.Builder
	sb.init(&b)
	defer sb.destroy(&b)
	sb.insert_into(&b, Users, sb.bind(Users.name, input.name), sb.bind(Users.age, input.age))
	query, args := sb.to_query(&b)
	res := sql.exec(&tx, query, ..args) or_return

	u = find_user(&tx, res.last_insert_id) or_return
	err = sql.commit(&tx)
	return
}

create_user_respond :: proc(jb: ^Http_Job) {
	j := cast(^User_Job)jb
	http.set_header(j.ctx, "Location", fmt.tprintf("/users/%d", j.user.id))
	respond_json(j.ctx, j.user, .Created)
}

// --- PUT /users/:id ---

handle_update_user :: proc(ex: rawptr, ctx: ^http.Ctx) {
	id, id_ok := route_id(ctx)
	if !id_ok {return}
	input, ok := read_json(ctx, User_Input)
	if !ok || !validate(ctx, input) {return}
	j := new_http_job(cast(^exec.Executor)ex, ctx, User_Job)
	j.id = id
	j.input = clone_input(input, exec.job_allocator(&j.job))
	submit(j.exec, &j.base, update_user_run, user_respond)
}

update_user_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) {
	j := cast(^User_Job)jb
	j.user, j.err = update_user(conn, j.id, j.input)
}

// update_user replaces a user's fields and returns the stored row, in one
// transaction. No_Row if there is no such user.
update_user :: proc(conn: ^sql.Conn, id: i64, input: User_Input) -> (u: User, err: sql.Error) {
	tx := sql.begin(conn) or_return
	defer if err != nil {sql.rollback(&tx)}

	b: sb.Builder
	sb.init(&b)
	defer sb.destroy(&b)
	sb.update(&b, Users)
	sb.set(&b, Users.name, input.name)
	sb.set(&b, Users.age, input.age)
	sb.where_(&b, sb.eq(Users.id, id))
	query, args := sb.to_query(&b)
	res := sql.exec(&tx, query, ..args) or_return
	if res.rows_affected == 0 {
		return {}, sql.General_Error.No_Row
	}

	u = find_user(&tx, id) or_return
	err = sql.commit(&tx)
	return
}

// --- DELETE /users/:id ---

handle_delete_user :: proc(ex: rawptr, ctx: ^http.Ctx) {
	id, ok := route_id(ctx)
	if !ok {return}
	j := new_http_job(cast(^exec.Executor)ex, ctx, User_Job)
	j.id = id
	submit(j.exec, &j.base, delete_user_run, delete_user_respond)
}

delete_user_run :: proc(jb: ^exec.Job, conn: ^sql.Conn) {
	j := cast(^User_Job)jb
	b: sb.Builder
	sb.init(&b)
	defer sb.destroy(&b)
	sb.delete_from(&b, Users)
	sb.where_(&b, sb.eq(Users.id, j.id))
	query, args := sb.to_query(&b)
	res, err := sql.exec(conn, query, ..args)
	switch {
	case err != nil:
		j.err = err
	case res.rows_affected == 0:
		j.err = sql.General_Error.No_Row
	}
}

delete_user_respond :: proc(jb: ^Http_Job) {
	respond_status(jb.ctx, .No_Content)
}

// --- helpers ---

// route_id parses the :id route parameter, answering 400 itself when invalid.
route_id :: proc(ctx: ^http.Ctx) -> (id: i64, ok: bool) {
	n, n_ok := http.route_param_int(ctx, "id")
	if !n_ok || n < 1 {
		respond_error(ctx, .Bad_Request, "invalid id")
		return 0, false
	}
	return i64(n), true
}

clone_input :: proc(input: User_Input, allocator := context.allocator) -> User_Input {
	return User_Input{name = strings.clone(strings.trim_space(input.name), allocator), age = input.age}
}
