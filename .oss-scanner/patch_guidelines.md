# How we would like patches made

- Against `main`. As narrow as fixes the cause: at the shared place if several callers have the fault, and no
  refactoring beside it.
- A permission is decided once, where the query is planned. Do not add a second check in the HTTP layer.
- Values go to SQL as parameters. Names go through the quoting `src/sql_gen` already has.
- Refuse with an error. Never drop a filter, cut an answer short or ignore a field in silence.
- Zig 0.17.1, formatted with `zig fmt`. No new dependency. Handle allocation failure as the code around does.
- Few comments: why, where the code cannot say it.
- A test that fails without the fix: a unit test in the same file if no database is needed, otherwise in
  `test/integration`. `zig build test` and `.oss-scanner/lab.sh test` must pass.
- A line in `CHANGELOG.md` if somebody who runs the server would notice.
- Commit subject: what is now true, in plain words. `Refuse a cursor made for another role`.
