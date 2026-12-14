# simply-cpp-pglib

`sc-pglib` packages simply-cpp functions as a PostgreSQL extension. Install the
package on the database server, then enable it per database.

## Install

On the database server, register the simply-cpp apt repository and install the
package:

```bash
curl -fsSL https://apt.roelof.co.za/setup.sh | bash
apt install simply-cpp-pglib
```

Then create the extension in each database that should have it. That takes a
superuser, such as `postgres`:

```bash
sudo -u postgres psql -d mydb -c "CREATE EXTENSION sc_pglib;"
```

The package is built for one PostgreSQL version per Ubuntu release and depends on
it, so the server must run that version:

| Ubuntu | PostgreSQL | Package depends on |
|---|---|---|
| noble (24.04) | 16 | `postgresql-16` |
| resolute (26.04) | 18 | `postgresql-18` |
| jammy (22.04) | 16, from PGDG | `postgresql-16` (from [PGDG](https://apt.postgresql.org)) |

jammy is the exception: Ubuntu's own PostgreSQL there is 14, but the jammy
package targets PostgreSQL 16 from the PGDG repository, which is what our jammy
database servers run. A server with another PostgreSQL version needs a build
against that version; see Building.

## Usage

```sql
CREATE EXTENSION sc_pglib;

SELECT sc_base64_encode('Hello World!');                              -- SGVsbG8gV29ybGQh
SELECT sc_base64_encode('\x00ff10e9'::bytea);                         -- AP8Q6Q==
SELECT convert_from(sc_base64_decode('SGVsbG8gV29ybGQh'), 'UTF8');    -- Hello World!
```

The base64 functions wrap `sc::base64`:

| Function | Returns | Notes |
|---|---|---|
| `sc_base64_encode(data bytea)` | `text` | |
| `sc_base64_encode(data text)` | `text` | encodes the text's bytes in the database encoding |
| `sc_base64_decode(encoded text)` | `bytea` | invalid base64 raises an error |

All are `IMMUTABLE STRICT PARALLEL SAFE`: a `NULL` argument gives `NULL`.
`DROP EXTENSION sc_pglib` removes them again.

## Excel workbooks

`sc_xlsx` writes queries' rows as an `.xlsx` file on the database server
(`sc::office::excel`), as `COPY ... TO 'file'` writes a CSV one, and returns how
many rows it wrote:

```sql
SELECT sc_xlsx('/var/www/data/output/result.xlsx', 'select * from a');             -- the sheet "Sheet1"
SELECT sc_xlsx('/var/www/data/output/result.xlsx', 'select * from a', 'Results');  -- named
SELECT sc_xlsx('/var/www/data/output/result.xlsx',
               '{"Subscriptions": "select * from a", "Totals": "select * from b"}'::json);
```

| Function | Returns | Notes |
|---|---|---|
| `sc_xlsx(path text, query text)` | `bigint` | one sheet, "Sheet1" |
| `sc_xlsx(path text, query text, sheet text)` | `bigint` | one sheet, named |
| `sc_xlsx(path text, sheets json)` | `bigint` | a sheet per query, in the order written |
| `sc_xlsx(path text, sheets jsonb)` | `bigint` | the same; jsonb sorts its keys (shorter first) |
| `sc_xlsx(path text, query text, sheet text, formatting json)` | `bigint` | one sheet, formatted (below); since 1.11 |
| `sc_xlsx(path text, sheets json, formatting json)` | `bigint` | a sheet per query, `formatting` for all of them, a sheet's own over it |
| `sc_xlsx(path text, sheets jsonb, formatting json)` | `bigint` | the same |

- The path is absolute. Superusers and roles with the privileges of
  `pg_write_server_files` may write anywhere, as with COPY; any other role only in
  `/var/www/data/output` and below, with no symbolic link on the way (as `sc_mkdir`
  and the others; compiled in). The file is written as
  the server's operating system user (replacing one that's there) and made
  readable by all (0644), as PostgreSQL's own files aren't.
- Each sheet has the columns' names in a bold first row that stays in view
  (frozen), then a row per row. Numbers (integers, `float`, `numeric`, `oid`) are
  numbers, booleans booleans; `date`, `timestamp`, `timestamptz` (in the
  session's time zone) and `time` are Excel dates and times shown as
  `yyyy-mm-dd`, `yyyy-mm-dd hh:mm:ss` and `hh:mm:ss`; `NULL` is an empty cell;
  anything else is its text. Columns are as wide as their contents (8 to 80
  characters).
- A sheet name is checked as Excel does (1 to 31 characters, none of `: \ / ?
  * [ ]`); a query that returns no rows set (not a `SELECT`), or fails, is an
  error, and no file is written.
- Give the sheets as `json` or `jsonb` explicitly: an untyped string is taken
  as a query.
- The rows are held in memory until the file is written.

### Formatting a sheet

`formatting` is a JSON object of how a sheet looks. Without it (or with `{}`) a sheet looks as
above: a bold header, frozen, dates in ISO, columns as wide as their contents.

```sql
SELECT sc_xlsx('/var/www/data/output/invoices.xlsx',
               'select number, customer, issued, amount, paid from invoices', 'Invoices',
               '{"freeze_panes": "B2",
                 "autofilter": true,
                 "style": {"font": "Arial", "font_size": 10},
                 "header_style": {"background": "#1f4e79", "color": "white", "border_bottom": "medium"},
                 "columns": {"amount": "currency", "customer": {"width": 40}},
                 "format": {"C": {"number_format": "dd mmm yyyy", "align": "center"},
                            "E2:E999": {"color": "#00b050", "bold": true},
                            "1": {"height": 24, "valign": "center"}}}');
```

The sheet's own settings:

| Key | Value | Default |
|---|---|---|
| `header` | `true` or `false`: the columns' names as the first row | `true` |
| `freeze_panes` | the first cell that scrolls: `"B2"` keeps row 1 and column A in view, `"A3"` two rows, `"B1"` one column; `false` freezes nothing | `"A2"` with a header, else nothing |
| `autofilter` | `true`: filter buttons on the header, over all the rows; a range (`"A1:F20"`) for that one; `false` | `false` |
| `auto_width` | `true`: columns as wide as their contents (8 to 80 characters); `false`: Excel's default width, except where a width is given | `true` |
| `date_format`, `datetime_format`, `time_format` | the number format of `date`, `timestamp`/`timestamptz` and `time` columns | `"yyyy-mm-dd"`, `"yyyy-mm-dd hh:mm:ss"`, `"hh:mm:ss"` |
| `currency_symbol` | the symbol the `currency` and `accounting` formats show, up to 10 characters | `"R "` |
| `style` | a style (below) for every cell written | |
| `header_style` | a style for the header, over the bold it has | |
| `columns` | `{"column name": style}`: the query's columns by name, their data (not the header) | |
| `format` | `{"place": style}`: cells, columns or rows by Excel's names | |

A **place** in `format` is a cell (`"B2"`), a range (`"F2:F999"`), whole columns (`"C"`, `"C:E"`)
or whole rows (`"1"`, `"2:5"`), in any case. Places count the header: with one, the data starts in
row 2. Only what's written is styled: a place reaching past the last row or column stops there, so
`"F2:F999"` and `"F"` (with its header) style column F however many rows there are. `columns`
follows the query's own names, so it keeps up when the columns move; it styles the data only.

A **style** is a number format on its own (`"currency"`), or an object of what it changes; only
what it names changes, so styles add up:

| Key | Value |
|---|---|
| `number_format` | a name below, or Excel's own code (`"0.0%"`, `"#,##0 \"kg\""`, `"[Red]-0.00;0.00"`) |
| `font` | the font's family: `"Arial"`, `"Courier New"` (1 to 31 characters); Calibri otherwise |
| `font_size` | in points, 1 to 409 (Excel's default is 11) |
| `bold`, `italic`, `strike` | `true` or `false` |
| `underline` | `true` (single), `false`, `"double"`, `"single_accounting"`, `"double_accounting"` |
| `color` | the text's colour: `"#c00000"`, `"#c00"` or a CSS name (`"red"`, `"darkblue"`, `"lightgray"`) |
| `background` | a solid fill, the same way; `null` for none |
| `border` | all four sides: a line (`"thin"`), `true` (thin), `false` (none), or `{"line": "medium", "color": "#999999"}` |
| `border_top`, `border_bottom`, `border_left`, `border_right` | one side, the same way |
| `align` | `"left"`, `"center"`, `"right"`, `"fill"`, `"justify"`, `"center_across"` (across this and the empty cells to its right), `"distributed"`, `"general"` (text left, numbers right) |
| `valign` | `"top"`, `"center"`, `"bottom"`, `"justify"`, `"distributed"` |
| `wrap` | `true`: text wraps onto more lines |
| `indent` | 0 to 250 steps (about three characters each) |
| `rotation` | degrees, -90 (reading down) to 90 (reading up) |
| `width` | columns only (`"C"`, `"C:E"`, or a name in `columns`): characters, 0 to 255, or `"auto"` |
| `height` | rows only (`"1"`, `"2:5"`): points, 0 to 409 |
| `hidden` | whole columns or rows: `true` hides them |

Lines are `thin`, `medium`, `thick`, `hair`, `dotted`, `dashed`, `double`, `dash_dot`,
`dash_dot_dot`, `slant_dash_dot`, `medium_dashed`, `medium_dash_dot`, `medium_dash_dot_dot` and
`none`.

The **number formats** by name:

| Name | Code | Shows |
|---|---|---|
| `general` | General | as Excel decides |
| `text` | `@` | as text |
| `integer` | `0` | 1235 |
| `thousands` | `#,##0` | 1,235 |
| `decimal` | `0.00` | 1234.50 |
| `number` | `#,##0.00` | 1,234.50 |
| `percent` | `0%` | 15% (of 0.15) |
| `currency` | `"R "#,##0.00;-"R "#,##0.00` | R 1,234.50 |
| `accounting` | Excel's accounting, with the symbol | R  1,234.50, the symbol lined up on the left |
| `date`, `datetime`, `time` | `yyyy-mm-dd`, `yyyy-mm-dd hh:mm:ss`, `hh:mm:ss` | 2026-10-30 |

Anything else is taken as Excel's code, so a misspelt name shows as text in the cell: check new
formats once in Excel. Separators and the currency's look follow the code, not the reader's
locale, except the `,` and `.` themselves, which Excel shows in the reader's own way.

**The order** is: what a sheet has by default (the bold header, date formats), then `style`, then
`header_style`, then `columns`, then `format`, each entry in the order written; a later one wins
where they meet. That's why `formatting` is `json`, which keeps the order, and not `jsonb`.

**Several sheets**: the `formatting` argument is for every sheet. A sheet whose value is an object
instead of a query has its query as `query` and its own keys beside it, over the common ones (its
`columns` and `format` entries are added after the common ones, so they win):

```sql
SELECT sc_xlsx('/var/www/data/output/month.xlsx',
               '{"Invoices": {"query": "select number, customer, amount from invoices",
                              "columns": {"amount": "currency"}},
                 "Payments": {"query": "select paid_on, reference, amount from payments",
                              "columns": {"amount": "currency", "reference": {"width": 30}},
                              "freeze_panes": "B2"},
                 "Notes": {"query": "select note from notes", "header": false, "freeze_panes": false}}'::json,
               '{"autofilter": true, "style": {"font": "Arial", "font_size": 10},
                 "header_style": {"background": "#ddebf7"}}');
```

A sheet's value can still be just its query, with only the common formatting. Mistakes (a key or
value that isn't known, a column the query doesn't have) are errors naming the sheet and the key,
and no file is written:

```
ERROR:  sc_xlsx: sheet "Payments": format.columns: the query has no column "amout" (it has paid_on, reference, amount)
```

`sc_read_xlsx` reads one back. A sheet's rows come back as rows, into the columns you name after the
sheet's column letters, each with the type you want; `row` is the row number:

```sql
-- The sheets, numbered
SELECT * FROM sc_xlsx_sheets('/var/www/data/input/prices.xlsx');   -- 1 | Prices, 2 | Notes

-- The first sheet from row 2 (under its headings): columns A, B and D
SELECT * FROM sc_read_xlsx('/var/www/data/input/prices.xlsx', 1, 2) AS x("row" int, a text, b numeric, d date);

-- By name (ignoring case), into a table
INSERT INTO prices (item, price)
SELECT a, b FROM sc_read_xlsx('/var/www/data/input/prices.xlsx', 'Prices', 2) AS x(a text, b numeric);

-- Every sheet as json: {"Prices": [["Item", "Price", "From"], ["Tea", 18.5, "2026-10-31"], [], ["Total", 18.5]], "Notes": [...]}
SELECT sc_read_xlsx('/var/www/data/input/prices.xlsx');
```

| Function | Returns | Notes |
|---|---|---|
| `sc_read_xlsx(path text, sheet text, from_row integer = 1)` | `SETOF record` | that sheet's rows from `from_row` on, empty ones left out; needs a column list `AS x(a text, ...)`: columns `a`, `b`, ... `aa` (any case) and `row`; an empty cell is `NULL`, a value that doesn't convert is an error naming the cell; since 1.6 (it was `json` before) |
| `sc_read_xlsx(path text, sheet integer, from_row integer = 1)` | `SETOF record` | the same, the sheet by its place (1 is the first) |
| `sc_xlsx_sheets(path text)` | `TABLE(sheet integer, name text)` | the sheets in the workbook's order |
| `sc_read_xlsx(path text)` | `json` | every sheet, in the workbook's order: `{"Sheet": [rows]}` |

A cell's value is a number, text or `true`/`false`; a number shown as a date or time reads as ISO text
(`2026-10-31`, `2026-10-31 14:05:00`, `14:05:00`), so a `date`, `timestamp` or `time` column takes it.

- Each sheet is an array of its rows from the first, each row an array of its cells from
  column A up to its last one set: plain arrays, no names repeated, so big sheets stay small.
  A row with nothing in it is `[]`, a cell with nothing in it `null`, and trailing empty
  rows are left out.
- A cell is a number (whole numbers without a fraction), text, `true`/`false` or `null`. A
  number shown with a date or time format is ISO text: `"2026-10-31"`, `"2026-10-31
  14:05:06"` or `"14:05:06"`. A formula gives the value Excel last calculated (`null` when
  it never was); an error such as `#DIV/0!` is its text.
- `json`, not `jsonb`, so the sheets keep their order; cast to `jsonb` to index into it.
- The path is absolute. Superusers and roles with the privileges of
  `pg_read_server_files` may read anywhere, as with COPY; any other role only in
  `/var/www/data/output` and below (where PHP puts files for SQL to read), or in the efile folders
  and below (`/var/www/data/efile`, `/var/www/olddata/efile`), with no
  symbolic link on the way.

## CSV files

`sc_csv` writes a query's rows as a CSV file on the database server, the columns' names first;
`sc_read_csv` reads one back as rows, as `sc_read_xlsx` reads a sheet (a CSV file has none). The
rules for paths and permissions are COPY's, as for `.xlsx`.

```sql
SELECT sc_csv('/var/www/data/output/result.csv', 'select * from a');          -- commas
SELECT sc_csv('/var/www/data/output/result.csv', 'select * from a', ';');     -- semicolons
SELECT * FROM sc_read_csv('/var/www/data/input/prices.csv', 2) AS x("row" int, a text, b numeric);
SELECT * FROM sc_read_csv('/var/www/data/input/prices.csv', delimiter => ';') AS x(a text, b text);

-- The same CSV in a ZIP archive (its one entry: result.csv here), and one read from an archive
SELECT sc_csvzip('/var/www/data/output/result.zip', 'select * from a');
SELECT * FROM sc_read_csvzip('/var/www/data/input/prices.zip', 'prices.csv', 2) AS x(a text, b numeric);
SELECT * FROM sc_read_csvzip('/var/www/data/input/efile.zip', 'Codes*.csv', 2) AS x(a text, b text);  -- a pattern
SELECT * FROM sc_read_csvzip('/var/www/data/input/cards.zip') AS x(a text, b text);  -- its only .csv

-- Several CSV files in one archive, a query each (json keeps their order, jsonb sorts them)
SELECT sc_csvzip('/var/www/data/output/export.zip',
                 '{"items.csv": "select * from items", "reports/prices.csv": "select * from prices"}'::json);

-- Gzipped (the path ends in .gz), read back as it is; another encoding; added to an archive
SELECT sc_csv('/var/www/data/output/dump/gl.csv.gz', 'select * from gl');
SELECT * FROM sc_read_csv('/var/www/data/input/efile.csv', 2, encoding => 'windows-1251') AS x(a text, b text);
SELECT sc_csvzip('/var/www/data/output/dump.zip', 'select * from more', 'more.csv', append => true);

-- Gzipped whatever the name, and a gzipped file read back (anything else is an error)
SELECT sc_csvgz('/var/www/data/output/gl.csv.gz', 'select * from gl');
SELECT * FROM sc_read_csvgz('/var/www/data/input/prices.csv.gz', 2) AS x(a text, b numeric);
```

| Function | Returns | |
|---|---|---|
| `sc_csv(path text, query text, delimiter text = ',')` | `bigint` | the rows written (the header aside), gzipped when `path` ends in `.gz` (since 1.12): numbers as numbers, booleans as `TRUE`/`FALSE`, dates and times as ISO text, `NULL` as an empty field, anything else as its text, quoted when it needs to be (RFC 4180) |
| `sc_read_csv(path text, from_row integer = 1, delimiter text = '', encoding text = '')` | `SETOF record` | the rows from `from_row` on, empty ones left out, into a column list `AS x(a text, ...)` as `sc_read_xlsx`'s; each field as written, converted to its column's type. The delimiter is found when empty: a comma, unless semicolons fit the file better (as Excel writes CSV where the decimal separator is a comma). `encoding` (since 1.12) is what the file is written in, as PostgreSQL names it (`WIN1251`, `windows-1251`, `LATIN1`; empty: UTF-8), converted to the database's and checked; a compressed file (gzip, bzip2, xz, zstd) is read uncompressed, whatever its name |
| `sc_csvzip(path text, query text, entry text = '', delimiter text = ',', append boolean = false)` | `bigint` | `sc_csv`'s file as the one entry of a ZIP archive at `path` (deflated, an existing one replaced): `entry`, or the archive's name with `.csv`. With `append` (since 1.12) an existing archive's other entries are kept, and one of the same name replaced |
| `sc_csvzip(path text, files json or jsonb, delimiter text = ',', append boolean = false)` | `bigint` | a CSV file per query, as `sc_xlsx` makes a sheet per query: `{"name.csv": "query", ...}`, names relative paths (`/` between folders); the rows of all files together. Give the files as `json` or `jsonb` explicitly: an untyped string is taken as a query |
| `sc_read_csvzip(path text, entry text = '', from_row integer = 1, delimiter text = '', encoding text = '')` | `SETOF record` | that entry of a ZIP archive read as `sc_read_csv` reads a file. `entry` (since 1.12) may be a shell pattern, `*` and `?` (`'CodesAndDescriptionsFull*.csv'`, matched against the entry's file name when it has no `/`), or `''` for the archive's only `.csv` entry; an error naming the entries when none or more than one matches |
| `sc_csvgz(path text, query text, delimiter text = ',')` | `bigint` | `sc_csv`'s file gzipped, whatever `path` is called (since 1.15.0, extension 1.17) |
| `sc_read_csvgz(path text, from_row integer = 1, delimiter text = '', encoding text = '')` | `SETOF record` | a gzipped CSV file read as `sc_read_csv` reads one; an error when it isn't gzipped (since 1.15.0, extension 1.17) |

Since extension 1.7.

## Files and folders

`sc_mkdir`, `sc_move` and `sc_list_files` make, move and list files and folders as `mkdir -p`,
`mv` and `find -type f` do, but only in `/var/www/data/output` and below. That place is compiled
in: no setting changes it. Database functions can then do so without running a program (`copy ...
to program 'mkdir -p ...'`, which needs `pg_execute_server_program`).

```sql
PERFORM sc_mkdir('/var/www/data/output/omart/2026/Oct/');              -- '/var/www/data/output/omart/2026/Oct'
PERFORM sc_move('/var/www/data/output/dsn/a.txt', '/var/www/data/output/dsn/processed/');
SELECT path FROM sc_list_files('/var/www/data/output/queue/123', '1 minute', 1000);
```

| Function | Returns | Notes |
|---|---|---|
| `sc_mkdir(path text)` | `text` | the folder, without a trailing slash |
| `sc_move("from" text, "to" text)` | `text` | where it is now (since 1.12) |
| `sc_list_files(folder text, older_than interval = null, max integer = null)` | `TABLE(path text, modified timestamptz, size bigint)` | since 1.12 |

- Every path is absolute, `/var/www/data/output` or in it, with no empty, `.` or `..` parts
  (one trailing slash is fine). Anything else is an error that names the path.
- Nothing on the way may be a symbolic link: each part is opened without following one, so
  no link, planted before or while it runs, can lead out of the folder.
- `sc_mkdir`: a folder that's there already is fine; a file in the way isn't. Folders it makes
  are `0755` whatever the server's umask (PostgreSQL's 0077 made `mkdir -p` give `0700`), and
  belong to the server's operating system user. Folders that are there keep their mode.
- `sc_move` moves a file or a folder: renamed to `to`, or into `to` keeping its name when `to`
  ends with a slash or is a folder that's there, as `mv` does. A file at `to` is replaced; `to`'s
  folder must be there (`sc_mkdir` it first). Across filesystems a file is copied, then removed.
- `sc_list_files` gives the files in a folder and the folders in it (links left out, as `find
  -type f` does), oldest first: those modified longer than `older_than` ago (`'1 minute'` for
  `find -mmin +1`), at most `max`.
- `EXECUTE` on each is revoked from `PUBLIC`: `GRANT EXECUTE ON FUNCTION sc_mkdir(text) TO ...`
  (and `sc_move(text, text)`, `sc_list_files(text, interval, integer)`) the roles that need it.

### The server's logs

`sc_remove_log(name)` removes one of the server's own log files, by its name in
`log_directory` as `pg_ls_logdir()` gives it, once it has been read (`copy ... from
'log/<name>'`): `true`, or `false` when it isn't there. Only a plain file name, never the file the
server writes to now (`current_logfiles`). Since 1.12; `EXECUTE` is revoked from `PUBLIC`.

## Capital and reserving

Expected cash flows valued at a risk premium, and the risk premium solved from a market value, by
`src/fsc` (`sc::fsc`, once the separate sc-fsc module): Newton-Raphson with the derivative exact (sc-core's
dual numbers). The
arguments are those of the goalseek extension's `emv_cpp` and `solve_risk_prem`, so a query only changes
the function's name.

```sql
-- Coupons of 30 in 91, 182, 273 and 365 days and 1030 in 730, at their spot rates
SELECT sc_fsc_emv(0.0123, 35, array[91, 182, 273, 365, 730], array[30, 30, 30, 30, 1030]::float8[],
                  array[0.075, 0.077, 0.079, 0.08, 0.083]::float8[]);                   -- the value at 1.23% + 35bp

SELECT sc_fsc_solve_risk_prem(1000, 35, array[91, 182, 273, 365, 730], array[30, 30, 30, 30, 1030]::float8[],
                              array[0.075, 0.077, 0.079, 0.08, 0.083]::float8[]);       -- the premium for 1000
```

| Function | Returns | Notes |
|---|---|---|
| `sc_fsc_emv(risk_prem float8, spread float8, durations int[], coupon_values float8[], spot_rates float8[])` | `float8` | the sum of each coupon times `(1 + (spot + risk_prem + spread) / 365.25) ^ -days`: rates as fractions a year, the spread in basis points |
| `sc_fsc_solve_risk_prem(market_value float8, spread float8, durations int[], coupon_values float8[], spot_rates float8[], max_iterations int = 1000, tolerance float8 = 1e-8)` | `float8` | the premium at which `sc_fsc_emv` is `market_value`, from 0; an error when it isn't within `tolerance` after `max_iterations` steps, or the value stops changing with the premium |

The arrays must be one-dimensional, the same length and without NULLs: an error names the one that
isn't. Both are `IMMUTABLE` and `PARALLEL SAFE`.

## Calling 1web (sc_oneweb)

The database asks the 1web site to run one of its functions by name and gets back the answer's data.
It isn't general HTTP: the only request is "run `name` with these params" on the one site the
settings name for this database (since 1.14.0, extension 1.16; it replaces libpgru's `fetch_curl`).

```sql
SELECT sc_oneweb('ping');                                         -- 1web's data, as jsonb
SELECT sc_oneweb('id_lookup', '{"id_number": "...", "calling_user": 42}', 60000);
SELECT sc_oneweb_config();                                        -- the settings in force, without the key
```

| Function | Returns | Notes |
|---|---|---|
| `sc_oneweb(name text, params jsonb = '{}', timeout_ms integer = NULL)` | `jsonb` | 1web's `data` (JSON `null` is SQL `NULL`); `name` must match `^[a-z][a-z0-9_]{0,63}$`; NULL `params` is `{}`; `timeout_ms` (1000 to 600000) is this call's limit instead of the file's |
| `sc_oneweb_config()` | `jsonb` | `database`, `config_file`, `section`, `url`, `key_from` (`key_file` or `key`), `key_file`, `key_bytes`, the limits, `ca_file`, `on_error` |

Both are `VOLATILE` and `PARALLEL UNSAFE`. EXECUTE is revoked from PUBLIC: only the owner (a superuser)
runs them, and 1web grants `SECURITY DEFINER` wrappers of its own.

**Settings** come from a file on the database server, never from the database (which may be a copy
restored from production). The file is `/etc/sc-pglib/oneweb.ini` (owner root, group postgres, mode
0640), or another named by `sc_pglib.oneweb_config` (superusers only). It's read again whenever it
changes.

```ini
[default]                 ; for a database without its own section
url = https://example.com/interface/index.php/
key_file = /etc/sc-pglib/oneweb.key    ; or key = <secret>; at least 32 bytes
timeout_ms = 30000
connect_timeout_ms = 5000
max_response_bytes = 10485760
ca_file =                 ; a CA bundle used instead of the system's
on_error = error          ; or warning: a WARNING and NULL instead of an ERROR

[database whd_12345]      ; a branch database calls its own branch site; the rest from [default]
url = https://whd-12345.example.com/interface/index.php/
```

The section is `[database <current_database()>]`, else `[default]`. Without the file, a section that
applies, a `url` or a key, a call is an ERROR saying sc_oneweb isn't set up for the database: there's no
built-in URL. `url` must be `https://` and end with `/`. A key file's surrounding white space (its line
end) isn't part of the key. Comments start a line, or follow a space at a line's end, so a `key =` can't
hold " ;" or " #". Unknown settings and sections are errors.

**The request** is `POST <url><name>` with `params` as compact JSON (`Content-Type: application/json`,
`User-Agent: sc-pglib/<version>`) and these headers:

| Header | |
|---|---|
| `X-OneWeb-Database` | `current_database()` |
| `X-OneWeb-Role`, `X-OneWeb-Session-Role` | `current_user` (in a SECURITY DEFINER wrapper, its owner) and `session_user` |
| `X-OneWeb-Timestamp` | Unix seconds |
| `X-OneWeb-Nonce` | 16 random bytes, 32 hex digits |
| `X-OneWeb-Signature` | hex HMAC-SHA256 with the key over `name \n timestamp \n nonce \n database \n body`, the body exactly as sent |

A test vector for the other side: key `0123456789abcdef0123456789abcdef`, name `ping`, timestamp
`1700000000`, nonce `00112233445566778899aabbccddeeff`, database `1web`, body `{"hello":"world"}` sign
as `47000de7c86714a083c28418a3a8836059e07399f871fafdc5954c38ba3fdcda` (PHP:
`hash_hmac('sha256', "ping\n1700000000\n00112233445566778899aabbccddeeff\n1web\n{\"hello\":\"world\"}", $key)`).

TLS always checks the server's certificate and name (`ca_file` only changes which CAs are trusted);
redirects aren't followed and no proxy is used, whatever the environment says.

**The answer**: HTTP 200 with `{"ok": true, "data": ...}` gives `data` (numbers keep every digit).
`{"ok": false, "error": "..."}` is an ERROR with that message, naming the call:
`sc_oneweb(id_lookup): no such person`. Anything else (another status, not JSON, no `ok`, larger than
`max_response_bytes`, a timeout, a failed connection or certificate) is an ERROR naming the call, the
HTTP status and at most 200 characters of the body. With `on_error = warning` it's a WARNING and NULL
instead (a missing or wrong settings file is always an ERROR). Every call has its own answer: a failure
never returns an earlier call's data.

A cancel (`pg_cancel_backend`, `statement_timeout`) or a terminate stops the transfer at once. Params,
bodies and the key never go into the server's log; at `DEBUG1` it says the name, the HTTP status and
the milliseconds.

## Text, bounces and HTTP (since 1.18)

What 1web's plperlu and plpython3u functions did, natively, so the database can drop the untrusted
languages (they run as the postgres user for whoever calls them):

| Function | Does | Replaces |
|---|---|---|
| `sc_html_encode(text)` | HTML entities as Perl's HTML::HTML5::Entities encodes them | `html_encode` |
| `sc_html_decode(text)` | every HTML5 named, decimal and hex reference decoded | `html_decode_work` |
| `sc_uri_encode(text)` | every byte but `A-Z a-z 0-9 - . _ ~` as `%XX` | `uri_encode` |
| `sc_reverse_dns(inet)` | the address' name in reverse DNS, NULL when none | `gethostbyaddr` |
| `sc_read_dsn(path)` | a bounce's fields as jsonb (Status, Action, Diagnostic-Code, Message-ID ...) | `correspondence.read_dsn` |
| `sc_read_text(path)` | a text file's content | the TruckAssist JSON files' Python |
| `sc_write_text(path, text, append = false)` | a text file written or appended to; its bytes | the same; `hr.queue_slips`' mailparams |
| `sc_http_get(url, params, headers, timeout_ms)` | an HTTP GET: `{status, content_type, body, json}` | `truckassist.webfleet_video_link` |

The file functions keep to the places the others do (read: the output and efile folders; write: the
output folder; any path for roles with `pg_read_server_files`/`pg_write_server_files`).
`sc_http_get` fetches only URLs under `sc_pglib.http_urls`, a list set in postgresql.conf (or
`ALTER SYSTEM`), commas between: `https://host` allows any path there, `https://host/path` that path
and below. Its default holds what the Python functions fetched (Webfleet's `/extern`, Firebase and
Google's sign-in). It follows no redirects; `params` go into the query (`'{"action": "x"}'`).
`sc_read_dsn`, `sc_read_text`, `sc_write_text` and `sc_http_get` are revoked from PUBLIC: grant
them, or SECURITY DEFINER wrappers, to the roles that need them.

```sql
SELECT sc_html_encode('Café <b> & €5');                       -- Café &lt;b&gt; &amp; &euro;5
SELECT sc_read_dsn('/var/www/data/output/dsn/1234.eml') ->> 'Status';
SELECT sc_http_get('https://csv.webfleet.com/extern', '{"action": "showVideoLink"}') -> 'json';
```

## XML and PHP serialize() as JSON (since 1.19; cleaning since 1.23; shapes, rows and JSON as XML since 1.24)

Stored SOAP replies (xml or text columns) as `jsonb`, by sc-web's `sc::web::xml_to_json`: the
converter sc-phplib's `SC\Xml::toJson()` uses, so a reply converted in PHP when it arrives and an old
row converted here are the same bytes. All are `IMMUTABLE STRICT PARALLEL SAFE`.

| Function | Returns |
|---|---|
| `sc_xml_to_jsonb(document xml, options jsonb = '{}')` | `jsonb` |
| `sc_xml_to_jsonb(document text, options jsonb = '{}')` | `jsonb` |
| `sc_xml_to_json(document xml\|text, options jsonb = '{}')` | `json`: the converter's text as it is (compact, keys in document order) |
| `sc_php_unserialize(serialized text, options jsonb = '{}')` | `jsonb`: PHP's `serialize()` text, as `json_encode()` would have it |
| `sc_php_unserialize_gz(data text, options jsonb = '{}')` | `jsonb`: the same for `base64(gzcompress(serialize(...)))` |

- A SOAP Envelope (1.1 or 1.2) gives its Body's value; any other document is `{"Root": value}`.
- Namespace prefixes go (`a:Name` is `"Name"`), and so do `xmlns` declarations.
- An element with only text is that text, a string: `"04012345"` keeps its leading zero. Empty
  (or only white space), or `i:nil="true"`: `null`.
- Otherwise an object: `"@name"` for each attribute, each child element in the order it first
  appears (an array when it's repeated), then `"#text"` for text beside elements.
- The text is read in the database's encoding, whatever its XML declaration says.

`options`: `soap` (true: an Envelope gives its Body), `root` (start at the first element with this
name, at any depth; null when there's none), `arrays` (names that are always arrays), `types` (false:
`true`/`false` and plain numbers such as `12.50` stay strings), `prefixes` (false), and `on_error`:
`"error"` (the default) raises, `"null"` gives NULL, so a batch skips what isn't XML. A key it doesn't
know is an error. The unserialize functions take `on_error` only.

Since 1.23 the XML functions also clean as they convert, in the same pass (sc-web's
`xml_json_filter`):

| Option | Does |
|---|---|
| `strip_empty` | leaves out keys whose value is `null`, `""`, `{}` or `[]`, at every level, and what becomes empty with them (in arrays only `{}`/`[]` items go); nothing left: `null` |
| `drop_keys` | patterns (`*`, `?`) on whole keys, attributes with their `@`: `["*FieldSpecified", "@type"]` |
| `drop_values` | keys whose text is exactly one of these go: `["0001-01-01T00:00:00"]` |
| `null_values` | text that is exactly one of these is `null` |
| `trim` | spaces, tabs and line breaks around text and attribute values go |
| `nested_xml` | an element's text that is itself an XML document becomes its JSON (same options, not `root`; four levels at most) |
| `types` | also a list of key patterns: only those are typed |
| `string_keys` | key patterns never typed (`["*Id"]` keeps leading zeros with `types: true`) |

```sql
SELECT sc_xml_to_jsonb(result, '{"on_error": "null", "strip_empty": true, "drop_keys": ["*FieldSpecified", "@xmlns*", "@type"],
                                 "drop_values": ["0001-01-01T00:00:00"]}')
  FROM vehicle.enatis_vehicle_data_raw;
```

Since 1.24 (extension 1.20) they also shape it (sc-web's `xml_json_shape`), and there are rows, a
well-formed check and the way back:

| Option | Does |
|---|---|
| `root` | also a path of element names: `"Result/response"`, `"/Envelope/Body/R"` |
| `root_fallback` | `root` missing: the whole document instead of `null` |
| `keep_keys` | only keys these patterns match, and what holds them |
| `unwrap` | `{"Vehicles":{"Vehicle":[...]}}` is `{"Vehicles":[...]}` |
| `rename` | `{"pattern": "new key"}` |
| `attribute_prefix`, `text_key`, `attributes` | `"@"`, `"#text"`, `true` |
| `date_only` | `2024-05-01T00:00:00` (with `.000`, `Z`, `+02:00`) is `2024-05-01` |
| `pretty` | indented (`sc_xml_to_json`; `jsonb` has its own layout) |
| `max_bytes`, `max_depth` | larger or deeper is an error (`on_error` applies) |
| `null_result` | `"null"`: SQL NULL where the result is JSON `null` (nothing left, no root) |

Key patterns (`arrays`, `drop_keys`, `keep_keys`, `unwrap`, `rename`, `types`, `string_keys`) take
paths too: `"Vehicle/Owner"` is an Owner key in a Vehicle key at any depth, `"/R/Id"` from the top.

| Function | Returns |
|---|---|
| `sc_xml_rows(document xml\|text, element text, options jsonb = '{}')` | `setof jsonb`: each such element's value (a name or a path); with `strip_empty` empty ones left out |
| `sc_xml_is_xml(document text)` | `boolean`: well-formed XML with a root |
| `sc_json_to_xml(document json\|jsonb, options jsonb = '{}')` | `text`: options `root`, `soap`, `namespace`, `declaration` (true), `nil`, `attribute_prefix`, `text_key`, `pretty`, `on_error` |

```sql
SELECT r ->> 'OrgnlEndToEndId', r ->> 'TxSts' FROM isopain, sc_xml_rows(isopain.doc, 'TxInfAndSts') r;
SELECT sc_xml_to_jsonb(response_xml, '{"root": "GetConvergedDataRequestResponse", "root_fallback": true,
                                      "strip_empty": true, "null_result": "null"}') FROM ...;
SELECT sc_json_to_xml('{"GetInfo": {"Id": "04"}}'::json, '{"soap": true, "namespace": "http://tempuri.org/"}');
```

Since 1.25 (extension 1.21) there are a few more options (sc-web's `xml_json_extra`), one value, a key
survey and JSON as `xml`:

| Option | Does |
|---|---|
| `nocase` | every pattern and path ignores ASCII case |
| `boolean_values`, `boolean_keys` | `{"Y": true, "N": false}`: such text as booleans (under `boolean_keys` if any; never `string_keys`) |
| `number_format`, `number_keys` | `"za"` (`R 1 500,00`) or `"en"` (`$1,500.00`): such text as numbers under `number_keys` (none: where `types` is on) |
| `sort_keys` | jsonb's key order in `sc_xml_to_json`'s text, so it hashes as the stored jsonb |
| `on_error` | also `"message"` (to_json(b), rows): `{"error": "why"}` in its place |

| Function | Returns |
|---|---|
| `sc_xml_value(document xml\|text, path text, options jsonb = '{}')` | `text`: the first match's text (`"Result/Vin"`, `"V/@n"`), NULL when empty, nil or missing; reads only up to it. Options `nocase`, `trim`, `null_values`, `on_error` |
| `sc_xml_keys(document xml\|text, options jsonb = '{}')` | `table(path text, type text, count integer)`: the JSON's keys, what they hold (`empty` for `""`, `{}`, `[]`) and how often |
| `sc_json_as_xml(document json\|jsonb, options jsonb = '{}')` | `xml`: `sc_json_to_xml`'s XML, for `xpath()` |

```sql
SELECT sc_xml_value(reply, 'Result/VinOrChassis', '{"trim": true}') FROM ...;
SELECT k.path, k.type, sum(k.count) FROM t, sc_xml_keys(t.reply) k GROUP BY 1, 2 ORDER BY 1;
```

A reply saved with a UTF-8 byte order mark before `<?xml` (TransUnion's from before mid-2024) converts fine; a caller's own "starts with `<`" check would reject it, so use `sc_xml_is_xml` instead.

That gives what a recursive PL/pgSQL cleaner over `sc_xml_to_jsonb(result)` gives, about 7 times as
fast in all, and a little faster than the plain conversion (less to write): 3,000 eNaTIS replies took
329 ms, against 361 ms unfiltered and 2,337 ms unfiltered then cleaned in PL/pgSQL.

```sql
SELECT sc_xml_to_jsonb(result) -> 'GetVehicleInfoResponse' -> 'GetVehicleInfoResult' ->> 'ApplicationID'
  FROM vehicle.enatis_vehicle_data_raw;
UPDATE vehicle.tu_value_lookup_raw SET doc = sc_xml_to_jsonb(response, '{"on_error": "null"}');
SELECT sc_xml_to_jsonb(sc_php_unserialize_gz(result) -> 'Result' ->> 'response', '{"on_error": "null"}')
  FROM vehicle.tu_value_lookup;
SELECT sc_xml_to_jsonb('<a><b>1</b><b>2</b></a>', '{"types": true}');   -- {"a": {"b": [1, 2]}}
```

A 7.8 KB eNaTIS reply takes about 175 µs as `jsonb` (130 µs as `json`), a 4.5 KB AutoInsight
reply about 90 µs, on one core of a build server (Xeon Silver 4509Y, PostgreSQL 18): 6,000 to
11,000 replies a second a core. `xpath('//*', ...)` alone takes about 540 µs on the same eNaTIS
replies.

## One value gzipped (extension 1.22, sc-pglib 1.26)

For compressed `bytea` columns: gzip -6 is often a third smaller than PostgreSQL's own TOAST
compression on XML and JSON.

| Function | Returns |
|---|---|
| `sc_gzip(data bytea, level integer = 6)` | `bytea`: a gzip stream (RFC 1952), which PHP `gzdecode()` and `gunzip` read. Level -1 (zlib's default) or 0 (stored) to 9 |
| `sc_gzip(data text, level integer = 6)` | `bytea`: the text's UTF-8 bytes, gzipped |
| `sc_gunzip(data bytea, max_size bigint = 1073741819)` | `bytea`: gzip (members one after another too) or zlib data (PHP `gzcompress()`), told apart by the header |
| `sc_gunzip_text(data bytea, max_size bigint = 1073741819)` | `text`: the same, read as UTF-8 into the database's encoding |

All are immutable, strict (NULL in, NULL out) and parallel safe. Raw deflate (PHP `gzdeflate()`)
has no header and isn't read. Decompressing never makes more than `max_size` bytes, so a small
"gzip bomb" raises instead of filling memory; the default is the largest value PostgreSQL holds.
Errors: corrupt, truncated or unknown data `22P03` (invalid_binary_representation), a result
past `max_size` or 1 GB `54000` (program_limit_exceeded), a bad level or max_size `22023`, and
invalid UTF-8 (or a NUL byte) in `sc_gunzip_text` PostgreSQL's own `22021`.

```sql
UPDATE cache.webservice SET result_gz = sc_gzip(result) WHERE result_gz IS NULL;
SELECT sc_gunzip_text(result_gz, 50000000) FROM cache.webservice WHERE id = 1;
```

## Redis

`sc_pglib` talks to Redis (standalone or Cluster) through `sc::redis::client`, mainly
so triggers can keep Redis up to date for other programs to read. Connection
settings are a foreign server of the `sc_redis` wrapper, as `dblink` does it:

```sql
CREATE SERVER cache FOREIGN DATA WRAPPER sc_redis OPTIONS (servers 'redis1;redis2:6380');
-- Only for a Redis that needs a password; per role, or FOR PUBLIC:
CREATE USER MAPPING FOR PUBLIC SERVER cache OPTIONS (password 'secret');
-- Other roles need USAGE on the server:
GRANT USAGE ON FOREIGN SERVER cache TO app;
```

| Server option | Default | |
|---|---|---|
| `servers` | required | one or more `host[:port]`, separated by `;` (port 6379 by default) |
| `connect_timeout_ms` | `1000` | |
| `timeout_ms` | `1000` | how long a command waits for its reply |
| `retry_interval_ms` | `10000` | after Redis was unreachable, how long calls skip it |
| `on_error` | `warning` | `warning`: a failure is a WARNING and the call returns `false`/`NULL`; `error`: it raises an ERROR |

| Function | Returns |
|---|---|
| `sc_redis_set(server, key, value)` | `boolean`: stored |
| `sc_redis_get(server, key)` | `text`, `NULL` when there's no such key |
| `sc_redis_del(server, key)` | `bigint`: keys removed |
| `sc_redis_hset(server, key, field, value)` | `boolean`: stored |
| `sc_redis_hget(server, key, field)` | `text`, `NULL` when there's no such field |
| `sc_redis_hmget(server, key, fields text[])` | `jsonb`: `{"field": "value", ...}` for the requested fields, `null` for missing ones |
| `sc_redis_hgetall(server, key)` | `jsonb`: every field of the hash, `{}` when there's no such key |
| `sc_redis_sadd(server, key, member)`, `sc_redis_sadd(server, key, members text[])` | `bigint`: members added (not counting ones already there) |
| `sc_redis_srem(server, key, member)`, `sc_redis_srem(server, key, members text[])` | `bigint`: members removed |
| `sc_redis_scard(server, key)` | `bigint`: members in the set, `0` when there's no such key |
| `sc_redis_smembers(server, key)` | `text[]`: the members, sorted; `{}` when there's no such key |
| `sc_redis_sismember(server, key, member)` | `boolean`: whether it's a member |

```sql
SELECT sc_redis_hmget('cache', 'vehicle:1', array['name', 'colour']);  -- {"name": "first", "colour": null}
SELECT sc_redis_hgetall('cache', 'vehicle:1') ->> 'name';                 -- first
SELECT sc_redis_sadd('cache', 'online', array['vehicle:1', 'vehicle:2']);    -- 2
SELECT 'vehicle:1' = ANY(sc_redis_smembers('cache', 'online'));              -- true
```

A trigger keeping a hash per row up to date:

```sql
CREATE FUNCTION vehicle_to_redis() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        PERFORM sc_redis_del('cache', 'vehicle:' || OLD.id);
        RETURN OLD;
    END IF;
    PERFORM sc_redis_hset('cache', 'vehicle:' || NEW.id, 'name', NEW.name);
    RETURN NEW;
END $$;

CREATE TRIGGER vehicle_to_redis AFTER INSERT OR UPDATE OR DELETE ON vehicle
    FOR EACH ROW EXECUTE FUNCTION vehicle_to_redis();
```

How it behaves:

- **One connection per session.** Each database session (backend process) connects
  on its first call to a server and keeps that connection, so a call costs one
  round trip. A connection that broke while idle is replaced transparently.
  Changing the server's or user mapping's options makes the next call reconnect.
- **Not transactional.** A write happens at once and stays even if the
  transaction rolls back.
- **Never stuck on an outage.** Calls time out after `timeout_ms`. When Redis
  can't be reached, the call warns once and the server is skipped (no waiting)
  for `retry_interval_ms`, so a bulk update doesn't wait on every row. With the
  default `on_error 'warning'` a trigger never fails the statement that fired it.
- Arguments are `STRICT`: a `NULL` key or value makes the call return `NULL`
  without doing anything.
- Existing databases get these with `ALTER EXTENSION sc_pglib UPDATE`.

## Firebase

`sc_pglib` reads and writes a Firebase Realtime Database through `sc::firebase`,
signed in with a Google service account, in place of PL/Python and the
`firebase_admin` package. Settings are a foreign server of the `sc_firebase`
wrapper, and the service account's key a user mapping:

```sql
CREATE SERVER app_db FOREIGN DATA WRAPPER sc_firebase
    OPTIONS (url 'https://example-app.firebaseio.com', root 'devices');
-- the key as a file the postgres user can read (chmod 640, group postgres) ...
CREATE USER MAPPING FOR app_role SERVER app_db OPTIONS (credentials_file '/etc/postgresql/firebase.json');
-- ... or its JSON itself; PostgreSQL shows a mapping's options only to its owner and superusers
CREATE USER MAPPING FOR app_role SERVER app_db OPTIONS (service_account '{"type": "service_account", ...}');
GRANT USAGE ON FOREIGN SERVER app_db TO app_role;
```

| Server option | Default | |
|---|---|---|
| `url` | (required) | the database: `https://<name>.firebaseio.com` |
| `root` | the database's root | the path every call's path is under, so a development database can use another (`testing1`) |
| `timeout_ms` | `30000` | a request's limit, 1000 to 600000 |
| `on_error` | `error` | `error`: a failure is an ERROR; `warning`: a WARNING, and the call returns NULL (false) |

| Function | |
|---|---|
| `sc_firebase_get(server, path, shallow default false)` | `jsonb`; NULL when there's nothing. `shallow`: a node's children as `true` |
| `sc_firebase_keys(server, path)` | `text[]`: the child keys, sorted |
| `sc_firebase_set(server, path, value jsonb)` | `boolean`: replaced what was there |
| `sc_firebase_update(server, path, values jsonb)` | `boolean`: each member written under path; a member's name may be a path, so several places change at once, all or none; null removes |
| `sc_firebase_push(server, path, value jsonb)` | `text`: the new child's key |
| `sc_firebase_remove(server, path)` | `boolean` |
| `sc_firebase_move(server, from, to, overwrite default false)` | `boolean`: moved in one update, never in both places or neither; false when there's nothing at `from` or `to` is taken |

```sql
SELECT sc_firebase_set('app_db', '42/350000000000001', '{"lat": -26.2, "lng": 28.0, "online": 1}');
SELECT sc_firebase_get('app_db', '42/350000000000001');
SELECT sc_firebase_keys('app_db', '42');
-- only the devices that changed, in one request
SELECT sc_firebase_update('app_db', '42', jsonb_build_object('350000000000001/online', 0, 'timestamp', now()));
SELECT sc_firebase_move('app_db', '42/350000000000001', '43/350000000000001');
```

Each session keeps one client per server, so its access token (an hour's worth)
serves every call in that time. Writes aren't transactional: they happen at once
and stay when the transaction rolls back.

### Foreign tables

A foreign table maps a path and the key levels under it to rows: every object
node at the last key level is a row, the keys on the way to it are its key
columns, and its fields fill the other columns by name (or the column option
`field`, which may be a path into the node: `'gps/lat'`), converted to each
column's type. Nodes that aren't objects, such as a `timestamp` beside the
devices, are passed over.

```sql
CREATE FOREIGN TABLE device (
    account_id text, imei text,                    -- the keys, a level each
    lat float8, lng float8, speed int, online int, reg_nr text,
    sats int OPTIONS (field 'gps/sat'),            -- a field under another name, or deeper
    raw jsonb OPTIONS (field 'gps')                -- json and jsonb columns get the field as JSON
) SERVER app_db OPTIONS (path '', keys 'account_id,imei');

SELECT * FROM device WHERE account_id = '42';      -- fetches <root>/42 only
SELECT account_id, count(*) FROM device GROUP BY 1; -- reads the whole path once
```

| Table option | |
|---|---|
| `path` | where the rows are, under the server's `root` (default: the root itself) |
| `keys` | the key columns, one per level under the path, comma-separated; none: the node at the path is the one row |

A `WHERE` that sets key columns with `=` (a constant, or a parameter of a
prepared statement or a PL/pgSQL variable) narrows what's fetched: the leading
ones join the path (`EXPLAIN` shows it as `Firebase path: <root>/{account_id}`),
and later ones filter the walk. Every condition is still checked by
PostgreSQL. Otherwise the whole path is read, once per scan. An empty string is
NULL in a column that isn't text-like, as the device records keep `""` for
unknown numbers.

Writing goes through the same table. A statement's changes are collected and
sent as **one multi-path update** when it ends, so they're all written or none
are:

| | |
|---|---|
| `INSERT` | the row's node, **replacing** one with the same keys; its non-NULL columns as fields |
| `UPDATE` | only the columns it sets, each a field; NULL removes the field. Setting a key column **moves** the node: the old one is read (fields without a column too), the new values applied, and it's removed where it was, in the same update |
| `DELETE` | the node |

```sql
-- the daily refresh: every device, replaced
INSERT INTO device (account_id, imei, lat, lng, online)
    SELECT account_id, imei, latitude, longitude, online FROM truckassist.firebase_daily_device_refresh();
-- only what changed
UPDATE device SET online = 0, speed = 0 WHERE account_id = '42' AND imei = '350000000000001';
-- a device to another account (firebase_move_device)
UPDATE device SET account_id = '43' WHERE account_id = '42' AND imei = '350000000000001';
DELETE FROM device WHERE account_id = '42' AND imei = '350000000000002';
```

Key columns identify the rows, so a table needs `keys` to be written, and a key
can't be NULL, empty, or hold `.` `$` `#` `[` `]` `/`. As with the functions,
writes aren't undone when the transaction rolls back.

## How it fits together

- The module (`sc_pglib.so`, or `sc_pglib.dylib` on macOS) is a PostgreSQL
  loadable module using the version-1 calling convention: `src/sc_pglib.cpp`
  (base64), `src/sc_redis.cpp` (Redis), `src/sc_xlsx.cpp` (Excel workbooks and CSV files), `src/xlsx_format.cpp` (a sheet's formatting) and `src/sc_files.cpp` with `src/folders.cpp` (files, folders and the server's logs), `src/sc_fsc.cpp` with `src/fsc/` (capital and reserving),
  linking `sc::sc-redis` and `sc::sc-core` statically, and hiredis and
  sc-office's shared library dynamically. `src/pg_glue.h` has the rules
  for mixing C++ and PostgreSQL: C++ exceptions never reach PostgreSQL, and
  nothing that can raise a PostgreSQL error runs while a C++ object is alive,
  because `ereport()` `longjmp()`s past destructors.
- `sql/sc_pglib.control` and the `sql/sc_pglib--*.sql` scripts are what `CREATE
  EXTENSION` reads: `sc_pglib--1.0.sql` (base64) and the updates `1.0--1.1`
  (Redis), `1.1--1.2` (`hmget`, `hgetall`), `1.2--1.3` (sets), `1.3--1.4` (`sc_xlsx`), `1.4--1.5` (`sc_read_xlsx`), `1.5--1.6` (sheets as rows, `sc_xlsx_sheets`) `1.6--1.7` (`sc_csv`, `sc_read_csv`), `1.7--1.8` (`sc_mkdir`), `1.8--1.9` (`sc_csvzip`, `sc_read_csvzip`), `1.9--1.10` (`sc_csvzip` with several files), `1.10--1.11` (`sc_xlsx` with formatting) `1.11--1.12` (CSV gzipped, in an encoding and added to an archive; `sc_move`, `sc_list_files`, `sc_remove_log`), `1.12--1.13` (Firebase), `1.13--1.14` (Firebase foreign tables) `1.14--1.15` (`sc_fsc_emv`, `sc_fsc_solve_risk_prem`) `1.15--1.16` (`sc_oneweb`, `sc_oneweb_config`), `1.16--1.17` (`sc_csvgz`, `sc_read_csvgz`), `1.17--1.18` (text, bounces and HTTP) and `1.18--1.19` (XML and PHP serialize() as JSON, `src/sc_xml.cpp`) and `1.19--1.20` (`sc_xml_rows`, `sc_xml_is_xml`, `sc_json_to_xml`) and `1.20--1.21` (`sc_xml_value`, `sc_xml_keys`, `sc_json_as_xml`). They and the module install into the server's own directories
  (`pg_config --sharedir`/extension and `--pkglibdir`).
- The extension version (`1.21`) is separate from the package version. A package
  update replaces the module in place; adding or changing SQL objects needs a new
  extension version with an update script (`sc_pglib--1.20--1.21.sql`), after which
  databases run `ALTER EXTENSION sc_pglib UPDATE`.

## Building

An extension is built for one PostgreSQL major version: the one whose *server*
`pg_config` is used. On Ubuntu that's fixed per release (`SC_PGLIB_PG_MAJOR`,
see the table above), and `postgresql-server-dev-<version>` is installed if it's
missing; jammy's build server has the PGDG repository for it, pinned so it never
upgrades Ubuntu packages on its own. Elsewhere (macOS) it's the newest server
found, such as Homebrew's `postgresql@<version>`. Pick another with
`-DSC_PGLIB_PG_MAJOR=<version>` or `-DSC_PGLIB_PG_CONFIG=/path/to/pg_config`. The
`.deb` depends on `postgresql-<version>` to match.

On macOS, installing is off by default (`SC_PGLIB_INSTALL`), since the server's
directories belong to Homebrew and `install.sh` installs with `sudo`.

## Testing

`test-extension` starts a throwaway PostgreSQL cluster (Unix socket only, in a
temporary directory) and checks the functions, without installing anything. With
PostgreSQL 18 or later it loads the extension with a real `CREATE EXTENSION`,
staged through `extension_control_path`, and also checks updating from 1.0;
older servers run the extension scripts directly. It is skipped where it can't
run: without the server binaries (`initdb`, `pg_ctl`), or as root.

The Redis checks always cover option validation, an unreachable server (one
warning, then fast skips; `on_error 'error'`) and permissions. With
`SC_REDIS_DEMO_SERVER` set they also run against that Redis, including a trigger,
and with `SC_REDIS_TEST_PASSWORD` a password-protected server through a user
mapping (both come from `scripts/test.env` in the suite).
