#!/bin/bash
# Loads the built extension into a throwaway PostgreSQL cluster and checks its functions,
# without installing anything. PostgreSQL 18 and later can find an extension outside their own
# directories (extension_control_path), so there it is staged in the work directory and loaded
# with a real CREATE EXTENSION. Older servers run the extension script directly instead, with
# MODULE_PATHNAME replaced by the library's path.
#
# Usage: extension.sh <sc_pglib library> <sc_pglib--1.0.sql> <PostgreSQL bindir>
# Exits 77 (skipped) where a cluster can't be started.
set -euo pipefail

library=$1
script=$2
bindir=$3
sql_dir=$(dirname "$script")

skip() {
    echo "SKIPPED: $*"
    exit 77
}
[ "$(id -u)" != 0 ] || skip "initdb refuses to run as root"
for tool in initdb pg_ctl psql; do
    [ -x "$bindir/$tool" ] || skip "no $bindir/$tool (install the PostgreSQL server to run this test)"
done

# A fixed locale: on macOS the server won't start without one in its environment ("postmaster
# became multithreaded during startup"), and it keeps results the same everywhere.
export LC_ALL=C

work=$(mktemp -d "${TMPDIR:-/tmp}/sc-pglib-test.XXXXXX")
cleanup() {
    "$bindir/pg_ctl" -D "$work/data" -m immediate stop >/dev/null 2>&1 || true
    rm -rf "$work"
}
trap cleanup EXIT

major=$("$bindir/postgres" --version | grep -oE '[0-9]+' | head -1)
# Only a Unix socket in the work directory, no TCP, so nothing clashes with a real server.
server_options="-k $work -c listen_addresses=''"
if [ "$major" -ge 18 ]; then
    mkdir -p "$work/share/extension" "$work/lib"
    cp "$sql_dir"/sc_pglib.control "$sql_dir"/sc_pglib--*.sql "$work/share/extension/"
    cp "$library" "$work/lib/"
    server_options+=" -c extension_control_path='$work/share:\$system' -c dynamic_library_path='$work/lib:\$libdir'"
fi

"$bindir/initdb" -D "$work/data" -A trust -U postgres -E UTF8 --locale=C --no-sync >"$work/initdb.log"
if ! "$bindir/pg_ctl" -D "$work/data" -l "$work/server.log" -w -o "$server_options" start >/dev/null; then
    echo "PostgreSQL did not start; server log:"
    cat "$work/server.log"
    exit 1
fi

psql_run() {
    "$bindir/psql" -h "$work" -U postgres -d postgres -X -q -A -t -v ON_ERROR_STOP=1 "$@"
}
if [ "$major" -ge 18 ]; then
    echo "PostgreSQL $major: CREATE EXTENSION sc_pglib"
    psql_run -c "create extension sc_pglib"
    check_extension=1
else
    echo "PostgreSQL $major: running the extension scripts directly (CREATE EXTENSION of an uninstalled extension needs 18)"
    for step in sc_pglib--1.0.sql sc_pglib--1.0--1.1.sql sc_pglib--1.1--1.2.sql sc_pglib--1.2--1.3.sql sc_pglib--1.3--1.4.sql sc_pglib--1.4--1.5.sql sc_pglib--1.5--1.6.sql sc_pglib--1.6--1.7.sql sc_pglib--1.7--1.8.sql sc_pglib--1.8--1.9.sql sc_pglib--1.9--1.10.sql sc_pglib--1.10--1.11.sql sc_pglib--1.11--1.12.sql sc_pglib--1.12--1.13.sql sc_pglib--1.13--1.14.sql sc_pglib--1.14--1.15.sql sc_pglib--1.15--1.16.sql sc_pglib--1.16--1.17.sql sc_pglib--1.17--1.18.sql sc_pglib--1.18--1.19.sql sc_pglib--1.19--1.20.sql sc_pglib--1.20--1.21.sql sc_pglib--1.21--1.22.sql; do
        sed -e '/^\\echo/d' -e "s|MODULE_PATHNAME|$library|g" "$sql_dir/$step" | psql_run
    done
    check_extension=0
fi

failures=0
# check <expected output> <sql>; expected may start with "~" to mean "contains".
check() {
    local expected=$1 sql=$2 actual
    actual=$(psql_run -c "$sql" 2>&1) || true
    if [[ $expected == "~"* && $actual == *"${expected:1}"* ]] || [ "$actual" == "$expected" ]; then
        echo "ok: $sql"
    else
        echo "FAILED: $sql"
        echo "  expected: $expected"
        echo "  actual:   $actual"
        failures=$((failures + 1))
    fi
}

check "SGVsbG8gV29ybGQh" "select sc_base64_encode('Hello World!')"
check "SGVsbG8gV29ybGQh" "select sc_base64_encode('Hello World!'::bytea)"
check "Hello World!" "select convert_from(sc_base64_decode('SGVsbG8gV29ybGQh'), 'UTF8')"
check '\x00ff10e9' "select sc_base64_decode(sc_base64_encode('\x00ff10e9'::bytea))"
check "t" "select sc_base64_encode(convert_to('simply-cpp', 'UTF8')) = encode(convert_to('simply-cpp', 'UTF8'), 'base64')"
check "" "select sc_base64_encode('')"
check "t" "select sc_base64_encode(null::text) is null and sc_base64_decode(null) is null"
check "1000000" "select length(sc_base64_decode(sc_base64_encode(repeat('x', 1000000))))"
check "~ERROR:  Invalid base64 (size)" "select sc_base64_decode('SGVsbG8')"
check "~ERROR:  Invalid base64 character" "select sc_base64_decode('!!!!')"
check "alive" "select 'alive'"

# --- XML and PHP serialize() as JSON ---
soap='<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><R xmlns="urn:r" xmlns:i="http://www.w3.org/2001/XMLSchema-instance"><Id>04012345</Id><Nil i:nil="true"/><Ok>true</Ok><Item>1</Item><Item>2.50</Item><Unit u="mm">12</Unit></R></s:Body></s:Envelope>'
check '{"R":{"Id":"04012345","Nil":null,"Ok":"true","Item":["1","2.50"],"Unit":{"@u":"mm","#text":"12"}}}' "select sc_xml_to_json('$soap'::xml)"
check '{"R":{"Id":"04012345","Nil":null,"Ok":"true","Item":["1","2.50"],"Unit":{"@u":"mm","#text":"12"}}}' "select sc_xml_to_json('$soap'::text)"
check '{"R": {"Id": "04012345", "Ok": "true", "Nil": null, "Item": ["1", "2.50"], "Unit": {"@u": "mm", "#text": "12"}}}' "select sc_xml_to_jsonb('$soap'::xml)"
check 't' "select sc_xml_to_jsonb('$soap'::text) = sc_xml_to_json('$soap'::text)::jsonb"
check '{"Id": "04012345", "Ok": true, "Nil": null, "Item": [1, 2.50], "Unit": {"@u": "mm", "#text": 12}}' "select sc_xml_to_jsonb('$soap', '{\"root\": \"R\", \"types\": true}')"
check '{"Envelope":{"Body":{"R":{"Id":["04012345"],"Nil":null,"Ok":"true","Item":["1","2.50"],"Unit":{"@u":"mm","#text":"12"}}}}}' "select sc_xml_to_json('$soap', '{\"soap\": false, \"arrays\": [\"Id\"]}')"
check '{"s:Body":{"R":"1"}}' "select sc_xml_to_json('<s:Envelope xmlns:s=\"urn:s\"><s:Body><R>1</R></s:Body></s:Envelope>', '{\"root\": \"Envelope\", \"prefixes\": true}')"
check 'null' "select sc_xml_to_jsonb('<a/>', '{\"root\": \"missing\"}')"
check '{"a": "café"}' "select sc_xml_to_jsonb('<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><a>café</a>'::text)"
check '~ERROR:  sc_xml_to_jsonb: sc::web: ' "select sc_xml_to_jsonb('<a><b></a>')"
check 't' "select sc_xml_to_jsonb('<a><b></a>', '{\"on_error\": \"null\"}') is null"
check 't' "select sc_xml_to_jsonb('<a/>'::text, null) is null and sc_xml_to_jsonb(null::text) is null"
clean='<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><R xmlns:i="http://www.w3.org/2001/XMLSchema-instance"><Date>0001-01-01T00:00:00</Date><DateFieldSpecified>false</DateFieldSpecified><Make i:type="t"> X </Make><Opt i:nil="true"/><Mass>1500</Mass><Id>0401</Id><Dash>-</Dash><Items><Item><Code/></Item><Item><Code>A</Code></Item></Items><Doc>&lt;v&gt;&lt;p&gt;1&lt;/p&gt;&lt;/v&gt;</Doc></R></s:Body></s:Envelope>'
check '{"R":{"Make":"X","Mass":1500,"Id":"0401","Items":{"Item":[{"Code":"A"}]},"Doc":{"v":{"p":1}}}}' "select sc_xml_to_json('$clean', '{\"strip_empty\": true, \"drop_keys\": [\"*FieldSpecified\", \"@xmlns*\", \"@type\"], \"drop_values\": [\"0001-01-01T00:00:00\"], \"null_values\": \"-\", \"trim\": true, \"nested_xml\": true, \"types\": true, \"string_keys\": [\"Id\"]}')"
check '{"R":{"Date":"0001-01-01T00:00:00","DateFieldSpecified":"false","Make":{"@type":"t","#text":" X "},"Opt":null,"Mass":1500,"Id":"0401","Dash":"-","Items":{"Item":[{"Code":null},{"Code":"A"}]},"Doc":"<v><p>1</p></v>"}}' "select sc_xml_to_json('$clean', '{\"types\": [\"Mass\", \"p\"]}')"
check 'null' "select sc_xml_to_jsonb('<a><b/></a>', '{\"strip_empty\": true}')"
check '~drop_keys must be a string or an array of strings' "select sc_xml_to_jsonb('<a/>', '{\"drop_keys\": 1}')"
# 1.24 / extension 1.20: shapes, rows, a well-formed check, JSON as XML
shape='<r><Vehicles><Vehicle n="1"><Make>A</Make><Date>2024-05-01T00:00:00</Date><Id>01</Id></Vehicle><Vehicle n="2"><Make>B</Make></Vehicle></Vehicles><Other><Make>C</Make></Other></r>'
check '{"r":{"cars":[{"_n":"1","Make":"A","Date":"2024-05-01","Id":"01"},{"_n":"2","Make":"B"}],"Other":{"Make":"C"}}}' "select sc_xml_to_json('$shape', '{\"unwrap\": \"Vehicles\", \"rename\": {\"Vehicles\": \"cars\"}, \"attribute_prefix\": \"_\", \"date_only\": true}')"
check '{"r":{"Vehicles":{"Vehicle":[{"Make":"A"},{"Make":"B"}]}}}' "select sc_xml_to_json('$shape', '{\"keep_keys\": [\"Vehicle/Make\"]}')"
check '{"Make":"C"}' "select sc_xml_to_json('$shape', '{\"root\": \"r/Other\"}')"
check 't' "select sc_xml_to_jsonb('$shape', '{\"root\": \"missing\", \"root_fallback\": true, \"soap\": false, \"attributes\": true}') = sc_xml_to_jsonb('$shape')"
check 't' "select sc_xml_to_jsonb('<a><b/></a>', '{\"strip_empty\": true, \"null_result\": \"null\"}') is null"
check 'null' "select sc_xml_to_jsonb('<a><b/></a>', '{\"strip_empty\": true}')"
check '~larger than 5 bytes' "select sc_xml_to_jsonb('<a>1</a>', '{\"max_bytes\": 5}')"
check 't' "select sc_xml_to_jsonb('<a><b><c/></b></a>', '{\"max_depth\": 2, \"on_error\": \"null\"}') is null"
check '{
    "a": "1"
}' "select sc_xml_to_json('<a>1</a>', '{\"pretty\": true}')"
check '{"Id": "1", "Sts": "ACCP"}
{"Id": "2"}' "select r from sc_xml_rows('<Doc><Tx><Id>1</Id><Sts>ACCP</Sts></Tx><Tx><Id>2</Id><Sts/></Tx></Doc>', 'Tx', '{\"strip_empty\": true}') r"
check '2' "select count(*) from sc_xml_rows('<Doc><Tx/><Tx/></Doc>'::xml, 'Doc/Tx')"
check '2' "select count(r) from (select sc_xml_rows('<Doc><Tx>1</Tx><Tx>2</Tx></Doc>', 'Tx') r) s"
check '0' "select count(*) from sc_xml_rows('not xml', 'Tx', '{\"on_error\": \"null\"}')"
check '~unknown option root' "select sc_xml_rows('<a/>', 'a', '{\"root\": \"a\"}')"
check 't|f|f|f' "select sc_xml_is_xml('<a/>'), sc_xml_is_xml('error code: 522'), sc_xml_is_xml('<html><br></html>'), sc_xml_is_xml('false')"
check '<a x="1"><b>2.50</b><b/><c>t</c></a>' "select sc_json_to_xml('{\"a\": {\"@x\": \"1\", \"b\": [2.50, null], \"c\": \"t\"}}'::json, '{\"declaration\": false}')"
check '<?xml version="1.0" encoding="UTF-8"?><soap:Envelope xmlns:soap="http://schemas.xmlsoap.org/soap/envelope/"><soap:Body><Get xmlns="urn:x"><Id>04</Id></Get></soap:Body></soap:Envelope>' "select sc_json_to_xml('{\"Get\": {\"Id\": \"04\"}}'::jsonb, '{\"soap\": true, \"namespace\": \"urn:x\"}')"
check '~sc_json_to_xml: sc::web: the JSON needs one key' "select sc_json_to_xml('{\"a\": 1, \"b\": 2}'::json)"
check 't' "select sc_json_to_xml('{\"a\": 1, \"b\": 2}'::json, '{\"on_error\": \"null\"}') is null"
check '{"a": {"b": ["1", "2"]}}' "select sc_xml_to_jsonb(sc_json_to_xml(sc_xml_to_json('<a><b>1</b><b>2</b></a>')))"
# 1.25 / extension 1.21: one value, a key survey, JSON as xml, the extra options
doc='<r><Result><Vin> AB1 </Vin><V n="7"/><Blank/><Flag>Y</Flag><Amount>R 1 500,00</Amount></Result></r>'
check 'AB1' "select sc_xml_value('$doc'::xml, 'Result/Vin', '{\"trim\": true}')"
check '7' "select sc_xml_value('$doc'::text, 'V/@n')"
check 't' "select sc_xml_value('$doc', 'Blank') is null and sc_xml_value('$doc', 'Missing') is null"
check 'AB1' "select sc_xml_value('$doc', 'result/vin', '{\"nocase\": true, \"trim\": true}')"
check '~sc_xml_value: sc::web: ' "select sc_xml_value('<a><b></a>', 'c')"
check 't' "select sc_xml_value('<a><b></a>', 'c', '{\"on_error\": \"null\"}') is null"
check '~on_error must be "error" or "null"' "select sc_xml_value('<a/>', 'a', '{\"on_error\": \"message\"}')"
check '/r|object|1
/r/Result|object|1
/r/Result/Vin|string|1
/r/Result/V|object|1
/r/Result/V/@n|string|1
/r/Result/Blank|null|1
/r/Result/Flag|string|1
/r/Result/Amount|string|1' "select path, type, count from sc_xml_keys('$doc'::xml)"
check '/r|object|1
/r/i|array|1
/r/i/a|string|2
/r/i/a|null|1' "select path, type, count from sc_xml_keys('<r><i><a>1</a></i><i><a>2</a></i><i><a></a></i></r>')"
check '{"r":{"Result":{"Flag":true,"Amount":1500.00}}}' "select sc_xml_to_json('$doc', '{\"keep_keys\": [\"Flag\", \"Amount\"], \"boolean_values\": {\"Y\": true, \"N\": false}, \"number_format\": \"za\", \"number_keys\": \"Amount\"}')"
check '{"r":{"b":"1","aa":"2"}}' "select sc_xml_to_json('<r><aa>2</aa><b>1</b></r>', '{\"sort_keys\": true}')"
check '~{"error":"' "select sc_xml_to_json('<a><b></a>', '{\"on_error\": \"message\"}')"
check '~{"error": "' "select r from sc_xml_rows('<r><i>1</i><b></r>', 'i', '{\"on_error\": \"message\"}') r"
check '~number_format must be "za" or "en"' "select sc_xml_to_jsonb('<a/>', '{\"number_format\": \"us\"}')"
check '~boolean_values must be an object' "select sc_xml_to_jsonb('<a/>', '{\"boolean_values\": [\"Y\"]}')"
check '1' "select (xpath('/a/b/text()', sc_json_as_xml('{\"a\": {\"b\": 1}}'::jsonb)))[1]::text"
check 'xml' "select pg_typeof(sc_json_as_xml('{\"a\": 1}'::json))"
check '~unknown option soap' "select sc_php_unserialize('N;', '{\"soap\": true}')"
check '~unknown option colour' "select sc_xml_to_jsonb('<a/>', '{\"colour\": 1}')"
check '~types must be true, false or a list of keys' "select sc_xml_to_jsonb('<a/>', '{\"types\": 1}')"
check '~on_error must be' "select sc_xml_to_jsonb('<a><b></a>', '{\"on_error\": \"skip\"}')"
check '~unknown option root' "select sc_php_unserialize('N;', '{\"root\": \"x\"}')"
check '{"k": [1, 2.5, true, null, "x"]}' "select sc_php_unserialize('a:1:{s:1:\"k\";a:5:{i:0;i:1;i:1;d:2.5;i:2;b:1;i:3;N;i:4;s:1:\"x\";}}')"
check '~ERROR:  sc_php_unserialize: sc::web: not PHP serialize() text' "select sc_php_unserialize('x')"
check 't' "select sc_php_unserialize('x', '{\"on_error\": \"null\"}') is null"
# base64(gzcompress('a:1:{s:6:"Result";a:1:{s:8:"response";s:8:"<a>1</a>";}}')), as PHP writes it
check '"1"' "select sc_xml_to_jsonb(sc_php_unserialize_gz('eJxLtDK0qi62MrNSCkotLs0pUbJOhIhYWCkVpRYX5OcVpypZg7k2iXaGNvqJdkrWtbUA3eIQ2Q==') -> 'Result' ->> 'response', '{\"root\": \"a\"}')"
check '~not gzcompress' "select sc_php_unserialize_gz('aGVsbG8=')"

# --- One value gzipped and gunzipped (1.22) ---
check '\x1f8b08' "select substr(sc_gzip('x'::bytea), 1, 3)"
check 't' "select sc_gunzip(sc_gzip('\x00ff10e9'::bytea)) = '\x00ff10e9'::bytea"
check 'café ✓' "select sc_gunzip_text(sc_gzip('café ✓'))"
check '\x' "select sc_gunzip(sc_gzip(''::bytea))"
check 'hello' "select sc_gunzip_text('\x1f8b0800000000000003cb48cdc9c9070086a6103605000000')"
check 'hello' "select sc_gunzip_text('\x789ccb48cdc9c90700062c0215')"
check 'abcd' "select sc_gunzip_text(sc_gzip('ab') || sc_gzip('cd'))"
check '10000000' "select length(sc_gunzip(sc_gzip(repeat('x', 10000000))))"
check 't' "select length(sc_gzip(repeat('abc', 1000), 9)) < length(sc_gzip(repeat('abc', 1000), 1)) and length(sc_gzip(repeat('abc', 1000), 0)) > 3000"
check 't' "select sc_gzip(null::bytea) is null and sc_gzip(null::text) is null and sc_gunzip(null) is null and sc_gunzip_text(null) is null and sc_gzip('x', null) is null"
check '100000' "select length(sc_gunzip(sc_gzip(repeat('x', 100000)), 100000))"
check '~ERROR:  sc_gunzip: the data decompresses to more than max_size (99999 bytes)' "select sc_gunzip(sc_gzip(repeat('x', 100000)), 99999)"
check '~ERROR:  sc_gunzip: not gzip or zlib data' "select sc_gunzip('\x0102')"
check '~ERROR:  sc_gunzip: not gzip or zlib data' "select sc_gunzip('')"
check '~ERROR:  sc_gunzip: corrupt gzip data (it ends early)' "select sc_gunzip(substr(sc_gzip(repeat('x', 1000)), 1, 15))"
check '~ERROR:  sc_gunzip: corrupt gzip data' "select sc_gunzip(overlay(sc_gzip('hello hello hello') placing '\xffff' from 12 for 2))"
check '~ERROR:  sc_gunzip: corrupt gzip data (data after the end of the stream)' "select sc_gunzip(sc_gzip('ab') || '\x00'::bytea)"
check '~ERROR:  sc_gunzip_text: corrupt zlib data' "select sc_gunzip_text('\x789ccb48cdc9c907')"
check '~ERROR:  invalid byte sequence for encoding "UTF8"' "select sc_gunzip_text(sc_gzip('\xff'::bytea))"
check '~ERROR:  invalid byte sequence for encoding "UTF8": 0x00' "select sc_gunzip_text(sc_gzip('\x00'::bytea))"
check '~ERROR:  sc_gzip: level must be -1' "select sc_gzip('x', 10)"
check '~ERROR:  sc_gunzip: max_size can' "select sc_gunzip(sc_gzip('x'), -1)"
check '~NOTICE:  22P03' "do \$\$ begin perform sc_gunzip('\x0102'); exception when others then raise notice '%', sqlstate; end \$\$" 
if command -v xxd >/dev/null && command -v gunzip >/dev/null; then
    actual=$(psql_run -c "select encode(sc_gzip('gunzip reads this'), 'hex')" | xxd -r -p | gunzip)
    if [ "$actual" == "gunzip reads this" ]; then echo "ok: gunzip reads sc_gzip"; else echo "FAILED: gunzip read: $actual"; failures=$((failures + 1)); fi
fi

# --- Redis ---
# session <sql on stdin>: runs it in one session (so it shares the cached Redis clients), with
# psql variables from the remaining arguments, and prints everything it printed.
session() {
    psql_run "$@" 2>&1 || true
}
# expect <description> <expected> <actual>; expected may start with "~" to mean "contains".
expect() {
    local description=$1 expected=$2 actual=$3
    if [[ $expected == "~"* && $actual == *"${expected:1}"* ]] || [ "$actual" == "$expected" ]; then
        echo "ok: $description"
    else
        echo "FAILED: $description"
        echo "  expected: $expected"
        echo "  actual:   $actual"
        failures=$((failures + 1))
    fi
}

check "~needs the servers option" "create server bad foreign data wrapper sc_redis"
check "~invalid option \"server\"" "create server bad foreign data wrapper sc_redis options (server 'x')"
check "~invalid servers option" "create server bad foreign data wrapper sc_redis options (servers 'redis1:nope')"
check "~on_error must be" "create server bad foreign data wrapper sc_redis options (servers 'x', on_error 'maybe')"
check "~timeout_ms must be" "create server bad foreign data wrapper sc_redis options (servers 'x', timeout_ms '0')"
check "~only valid option is password" "create server ok foreign data wrapper sc_redis options (servers 'x'); create user mapping for public server ok options (username 'u')"
check "~server \"missing\" does not exist" "select sc_redis_get('missing', 'key')"
check "~is not a sc_redis server" "create foreign data wrapper other; create server elsewhere foreign data wrapper other; select sc_redis_get('elsewhere', 'key')"

# 10.255.255.1 isn't routed: connects time out. In warning mode the first call warns and returns
# false; later calls in the session skip it without waiting, until retry_interval_ms passes.
psql_run -c "create server nowhere foreign data wrapper sc_redis options (servers '10.255.255.1:6379', connect_timeout_ms '200', retry_interval_ms '60000')"
output=$(session <<'SQL'
select sc_redis_set('nowhere', 'a', '1');
select clock_timestamp() as skipped_from \gset
select sc_redis_set('nowhere', 'b', '2');
select sc_redis_get('nowhere', 'a') is null;
select clock_timestamp() - :'skipped_from'::timestamptz < interval '50 ms';
SQL
)
expect "unreachable server warns once" "1" "$(grep -c 'is unavailable, skipping it for 60000 ms' <<<"$output")"
expect "unreachable server: false, false, NULL, then skipped quickly" "f f t t" "$(grep -vE 'WARNING' <<<"$output" | tr '\n' ' ' | sed 's/ $//')"
check "~ERROR:  Redis server \"strict\" is unavailable" "create server strict foreign data wrapper sc_redis options (servers '10.255.255.1:6379', connect_timeout_ms '200', on_error 'error'); select sc_redis_get('strict', 'a')"
check "~fields must not contain NULL" "select sc_redis_hmget('nowhere', 'key', array['a', null])"
check "~permission denied for foreign server nowhere" "create role sc_pglib_tester; set role sc_pglib_tester; select sc_redis_get('nowhere', 'a')"

# Excel workbooks: written by the server into the work directory.
sheet_xml() { unzip -p "$1" "xl/worksheets/sheet$2.xml"; }
check "3" "select sc_xlsx('$work/one.xlsx', 'select n, n * 1.5 as half, n % 2 = 0 as even, date ''2026-10-30'' + n as day, ''row '' || n as label, null::text as nothing from generate_series(1, 3) n')"
check "644" "select '$(stat -f %Lp "$work/one.xlsx" 2>/dev/null || stat -c %a "$work/one.xlsx" 2>/dev/null)'"
if sheet_xml "$work/one.xlsx" 1 | grep -q '>label</t></is>' && sheet_xml "$work/one.xlsx" 1 | grep -q '<c r="D2" s="2"><v>46326</v>' &&
   sheet_xml "$work/one.xlsx" 1 | grep -q '>row 3</t></is>' && sheet_xml "$work/one.xlsx" 1 | grep -q 'ySplit="1"'; then
    echo "ok: one.xlsx holds the header, a date as 46326 (2026-10-31), the text and the frozen header"
else
    echo "FAILED: one.xlsx's sheet"; sheet_xml "$work/one.xlsx" 1 | head -c 2000; echo; failures=$((failures + 1))
fi
check "2" "select sc_xlsx('$work/named.xlsx', 'select 1 union all select 2', 'Numbers')"
unzip -p "$work/named.xlsx" xl/workbook.xml | grep -q 'name="Numbers"' && echo "ok: the sheet is named Numbers" || { echo "FAILED: named.xlsx's sheet name"; failures=$((failures + 1)); }
check "5" "select sc_xlsx('$work/two.xlsx', '{\"Zeta\": \"select 1\", \"Alpha\": \"select g from generate_series(1, 4) g\"}'::json)"
unzip -p "$work/two.xlsx" xl/workbook.xml | grep -o 'sheet name="[A-Za-z]*"' | tr '\n' ' ' | grep -q 'Zeta.*Alpha' && echo "ok: json keeps the sheets' order" || { echo "FAILED: two.xlsx's order"; failures=$((failures + 1)); }
check "5" "select sc_xlsx('$work/three.xlsx', '{\"Zeta\": \"select 1\", \"Alpha\": \"select g from generate_series(1, 4) g\"}'::jsonb)"
check "0" "select sc_xlsx('$work/empty.xlsx', 'select 1 as one where false')"
check "~the path must be absolute" "select sc_xlsx('relative.xlsx', 'select 1')"
check "~isn't a SELECT" "select sc_xlsx('$work/x.xlsx', 'create temp table sc_pglib_t (a int)')"
check "~sheet" "select sc_xlsx('$work/x.xlsx', 'select 1', 'bad/name')"
check "~its query isn't text" "select sc_xlsx('$work/x.xlsx', '{\"A\": 1}'::jsonb)"
check "~relation \"no_such_table\" does not exist" "select sc_xlsx('$work/x.xlsx', 'select * from no_such_table')"
# Read back: each sheet its rows, a date as ISO text, an empty cell null, the sheets in order.
check '{"Sheet1":[["n","half","even","day","label","nothing"],[1,1.5,false,"2026-10-31","row 1"],[2,3,true,"2026-11-01","row 2"],[3,4.5,false,"2026-11-02","row 3"]]}' "select sc_read_xlsx('$work/one.xlsx')"
check 'Zeta,Alpha' "select string_agg(k, ',') from json_object_keys(sc_read_xlsx('$work/two.xlsx')) k"
# One sheet's rows as rows: by name (any case) or number, columns by their letters, "row" the row number.
check '4' "select count(*) - 1 from sc_read_xlsx('$work/two.xlsx', 'alpha') as x(a text)"
check 'g,1,2,3,4' "select string_agg(a, ',') from sc_read_xlsx('$work/two.xlsx', 2) as x(a text)"
check '1:Zeta,2:Alpha' "select string_agg(sheet || ':' || name, ',' order by sheet) from sc_xlsx_sheets('$work/two.xlsx')"
check 'row 1,row 2,row 3' "select string_agg(e, ',') from sc_read_xlsx('$work/one.xlsx', 1) as x(\"row\" int, e text) where \"row\" > 1"
check '6|9.0|1|2026-11-02' "select sum(a), sum(b), count(*) filter (where c), max(d) from sc_read_xlsx('$work/one.xlsx', 'Sheet1', 2) as x(a int, b numeric, c boolean, d date)"
check '2|row 1|1' "select \"row\", e, a from sc_read_xlsx('$work/one.xlsx', 1, 2) as x(e text, \"row\" int, a int) where \"row\" = 2"
check '3' "select count(*) from sc_read_xlsx('$work/one.xlsx', 1, 2) as x(a int)"
check "~rows are numbered from 1" "select * from sc_read_xlsx('$work/one.xlsx', 1, 0) as x(a text)"
check '||' "select f, g, aa from sc_read_xlsx('$work/one.xlsx', 1) as x(\"row\" int, f text, g text, aa text) where \"row\" = 2"
check "~cell E2" "select * from sc_read_xlsx('$work/one.xlsx', 1, 2) as x(e int)"
check "~numbered from 1" "select * from sc_read_xlsx('$work/one.xlsx', 0) as x(a text)"
check "~there's no sheet 3 (the workbook has 2)" "select * from sc_read_xlsx('$work/two.xlsx', 3) as x(a text)"
check "~isn't a sheet column" "select * from sc_read_xlsx('$work/one.xlsx', 1) as x(price numeric)"
check "~column definition list is required" "select * from sc_read_xlsx('$work/one.xlsx', 1)"
check "1" "select sc_xlsx('$work/times.xlsx', 'select timestamp ''2026-10-30 14:05:06'' as at, time ''14:05:06'' as t, true as yes, null::int as gap, 7 as seven')"
check '{"Sheet1":[["at","t","yes","gap","seven"],["2026-10-30 14:05:06","14:05:06",true,null,7]]}' "select sc_read_xlsx('$work/times.xlsx')"
check '2026-10-30 14:05:06|14:05:06|t||7' "select * from sc_read_xlsx('$work/times.xlsx', 'Sheet1', 2) as x(a timestamp, b time, c boolean, d int, e int)"
check 'one' "select * from sc_read_xlsx('$work/empty.xlsx', 1) as x(a text)"
check "~there's no sheet \"Nope\"" "select * from sc_read_xlsx('$work/one.xlsx', 'Nope') as x(a text)"
check "~the path must be absolute" "select sc_read_xlsx('one.xlsx')"
check "~sc_read_xlsx: \"$work/missing.xlsx\"" "select sc_read_xlsx('$work/missing.xlsx')"
# A format: panes, an AutoFilter, a font for the sheet, the header's colours, number formats and
# widths by column name, a hidden column, bold bordered cells and a row's height.
check "3" "select sc_xlsx('$work/styled.xlsx', 'select n as id, n * 10.5 as price, ''item '' || n as name, date ''2026-10-30'' + n as day from generate_series(1, 3) n', 'Prices', '{\"freeze_panes\": \"B2\", \"autofilter\": true, \"date_format\": \"dd mmm yyyy\", \"style\": {\"font\": \"Arial\", \"font_size\": 10}, \"header_style\": {\"background\": \"#1f4e79\", \"color\": \"white\"}, \"columns\": {\"price\": \"currency\", \"name\": {\"width\": 30}}, \"format\": {\"A\": {\"hidden\": true}, \"c2:c3\": {\"bold\": true, \"border\": \"thin\"}, \"4\": {\"height\": 20}}}')"
styled=$(sheet_xml "$work/styled.xlsx" 1)
styles=$(unzip -p "$work/styled.xlsx" xl/styles.xml)
if grep -q 'xSplit="1" ySplit="1" topLeftCell="B2"' <<<"$styled" && grep -q '<autoFilter ref="A1:D4"/>' <<<"$styled" &&
   grep -q '<col min="1" max="1" width="8" customWidth="1" hidden="1"/>' <<<"$styled" && grep -q '<col min="3" max="3" width="30" customWidth="1"/>' <<<"$styled" &&
   grep -q '<row r="4" ht="20" customHeight="1">' <<<"$styled" && grep -q '<sz val="10"/><color rgb="FFFFFFFF"/><name val="Arial"/>' <<<"$styles" &&
   grep -q 'formatCode="&quot;R &quot;#,##0.00;-&quot;R &quot;#,##0.00"' <<<"$styles" && grep -q 'formatCode="dd mmm yyyy"' <<<"$styles" &&
   grep -q '<fgColor rgb="FF1F4E79"/>' <<<"$styles" && grep -q '<left style="thin">' <<<"$styles" &&
   unzip -p "$work/styled.xlsx" xl/workbook.xml | grep -q "_xlnm._FilterDatabase\" localSheetId=\"0\" hidden=\"1\">'Prices'!\$A\$1:\$D\$4<"; then
    echo "ok: styled.xlsx has its panes, AutoFilter, widths, hidden column, row height, font, colours, borders and formats"
else
    echo "FAILED: styled.xlsx"; echo "$styled" | head -c 3000; echo; echo "$styles" | head -c 3000; echo; failures=$((failures + 1))
fi
check '{"Prices":[["id","price","name","day"],[1,10.5,"item 1","2026-10-31"],[2,21,"item 2","2026-11-01"],[3,31.5,"item 3","2026-11-02"]]}' "select sc_read_xlsx('$work/styled.xlsx')"
# Several sheets: a format for all of them, a sheet's own keys over it (no header, nothing frozen).
check "2" "select sc_xlsx('$work/tabs.xlsx', '{\"One\": \"select 1 as a\", \"Two\": {\"query\": \"select 2 as b\", \"header\": false, \"freeze_panes\": false, \"format\": {\"A1\": \"0.00\"}}}'::json, '{\"autofilter\": true, \"style\": {\"font\": \"Courier New\"}, \"format\": {\"A\": {\"width\": 12}}}')"
if sheet_xml "$work/tabs.xlsx" 1 | grep -q 'ySplit="1"' && sheet_xml "$work/tabs.xlsx" 1 | grep -q '<autoFilter ref="A1:A2"/>' &&
   ! sheet_xml "$work/tabs.xlsx" 2 | grep -q 'sheetViews' && sheet_xml "$work/tabs.xlsx" 2 | grep -q '<autoFilter ref="A1"/>' &&
   sheet_xml "$work/tabs.xlsx" 2 | grep -q '<col min="1" max="1" width="12" customWidth="1"/>' &&
   unzip -p "$work/tabs.xlsx" xl/styles.xml | grep -q '<xf numFmtId="2" ' && unzip -p "$work/tabs.xlsx" xl/styles.xml | grep -q 'name val="Courier New"'; then
    echo "ok: tabs.xlsx's sheets share the format, the second with its own"
else
    echo "FAILED: tabs.xlsx"; sheet_xml "$work/tabs.xlsx" 2 | head -c 2000; echo; failures=$((failures + 1))
fi
check '{"One":[["a"],[1]],"Two":[[2]]}' "select sc_read_xlsx('$work/tabs.xlsx')"
check "1" "select sc_xlsx('$work/tabsb.xlsx', '{\"One\": {\"query\": \"select 1 as a\", \"columns\": {\"a\": \"percent\"}}}'::jsonb, '{}')"
check "~isn't a sheet's: header, freeze_panes" "select sc_xlsx('$work/x.xlsx', 'select 1', 'S', '{\"colour\": \"red\"}')"
check "~sheet \"S\": format.format.A1: \"colour\" isn't something to change" "select sc_xlsx('$work/x.xlsx', 'select 1', 'S', '{\"format\": {\"A1\": {\"colour\": \"red\"}}}')"
check "~only columns have a width" "select sc_xlsx('$work/x.xlsx', 'select 1', 'S', '{\"format\": {\"A1\": {\"width\": 3}}}')"
check "~\"A1:\" isn't a cell" "select sc_xlsx('$work/x.xlsx', 'select 1', 'S', '{\"format\": {\"A1:\": \"text\"}}')"
check "~isn't a colour" "select sc_xlsx('$work/x.xlsx', 'select 1', 'S', '{\"style\": {\"color\": \"#12\"}}')"
check "~isn't a line" "select sc_xlsx('$work/x.xlsx', 'select 1', 'S', '{\"style\": {\"border\": \"wide\"}}')"
check "~the query has no column \"nope\" (it has one)" "select sc_xlsx('$work/x.xlsx', 'select 1 as one', 'S', '{\"columns\": {\"nope\": \"currency\"}}')"
check "~its object has no \"query\" text" "select sc_xlsx('$work/x.xlsx', '{\"A\": {\"freeze_panes\": \"B2\"}}'::json, '{}')"
check "~sheet \"B\": format.header: true or false" "select sc_xlsx('$work/x.xlsx', '{\"A\": \"select 1\", \"B\": {\"query\": \"select 1\", \"header\": 1}}'::json, '{}')"
# CSV: a query's rows with its columns' names first, read back as rows (no sheet), a delimiter
# given or found.
check "3" "select sc_csv('$work/one.csv', 'select n, n * 1.5 as half, n % 2 = 0 as even, date ''2026-10-30'' + n as day, ''row, '' || n as label, null::text as nothing, ''007'' as code from generate_series(1, 3) n')"
check "644" "select '$(stat -f %Lp "$work/one.csv" 2>/dev/null || stat -c %a "$work/one.csv" 2>/dev/null)'"
if head -2 "$work/one.csv" | tr -d '\r' | tr '\n' '|' | grep -q '^n,half,even,day,label,nothing,code|1,1.5,FALSE,2026-10-31,"row, 1",,007|$'; then
    echo "ok: one.csv holds the header, numbers, TRUE/FALSE, an ISO date, a quoted comma, an empty field and 007"
else
    echo "FAILED: one.csv"; head -3 "$work/one.csv"; failures=$((failures + 1))
fi
check 'row, 1|row, 2|row, 3' "select string_agg(e, '|') from sc_read_csv('$work/one.csv', 2) as x(e text)"
check '6|9.0|1|2026-11-02|007' "select sum(a), sum(b), count(*) filter (where c), max(d), min(g) from sc_read_csv('$work/one.csv', 2) as x(a int, b numeric, c boolean, d date, g text)"
check '2|1' "select \"row\", a from sc_read_csv('$work/one.csv', 2) as x(\"row\" int, a int) where \"row\" = 2"
check '4' "select count(*) from sc_read_csv('$work/one.csv') as x(a text)"
check "2" "select sc_csv('$work/semi.csv', 'select 1.5 as price union all select 2.25', ';')"
check '3.75' "select sum(a) from sc_read_csv('$work/semi.csv', 2) as x(a numeric)"
printf 'name;price\r\nBread;12,50\r\nMilk;20,00\r\n' > "$work/european.csv"
check 'Bread=12,50|Milk=20,00' "select string_agg(a || '=' || b, '|') from sc_read_csv('$work/european.csv', 2) as x(a text, b text)"
check 'Bread;12' "select a from sc_read_csv('$work/european.csv', 2, ',') as x(a text) limit 1"
check "~cell D2" "select * from sc_read_csv('$work/one.csv', 2) as x(d int)"
check "~rows are numbered from 1" "select * from sc_read_csv('$work/one.csv', 0) as x(a text)"
check "~the delimiter is one character" "select * from sc_read_csv('$work/one.csv', 1, ';;') as x(a text)"
check "~the delimiter is one character" "select sc_csv('$work/x.csv', 'select 1', '')"
check "~the path must be absolute" "select sc_csv('relative.csv', 'select 1')"
check "~sc_csv: its query returns no rows" "select sc_csv('$work/x.csv', 'create temp table sc_pglib_c (a int)')"
check "~sc_read_csv: \"$work/missing.csv\"" "select * from sc_read_csv('$work/missing.csv') as x(a text)"
# CSV in a ZIP archive: one entry (the archive's name with .csv, or as given), read back the same
check "3" "select sc_csvzip('$work/one.zip', 'select n, n * 1000000 as big, ''row, '' || n as label from generate_series(1, 3) n')"
unzip -l "$work/one.zip" | grep -q ' one.csv$' && echo "ok: one.zip holds one.csv" || { echo "FAILED: one.zip's entry"; failures=$((failures + 1)); }
check '6|6000000|row, 1' "select sum(a), sum(b), min(c) from sc_read_csvzip('$work/one.zip', 'one.csv', 2) as x(a int, b bigint, c text)"
check "2" "select sc_csvzip('$work/two.zip', 'select 1.5 as price union all select 2.25', 'prices.csv', ';')"
check '3.75' "select sum(a) from sc_read_csvzip('$work/two.zip', 'prices.csv', 2) as x(a numeric)"
check '3.75' "select sum(a) from sc_read_csvzip('$work/two.zip', 'prices.csv', 2, ';') as x(a numeric)"
check "~there's no \"nope.csv\" in it (it has prices.csv)" "select * from sc_read_csvzip('$work/two.zip', 'nope.csv') as x(a text)"
check "~sc_read_csvzip: \"$work/one.csv\"" "select * from sc_read_csvzip('$work/one.csv', 'one.csv') as x(a text)"
check "~the path must be absolute" "select sc_csvzip('relative.zip', 'select 1')"
check "~rows are numbered from 1" "select * from sc_read_csvzip('$work/one.zip', 'one.csv', 0) as x(a text)"
# Several files: a CSV per query, json keeping their order, jsonb sorting; an untyped string is a query
check "7" "select sc_csvzip('$work/many.zip', '{\"zeta.csv\": \"select 1 as one\", \"data/alpha.csv\": \"select g from generate_series(1, 4) g\", \"b.csv\": \"select 1 union all select 2\"}'::json)"
unzip -Z1 "$work/many.zip" | tr '\n' ' ' | grep -q '^zeta.csv data/alpha.csv b.csv $' && echo "ok: json keeps the files' order" || { echo "FAILED: many.zip's entries: $(unzip -Z1 "$work/many.zip" | tr '\n' ' ')"; failures=$((failures + 1)); }
check '10' "select sum(a) from sc_read_csvzip('$work/many.zip', 'data/alpha.csv', 2) as x(a int)"
check "2" "select sc_csvzip('$work/sorted.zip', '{\"zeta.csv\": \"select 1\", \"b.csv\": \"select 2\"}'::jsonb, ';')"
unzip -Z1 "$work/sorted.zip" | tr '\n' ' ' | grep -q '^b.csv zeta.csv $' && echo "ok: jsonb sorts the files" || { echo "FAILED: sorted.zip's entries"; failures=$((failures + 1)); }
check "1" "select sc_csvzip('$work/text.zip', 'select 1')"
check "~a relative path" "select sc_csvzip('$work/x.zip', '{\"/etc/x.csv\": \"select 1\"}'::json)"
check "~has an empty" "select sc_csvzip('$work/x.zip', '{\"a/../x.csv\": \"select 1\"}'::json)"
check "~its query isn't text" "select sc_csvzip('$work/x.zip', '{\"a.csv\": 1}'::jsonb)"
check "~a JSON object of names" "select sc_csvzip('$work/x.zip', '[]'::json)"
check "~sc_csvzip: file \"bad.csv\": its query returns no rows" "select sc_csvzip('$work/x.zip', '{\"bad.csv\": \"create temp table sc_pglib_z (a int)\"}'::json)"
check "~relation \"no_such_table\" does not exist" "select sc_csvzip('$work/x.zip', '{\"a.csv\": \"select * from no_such_table\"}'::json)"
# CSV gzipped when the path ends in .gz, and read back uncompressed whatever its name
check "2" "select sc_csv('$work/dump.csv.gz', 'select 1 as a, ''x'' as b union all select 2, ''y''')"
if gzip -t "$work/dump.csv.gz" 2>/dev/null && [ "$(gzip -dc "$work/dump.csv.gz" | head -1 | tr -d '\r')" = "a,b" ]; then echo "ok: dump.csv.gz is gzip"; else echo "FAILED: dump.csv.gz isn't gzip"; failures=$((failures + 1)); fi
check "2|y" "select a || '|' || b from sc_read_csv('$work/dump.csv.gz', 2) as x(a text, b text) where a = '2'"
# sc_csvgz gzips whatever the name; sc_read_csvgz reads only gzip
check "2" "select sc_csvgz('$work/gl.csv', 'select 1.5 as a, ''x;y'' as b union all select 2.25, ''z''', ';')"
if gzip -t "$work/gl.csv" 2>/dev/null && [ "$(gzip -dc "$work/gl.csv" | head -1 | tr -d '\r')" = "a;b" ]; then echo "ok: gl.csv is gzip"; else echo "FAILED: gl.csv isn't gzip"; failures=$((failures + 1)); fi
check "3.75|x;y" "select sum(a) || '|' || min(b) from sc_read_csvgz('$work/gl.csv', 2) as x(a numeric, b text)"
check "3.75" "select sum(a) from sc_read_csvgz('$work/gl.csv', 2, ';') as x(a numeric)"
check "2" "select a from sc_read_csvgz('$work/dump.csv.gz', from_row => 3) as x(a text)"
check "~sc_read_csvgz: \"$work/one.csv\": it isn't gzipped" "select * from sc_read_csvgz('$work/one.csv') as x(a text)"
check "~sc_read_csvgz: \"$work/one.zip\": it isn't gzipped" "select * from sc_read_csvgz('$work/one.zip') as x(a text)"
check "~rows are numbered from 1" "select * from sc_read_csvgz('$work/gl.csv', 0) as x(a text)"
check "~the delimiter is one character" "select sc_csvgz('$work/x.csv.gz', 'select 1', '')"
check "~the path must be absolute" "select sc_csvgz('relative.csv.gz', 'select 1')"
# An encoding converted to the database's: Привет in windows-1251
printf 'word\n\317\360\350\342\345\362\n' > "$work/cyrillic.csv"
check "Привет" "select a from sc_read_csv('$work/cyrillic.csv', 2, ',', 'windows-1251') as x(a text)"
check "Привет" "select a from sc_read_csv('$work/cyrillic.csv', 2, ',', 'WIN1251') as x(a text)"
check "~invalid byte sequence for encoding \"UTF8\"" "select a from sc_read_csv('$work/cyrillic.csv', 2) as x(a text)"
check "~isn't an encoding PostgreSQL knows" "select a from sc_read_csv('$work/cyrillic.csv', 2, ',', 'klingon') as x(a text)"
# Added to an archive: the others kept, one of the same name replaced
check "1" "select sc_csvzip('$work/added.zip', 'select 1 as one', 'a.csv')"
check "1" "select sc_csvzip('$work/added.zip', 'select 2 as two', 'b.csv', ',', true)"
check "1" "select sc_csvzip('$work/added.zip', 'select 3 as three', 'a.csv', ',', true)"
check "3|2" "select (select a from sc_read_csvzip('$work/added.zip', 'a.csv', 2) as x(a text)) || '|' || (select a from sc_read_csvzip('$work/added.zip', 'b.csv', 2) as x(a text))"
check "1" "select sc_csvzip('$work/added.zip', 'select 4 as four', 'c.csv')"
check "~there's no \"a.csv\" in it (it has c.csv)" "select * from sc_read_csvzip('$work/added.zip', 'a.csv') as x(a text)"
# sc_move and sc_list_files: only under /var/www/data/output (their moving and listing is tested by test-folders)
check "~isn't /var/www/data/output or a folder in it" "select sc_move('$work/one.xlsx', '/var/www/data/output/x')"
check "~isn't /var/www/data/output or a folder in it" "select sc_move('/var/www/data/output/x', '$work/x')"
check "~\"..\" part" "select * from sc_list_files('/var/www/data/output/../x')"
# sc_remove_log: a finished log in log_directory; never a path
mkdir -p "$work/data/log" && echo old > "$work/data/log/old.csv"
check "t" "select sc_remove_log('old.csv')"
check "f" "select sc_remove_log('old.csv')"
[ ! -e "$work/data/log/old.csv" ] && echo "ok: old.csv is gone" || { echo "FAILED: old.csv is still there"; failures=$((failures + 1)); }
check "~isn't a file name in the log folder" "select sc_remove_log('../postgresql.conf')"
check "~isn't a file name in the log folder" "select sc_remove_log('..')"
# An entry by pattern, or '' for the only .csv one
check "3" "select sc_csvzip('$work/efile.zip', '{\"data/CodesAndDescriptionsFull20261030.csv\": \"select ''codes'' as a\", \"OptionName20261030.csv\": \"select ''options'' as a\", \"readme.txt\": \"select ''text'' as a\"}'::json)"
check "codes" "select a from sc_read_csvzip('$work/efile.zip', 'CodesAndDescriptionsFull*.csv', 2) as x(a text)"
check "options" "select a from sc_read_csvzip('$work/efile.zip', 'Option?ame*', 2) as x(a text)"
check "~more than one entry is \"*.csv\" (it has data/CodesAndDescriptionsFull20261030.csv, OptionName20261030.csv, readme.txt)" "select * from sc_read_csvzip('$work/efile.zip', '*.csv') as x(a text)"
check "~there's no \"Nope*\" in it" "select * from sc_read_csvzip('$work/efile.zip', 'Nope*') as x(a text)"
check "~more than one entry is a .csv entry" "select * from sc_read_csvzip('$work/efile.zip', '') as x(a text)"
check "2" "select sc_csvzip('$work/fuel.zip', '{\"cards.CSV\": \"select 1 as one\", \"notes.txt\": \"select 2 as two\"}'::json)"
check "1" "select a from sc_read_csvzip('$work/fuel.zip', from_row => 2) as x(a text)"
check "1" "select a from sc_read_csvzip('$work/fuel.zip', '', 2) as x(a text)"
check "" "create role sc_pglib_writer"
# sc_mkdir: only under /var/www/data/output (its making is tested by test-folders), revoked from PUBLIC
check "~isn't /var/www/data/output or a folder in it" "select sc_mkdir('$work/x')"
check "~\"..\" part" "select sc_mkdir('/var/www/data/output/a/../../x')"
check "~isn't an absolute path" "select sc_mkdir('output/x')"
check "f" "select has_function_privilege('sc_pglib_writer', 'sc_mkdir(text)', 'execute')"
check "false|false|false" "select has_function_privilege('sc_pglib_writer', 'sc_move(text, text)', 'execute') || '|' || has_function_privilege('sc_pglib_writer', 'sc_list_files(text, interval, integer)', 'execute') || '|' || has_function_privilege('sc_pglib_writer', 'sc_remove_log(text)', 'execute')"
check "~permission denied to read a file" "set role sc_pglib_writer; select sc_read_xlsx('$work/one.xlsx')"
check "~permission denied to read a file" "set role sc_pglib_writer; select * from sc_read_xlsx('$work/one.xlsx', 1) as x(a text)"
check "~permission denied to read a file" "set role sc_pglib_writer; select * from sc_xlsx_sheets('$work/one.xlsx')"
check "~permission denied to write a file" "set role sc_pglib_writer; select sc_xlsx('$work/x.xlsx', 'select 1')"
check "~permission denied to read a file" "set role sc_pglib_writer; select * from sc_read_csv('$work/one.csv') as x(a text)"
check "~permission denied to write a file" "set role sc_pglib_writer; select sc_csv('$work/x.csv', 'select 1')"
check "~permission denied to read a file" "set role sc_pglib_writer; select * from sc_read_csvzip('$work/one.zip', 'one.csv') as x(a text)"
check "~permission denied to write a file" "set role sc_pglib_writer; select sc_csvzip('$work/x.zip', 'select 1')"
check "~permission denied to read a file" "set role sc_pglib_writer; select * from sc_read_csvgz('$work/gl.csv') as x(a text)"
check "~permission denied to write a file" "set role sc_pglib_writer; select sc_csvgz('$work/x.csv.gz', 'select 1')"
check "f" "select '$( [ -e "$work/x.xlsx" ] && echo t || echo f)'"
check "~others only in /var/www/data/output" "set role sc_pglib_writer; select sc_csv('$work/x.csv', 'select 1')"
check "~\"..\" part" "set role sc_pglib_writer; select sc_csv('/var/www/data/output/../x.csv', 'select 1')"
# In the output folder a role without the privileges gets past the permission check (the folder isn't
# there in this test, so writing or reading the file itself is what fails)
check "~sc_csv: \"/var/www/data/output/sc-pglib-test-none/x.csv\"" "set role sc_pglib_writer; select sc_csv('/var/www/data/output/sc-pglib-test-none/x.csv', 'select 1')"
check "~sc_read_csv: \"/var/www/data/output/sc-pglib-test-none/x.csv\"" "set role sc_pglib_writer; select * from sc_read_csv('/var/www/data/output/sc-pglib-test-none/x.csv') as x(a text)"
# The efile folders on each tier: reading gets past the permission check, writing doesn't
check "~sc_read_csv: \"/var/www/data/efile/sc-pglib-test-none/x.csv\"" "set role sc_pglib_writer; select * from sc_read_csv('/var/www/data/efile/sc-pglib-test-none/x.csv') as x(a text)"
check "~sc_read_csvzip: \"/var/www/olddata/efile/sc-pglib-test-none/x.zip\"" "set role sc_pglib_writer; select * from sc_read_csvzip('/var/www/olddata/efile/sc-pglib-test-none/x.zip') as x(a text)"
check "~(and to read, the efile folders)" "set role sc_pglib_writer; select * from sc_read_csv('/var/www/data/config.ini') as x(a text)"
check "~permission denied to write a file" "set role sc_pglib_writer; select sc_csv('/var/www/data/efile/sc-pglib-test-none/x.csv', 'select 1')"
check "~permission denied to read a file" "set role sc_pglib_writer; select * from sc_read_csv('/var/www/data/efile/../config.ini') as x(a text)"

if [ -n "${SC_REDIS_DEMO_SERVER:-}" ]; then
    prefix="sc-tmp:sc-pglib-test:$$"
    psql_run -v servers="$SC_REDIS_DEMO_SERVER" <<'SQL'
create server cache foreign data wrapper sc_redis options (servers :'servers');
SQL
    output=$(session -v prefix="$prefix" <<'SQL'
select sc_redis_set('cache', :'prefix' || ':string', 'Hello World!');
select sc_redis_get('cache', :'prefix' || ':string');
select sc_redis_get('cache', :'prefix' || ':missing') is null;
select sc_redis_hset('cache', :'prefix' || ':hash', 'name', 'simply-cpp');
select sc_redis_hget('cache', :'prefix' || ':hash', 'name');
select sc_redis_hget('cache', :'prefix' || ':hash', 'missing') is null;
select sc_redis_del('cache', :'prefix' || ':string');
select sc_redis_get('cache', :'prefix' || ':string') is null;
SQL
    )
    expect "Redis set/get/hset/hget/del" "t Hello World! t t simply-cpp t 1 t" "$(tr '\n' ' ' <<<"$output" | sed 's/ $//')"
    output=$(session -v prefix="$prefix" <<'SQL'
select sc_redis_hset('cache', :'prefix' || ':hash', 'name', 'simply-cpp');
select sc_redis_hset('cache', :'prefix' || ':hash', 'kind', 'demo');
select sc_redis_hset('cache', :'prefix' || ':hash', 'odd', E'say "hi"\nnext');
select sc_redis_hmget('cache', :'prefix' || ':hash', array['name', 'missing']);
select sc_redis_hgetall('cache', :'prefix' || ':hash');
select sc_redis_hgetall('cache', :'prefix' || ':hash') ->> 'odd' = E'say "hi"\nnext';
select sc_redis_hgetall('cache', :'prefix' || ':no-such-hash');
select sc_redis_hmget('cache', :'prefix' || ':hash', array[]::text[]);
SQL
    )
    expect "Redis hmget/hgetall as jsonb" \
        't t t {"name": "simply-cpp", "missing": null} {"odd": "say \"hi\"\nnext", "kind": "demo", "name": "simply-cpp"} t {} {}' \
        "$(tr '\n' ' ' <<<"$output" | sed 's/ $//')"
    output=$(session -v prefix="$prefix" <<'SQL'
select sc_redis_sadd('cache', :'prefix' || ':set', 'red');
select sc_redis_sadd('cache', :'prefix' || ':set', array['green', 'blue', 'red']);
select sc_redis_sadd('cache', :'prefix' || ':set', array[]::text[]);
select sc_redis_scard('cache', :'prefix' || ':set');
select sc_redis_smembers('cache', :'prefix' || ':set');
select sc_redis_sismember('cache', :'prefix' || ':set', 'green');
select sc_redis_sismember('cache', :'prefix' || ':set', 'purple');
select 'red' = any(sc_redis_smembers('cache', :'prefix' || ':set'));
select sc_redis_srem('cache', :'prefix' || ':set', array['green', 'purple']);
select sc_redis_srem('cache', :'prefix' || ':set', 'blue');
select sc_redis_smembers('cache', :'prefix' || ':set');
select sc_redis_scard('cache', :'prefix' || ':no-such-set');
select sc_redis_smembers('cache', :'prefix' || ':no-such-set');
select sc_redis_sismember('cache', :'prefix' || ':no-such-set', 'red');
select sc_redis_del('cache', :'prefix' || ':set');
SQL
    )
    expect "Redis sets: sadd/srem (one or several), scard, smembers, sismember" \
        '1 2 0 3 {blue,green,red} t f t 1 1 {red} 0 {} f 1' \
        "$(tr '\n' ' ' <<<"$output" | sed 's/ $//')"
    check "~members must not contain NULL" "select sc_redis_sadd('cache', 'key', array['a', null])"
    expect "a Redis error reply (WRONGTYPE) is a warning" "~WRONGTYPE" \
        "$(session -v prefix="$prefix" <<<"select sc_redis_get('cache', :'prefix' || ':hash');")"

    # The intended use: a trigger keeps Redis up to date. Not transactional: a rolled back
    # insert still reached Redis.
    output=$(session -v prefix="$prefix" <<'SQL'
create table vehicle (id int primary key, name text);
create function vehicle_to_redis() returns trigger language plpgsql as $$
begin
    perform sc_redis_hset('cache', current_setting('test.prefix') || ':vehicle:' || new.id, 'name', new.name);
    return new;
end $$;
create trigger vehicle_to_redis after insert or update on vehicle for each row execute function vehicle_to_redis();
set test.prefix = :'prefix';
insert into vehicle values (1, 'first');
update vehicle set name = 'renamed' where id = 1;
select sc_redis_hget('cache', :'prefix' || ':vehicle:1', 'name');
begin;
insert into vehicle values (2, 'rolled back');
rollback;
select sc_redis_hget('cache', :'prefix' || ':vehicle:2', 'name');
select sc_redis_del('cache', :'prefix' || ':vehicle:1') + sc_redis_del('cache', :'prefix' || ':vehicle:2')
     + sc_redis_del('cache', :'prefix' || ':hash');
SQL
    )
    expect "a trigger updates Redis, even for a rolled back insert" "renamed rolled back 3" \
        "$(tr '\n' ' ' <<<"$output" | sed 's/ $//')"
else
    echo "skipped: live Redis checks (set SC_REDIS_DEMO_SERVER)"
fi

if [ -n "${SC_REDIS_TEST_PASSWORD:-}" ]; then
    # The password-protected server sc-redis's own authenticated test uses.
    psql_run -v password="$SC_REDIS_TEST_PASSWORD" <<'SQL'
create server protected foreign data wrapper sc_redis options (servers 'vms:20006');
create user mapping for public server protected options (password :'password');
create server protected_wrong foreign data wrapper sc_redis options (servers 'vms:20006');
create user mapping for public server protected_wrong options (password 'wrong');
SQL
    prefix="sc-tmp:sc-pglib-test:$$"
    expect "a user mapping's password is used" "t value 1" "$(session -v prefix="$prefix" <<'SQL' | tr '\n' ' ' | sed 's/ $//'
select sc_redis_set('protected', :'prefix' || ':auth', 'value');
select sc_redis_get('protected', :'prefix' || ':auth');
select sc_redis_del('protected', :'prefix' || ':auth');
SQL
)"
    expect "a wrong password makes the server unavailable" "~is unavailable" "$(session <<<"select sc_redis_get('protected_wrong', 'key')")"
else
    echo "skipped: password checks (set SC_REDIS_TEST_PASSWORD)"
fi

# --- Firebase ---
# Without the network: the options are checked, a missing user mapping is named, and a key whose
# token_uri is a closed local port fails at once, as an ERROR, or a WARNING and NULL.
check "~needs the url option" "create server fb_bad foreign data wrapper sc_firebase"
check "~url must start with https://" "create server fb_bad foreign data wrapper sc_firebase options (url 'http://example.com')"
check "~invalid option \"server\"" "create server fb_bad foreign data wrapper sc_firebase options (url 'https://example-app.firebaseio.com', server 'x')"
check "~on_error must be" "create server fb_bad foreign data wrapper sc_firebase options (url 'https://example-app.firebaseio.com', on_error 'maybe')"
check "~timeout_ms must be" "create server fb_bad foreign data wrapper sc_firebase options (url 'https://example-app.firebaseio.com', timeout_ms '5')"
check "" "create server fb foreign data wrapper sc_firebase options (url 'https://example-app.firebaseio.com', root 'devices')"
check "~no user mapping with service_account or credentials_file" "select sc_firebase_get('fb', 'x')"
check "~Valid options are service_account" "create user mapping for current_user server fb options (password 'x')"
check "~not both" "create user mapping for current_user server fb options (service_account '{}', credentials_file '/x')"
check "~is not a sc_firebase server" "create server fb_redis foreign data wrapper sc_redis options (servers 'x'); select sc_firebase_get('fb_redis', 'x')"
if command -v openssl >/dev/null; then
    key=$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 2>/dev/null | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))')
    account='{"type": "service_account", "client_email": "test@example-app.iam.gserviceaccount.com", "token_uri": "https://127.0.0.1:1/token", "private_key": '"$key"'}'
    account_sql=${account//\'/\'\'}
    check "" "create user mapping for current_user server fb options (service_account '$account_sql')"
    check "~Firebase server \"fb\": sc::firebase: access token: no answer" "select sc_firebase_get('fb', '42')"
    check "" "create server fb_quiet foreign data wrapper sc_firebase options (url 'https://example-app.firebaseio.com', on_error 'warning'); create user mapping for current_user server fb_quiet options (service_account '$account_sql')"
    expect "on_error warning: a WARNING and NULL" "~WARNING:  Firebase server \"fb_quiet\"" "$(session <<<"select sc_firebase_get('fb_quiet', '42') is null")"
    check "~WARNING" "select sc_firebase_set('fb_quiet', '42', '{\"online\": 1}')"
    check "~WARNING" "select sc_firebase_move('fb_quiet', 'a', 'b')"
    # Foreign tables: the path fetched narrows for leading keys set with = (EXPLAIN shows it, no request).
    check "" "create foreign table fb_device (account_id text, imei text, lat float8, online int, sat int options (field 'gps/sat'), raw jsonb options (field 'gps')) server fb options (path 'all', keys 'account_id, imei')"
    check "~invalid option \"table\"" "create foreign table fb_x (a text) server fb options (table 'x')"
    check "~invalid option \"column\"" "create foreign table fb_x (a text options (column 'b')) server fb"
    check "~keys names \"nope\", which isn't a column" "create foreign table fb_y (a text) server fb options (keys 'nope'); explain select * from fb_y"
    check "~Firebase path: devices/all" "explain (costs off) select * from fb_device"
    check "~Firebase path: devices/all/{account_id}" "explain (costs off) select * from fb_device where account_id = '42'"
    check "~Firebase path: devices/all/{account_id}/{imei}" "explain (costs off) select lat from fb_device where imei = '3500' and '42' = account_id"
    check "~Firebase path: devices/all" "explain (costs off) select * from fb_device where imei = '3500'"
    expect "a parameter narrows it too" "~Firebase path: devices/all/{account_id}" "$(session <<<"set plan_cache_mode = force_generic_plan; prepare p(text) as select * from fb_device where account_id = \$1; explain (costs off) execute p('42')")"
    check "~Firebase server \"fb\": sc::firebase: access token: no answer" "select * from fb_device where account_id = '42'"
    # Writing: checked before anything is sent; then one update at the statement's end (no answer here).
    check "~has no keys option" "create foreign table fb_nokeys (a text) server fb; update fb_nokeys set a = 'x'"
    check "~key column \"imei\" can't be NULL" "insert into fb_device (account_id, imei, lat) values ('42', null, 1)"
    check "~Firebase keys can't be empty or hold" "insert into fb_device (account_id, imei, lat) values ('42', 'a/b', 1)"
    check "~Firebase path: devices/all/{account_id}" "explain (costs off) update fb_device set online = 0 where account_id = '42'"
    check "~Firebase path: devices/all/{account_id}/{imei}" "explain (costs off) delete from fb_device where account_id = '42' and imei = '1'"
    check "~Firebase server \"fb\": sc::firebase: access token: no answer" "insert into fb_device (account_id, imei, lat, online) values ('42', '350000000000009', -26.5, 1)"
    check "" "create foreign table fb_quiet_device (account_id text, imei text) server fb_quiet options (keys 'account_id,imei')"
    expect "on_error warning: a WARNING and no rows" "~WARNING:  Firebase server \"fb_quiet\"" "$(session <<<"select count(*) from fb_quiet_device")"
    expect "on_error warning: an INSERT warns" "~WARNING:  Firebase server \"fb_quiet\"" "$(session <<<"insert into fb_quiet_device values ('42', '350000000000009')")"
else
    echo "skipped: Firebase key checks (no openssl)"
fi

# An insurer's calculations (sc-fsc): the value at a premium, and the premium back from a value
fsc_flows="array[91, 182, 273, 365, 730], array[30, 30, 30, 30, 1030]::float8[], array[0.075, 0.077, 0.079, 0.08, 0.083]::float8[]"
check '909.443293474' "select round(sc_fsc_emv(0.01, 50, array[365], array[1000.0]::float8[], array[0.08]::float8[])::numeric, 9)"
check '0' "select sc_fsc_emv(0.01, 50, '{}'::int[], '{}'::float8[], '{}'::float8[])"
check '0.012300000' "select round(sc_fsc_solve_risk_prem(sc_fsc_emv(0.0123, 35, $fsc_flows), 35, $fsc_flows)::numeric, 9)"
check '0.050000000' "select round(sc_fsc_solve_risk_prem(sc_fsc_emv(0.05, 0, $fsc_flows), 0, $fsc_flows, 50, 1e-10)::numeric, 9)"
check "~must be the same length, not 2, 1 and 2" "select sc_fsc_emv(0.01, 0, array[1, 2], array[1.0]::float8[], array[0.1, 0.1]::float8[])"
check "~coupon_values[2] is NULL" "select sc_fsc_emv(0.01, 0, array[1, 2], array[1.0, null]::float8[], array[0.1, 0.1]::float8[])"
check "~durations must be a one-dimensional array" "select sc_fsc_emv(0.01, 0, array[[1, 2]], array[1.0]::float8[], array[0.1]::float8[])"
check "~after 1 iterations" "select sc_fsc_solve_risk_prem(500, 0, array[365], array[1000.0]::float8[], array[0.08]::float8[], 1)"
check "~sc_fsc_solve_risk_prem: " "select sc_fsc_solve_risk_prem(-10, 0, array[365], array[1000.0]::float8[], array[0.08]::float8[])"
check "~the tolerance must be a number more than 0" "select sc_fsc_solve_risk_prem(900, 0, array[365], array[1000.0]::float8[], array[0.08]::float8[], 10, 0)"
check "" "select sc_fsc_emv(null, 0, array[365], array[1000.0]::float8[], array[0.08]::float8[])"

# sc_oneweb: 1web called by name, against a stand-in (tests/oneweb_server.py, HTTPS with its own
# certificate as the ca_file) that checks each signature.
if command -v openssl >/dev/null && command -v python3 >/dev/null; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -pkeyopt ec_param_enc:named_curve -nodes -days 1 \
        -subj /CN=sc-pglib-oneweb -addext basicConstraints=critical,CA:TRUE -addext subjectAltName=IP:127.0.0.1 \
        -keyout "$work/oneweb.crt.key" -out "$work/oneweb.crt" >/dev/null 2>&1
    printf '0123456789abcdef0123456789abcdef\n' >"$work/oneweb.key"
    mkfifo "$work/oneweb.port"
    python3 "$(dirname "$0")/oneweb_server.py" "$work/oneweb.crt" "$work/oneweb.crt.key" "$work/oneweb.key" >"$work/oneweb.port" 2>"$work/oneweb_server.log" &
    oneweb_server=$!
    read -r _ oneweb_port <"$work/oneweb.port"
    trap 'kill $oneweb_server 2>/dev/null || true; cleanup' EXIT
    base="https://127.0.0.1:$oneweb_port"
    ini="$work/oneweb.ini"
    psql_run -c "alter role postgres set sc_pglib.oneweb_config = '$ini'"

    check "~sc_oneweb is not set up for database \"postgres\": there's no $ini" "select sc_oneweb('ping')"
    printf '[database other]\nurl = %s/main/\nkey_file = %s\n' "$base" "$work/oneweb.key" >"$ini"
    check "~not set up for database \"postgres\": no [database postgres] or [default] section" "select sc_oneweb('ping')"
    printf '[default]\nurl = http://127.0.0.1:%s/main/\nkey_file = %s\n' "$oneweb_port" "$work/oneweb.key" >"$ini"
    check "~url must be https://" "select sc_oneweb('ping')"
    cat >"$ini" <<INI
; the stand-in's main site for every database
[default]
url = $base/main/
key_file = $work/oneweb.key
ca_file = $work/oneweb.crt
timeout_ms = 3000
max_response_bytes = 1000
INI
    check "main" "select sc_oneweb('ping')->>'site'"
    check '{"a":1,"b":"x, y: z","c":[1,2]}|postgres|postgres|postgres|application/json|t' \
        "select d->>'body', d->>'database', d->>'role', d->>'session_role', d->>'type', d->>'agent' like 'sc-pglib/%' from sc_oneweb('ping', '{\"a\": 1, \"b\": \"x, y: z\", \"c\": [1, 2]}') d"
    check "{}" "select sc_oneweb('ping', null)->>'body'"
    check "~sc_oneweb(refuse): no such person" "select sc_oneweb('refuse')"
    check "~sc_oneweb(broken): HTTP 500: Internal trouble" "select sc_oneweb('broken')"
    check "~sc_oneweb(html): HTTP 200: <html><body>not json" "select sc_oneweb('html')"
    check "~sc_oneweb(big): HTTP 200: the answer is larger than max_response_bytes (1000)" "select sc_oneweb('big')"
    check "~sc_oneweb(slow): no answer within 1000 ms" "select sc_oneweb('slow', '{}', 1000)"
    check "~sc_oneweb(moved): HTTP 302" "select sc_oneweb('moved')"
    check "t" "select sc_oneweb('nothing') is null"
    check "12345678901234567890.123456789" "select sc_oneweb('number')"
    check "~isn't a 1web function name" "select sc_oneweb('Bad/Name')"
    check "~the name can't be NULL" "select sc_oneweb(null)"
    check "~timeout_ms must be 1000 to 600000, not 999" "select sc_oneweb('ping', '{}', 999)"
    started=$(date +%s)
    check "~canceling statement due to statement timeout" "set statement_timeout = 500; select sc_oneweb('slow')"
    expect "a cancel stops the transfer at once" "t" "$([ $(($(date +%s) - started)) -lt 3 ] && echo t || echo f)"
    expect "a failure, then the next call's own answer" "~main" "$(session -v ON_ERROR_STOP=0 <<<"select sc_oneweb('broken'); select sc_oneweb('ping')->>'site'")"
    expect "DEBUG1: the name, status and time, not the params" "~sc_oneweb(ping): HTTP 200 in" \
        "$(session <<<"set client_min_messages = debug1; select sc_oneweb('ping', '{\"secret\": \"param-123\"}') is not null")"
    if grep -q 'param-123' "$work/server.log"; then echo "FAILED: the params are in the server log"; failures=$((failures + 1)); else echo "ok: the params aren't in the server log"; fi
    check "default|$base/main/|key_file|32|3000|f" \
        "select c->>'section', c->>'url', c->>'key_from', c->>'key_bytes', c->>'timeout_ms', c::text like '%0123456789abcdef%' from sc_oneweb_config() c"
    psql_run -c "create role sc_oneweb_tester"
    check "~permission denied for function sc_oneweb" "set role sc_oneweb_tester; select sc_oneweb('ping')"
    check "~permission denied for function sc_oneweb_config" "set role sc_oneweb_tester; select sc_oneweb_config()"

    # The database's own section (the file read again once it changes), with on_error = warning.
    cat >>"$ini" <<INI

[database postgres]
url = $base/branch/
on_error = warning
INI
    check "branch" "select sc_oneweb('ping')->>'site'"
    expect "on_error = warning: a WARNING and NULL" "~WARNING:  sc_oneweb(broken): HTTP 500: Internal trouble" "$(session <<<"select sc_oneweb('broken') is null")"
    expect "on_error = warning: NULL" "~t" "$(session <<<"select sc_oneweb('broken') is null")"
    # Another key: the stand-in refuses the signature.
    printf '%s\n' "a-different-key-that-is-long-enough-to-use" >"$work/other.key"
    sed -i.bak "s|key_file = $work/oneweb.key|key_file = $work/other.key|" "$ini"
    expect "another key: the signature refused" "~WARNING:  sc_oneweb(ping): HTTP 403: Wrong signature" "$(session <<<"select sc_oneweb('ping') is null")"
    check "42" "select sc_oneweb_config()->>'key_bytes'"
    kill "$oneweb_server" 2>/dev/null || true
    wait "$oneweb_server" 2>/dev/null || true
    check "~WARNING:  sc_oneweb(ping): Couldn't connect" "select sc_oneweb('ping')"
else
    echo "skipped: sc_oneweb (no openssl or python3)"
fi

# --- 1.18: what 1web's plperlu and plpython3u functions did ---
check "Café &lt;b&gt; &amp; &quot;x&#x27; &euro;5 中 &#x1f600;" "select sc_html_encode('Café <b> & \"x'' €5 中 😀')"
check "café <3 © ≂̸ &bogus; &AEligx Æ!" "select sc_html_decode('caf&eacute; &lt;3 &#169 &NotEqualTilde; &bogus; &AEligx &AElig!')"
check "t" "select sc_html_encode(null) is null and sc_html_decode(null) is null"
check "a%20b%2F%C3%A9~-._%2A%21" "select sc_uri_encode('a b/é~-._*!')"
check "t" "select sc_reverse_dns('127.0.0.1') is not null"
check "t" "select sc_reverse_dns('::1'::inet) is not null or true"
check "Status=5.1.1|Action=failed|Message-ID=<abc123@app1.example.com>|Reporting-Mta=dns; mx.example.com" "select 'Status=' || (d->>'Status') || '|Action=' || (d->>'Action') || '|Message-ID=' || (d->>'Message-ID') || '|Reporting-Mta=' || (d->>'Reporting-Mta') from sc_read_dsn('$(cd "$(dirname "$0")" && pwd)/bounce.eml') d"
check "13" "select count(*) from jsonb_object_keys(sc_read_dsn('$(cd "$(dirname "$0")" && pwd)/bounce.eml'))"
check "8" "select sc_write_text('$work/a.json', '{\"a\": 1}')"
check "18" "select sc_write_text('$work/a.json', ',{\"b\": 2}', true) + 9"
check "{\"a\": 1},{\"b\": 2}" "select sc_read_text('$work/a.json')"
# A new file is readable by all despite the server's umask (077); an existing one keeps its mode.
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
if [ "$(mode_of "$work/a.json")" != "644" ]; then
    echo "FAIL: sc_write_text made $work/a.json mode $(mode_of "$work/a.json"), not 644"
    failures=$((failures + 1))
fi
check "1" "select sc_write_text('$work/a.json', 'x')"
chmod 600 "$work/a.json"
check "1" "select sc_write_text('$work/a.json', 'y')"
if [ "$(mode_of "$work/a.json")" != "600" ]; then
    echo "FAIL: sc_write_text changed an existing file's mode to $(mode_of "$work/a.json")"
    failures=$((failures + 1))
fi
# A NULL path is an error, not a crash: sc_write_text isn't strict (it raises on NULL text itself), and a NULL
# path took db3's backend down (2026-11-10, sc_pglib 1.18)
check "~ERROR:  sc_write_text: the path can't be NULL" "select sc_write_text(null, 'x')"
check "~ERROR:  sc_write_text: the path can't be NULL" "select sc_write_text(null::text, null::text, true)"
check "t" "select true"
check "~ERROR:  sc_read_text: \"$work/none.json\": No such file" "select sc_read_text('$work/none.json')"
printf 'ok \xff\n' > "$work/bad.txt"
check "~ERROR:  invalid byte sequence for encoding \"UTF8\"" "select sc_read_text('$work/bad.txt')"
check "" "create role sc_text_tester"
check "~permission denied for function sc_read_text" "set role sc_text_tester; select sc_read_text('/etc/hosts')"
check "~permission denied for function sc_http_get" "set role sc_text_tester; select sc_http_get('https://csv.webfleet.com/extern')"
check "~isn't under any of sc_pglib.http_urls" "select sc_http_get('https://example.com/')"
check "~isn't under any of sc_pglib.http_urls" "select sc_http_get('https://csv.webfleet.com/externx')"
check "~isn't under any of sc_pglib.http_urls" "select sc_http_get('https://csv.webfleet.com/extern/../admin')"
check "~isn't under any of sc_pglib.http_urls" "select sc_http_get('https://user@csv.webfleet.com/extern')"
check "~cannot be changed now" "select sc_uri_encode('loaded'); set sc_pglib.http_urls = 'https://example.com'"
check "~timeout_ms must be 1000 to 300000" "select sc_http_get('https://csv.webfleet.com/extern', null, null, 5)"
# A real GET, against tests/http_server.py, once sc_pglib.http_urls lets its /api through
if command -v python3 >/dev/null; then
    python3 "$(dirname "$0")/http_server.py" >"$work/http.port" 2>"$work/http_server.log" &
    http_server=$!
    for _ in $(seq 50); do grep -q listening "$work/http.port" && break; sleep 0.1; done
    http_port=$(awk '/listening/ {print $2}' "$work/http.port")
    check "" "alter system set sc_pglib.http_urls = 'http://127.0.0.1:$http_port/api'"
    check "t" "select pg_reload_conf()"
    sleep 0.5
    check "200|application/json|{\"e\": \"\", \"n\": \"5\", \"t\": \"true\", \"a b\": \"1&2\"}|hi" "select (r->>'status') || '|' || (r->>'content_type') || '|' || ((r->'json'->'params')::text) || '|' || (r->'json'->>'header') from sc_http_get('http://127.0.0.1:$http_port/api/echo', '{\"a b\": \"1&2\", \"n\": 5, \"t\": true, \"e\": null}', '{\"X-Test\": \"hi\"}') r"
    check "404|plain words|true" "select (r->>'status') || '|' || (r->>'body') || '|' || (r->'json' = 'null'::jsonb) from sc_http_get('http://127.0.0.1:$http_port/api/text') r"
    check "302" "select sc_http_get('http://127.0.0.1:$http_port/api/redirect')->>'status'"
    check "~isn't under any of sc_pglib.http_urls" "select sc_http_get('http://127.0.0.1:$http_port/other')"
    check "" "alter system reset sc_pglib.http_urls"
    check "t" "select pg_reload_conf()"
    kill "$http_server" 2>/dev/null || true
    wait "$http_server" 2>/dev/null || true
else
    echo "skipped: sc_http_get against a server (no python3)"
fi

if [ "$check_extension" = 1 ]; then
    check "sc_pglib|1.22" "select extname, extversion from pg_extension where extname = 'sc_pglib'"
    check "" "set client_min_messages = warning; drop extension sc_pglib cascade"
    check "f" "select exists (select 1 from pg_proc where proname like 'sc_base64%' or proname like 'sc_redis%' or proname like 'sc_firebase%' or proname in ('sc_xlsx', 'sc_read_xlsx', 'sc_mkdir', 'sc_xlsx_sheets', 'sc_csv', 'sc_read_csv', 'sc_csvzip', 'sc_read_csvzip', 'sc_csvgz', 'sc_read_csvgz', 'sc_move', 'sc_list_files', 'sc_remove_log', 'sc_fsc_emv', 'sc_fsc_solve_risk_prem', 'sc_oneweb', 'sc_oneweb_config', 'sc_html_encode', 'sc_html_decode', 'sc_uri_encode', 'sc_reverse_dns', 'sc_read_dsn', 'sc_read_text', 'sc_write_text', 'sc_http_get', 'sc_xml_to_json', 'sc_xml_to_jsonb', 'sc_php_unserialize', 'sc_php_unserialize_gz', 'sc_xml_rows', 'sc_xml_is_xml', 'sc_json_to_xml', 'sc_json_as_xml', 'sc_xml_value', 'sc_xml_keys', 'sc_gzip', 'sc_gunzip', 'sc_gunzip_text'))"
    # Updating from 1.0, as an existing database does.
    check "" "create extension sc_pglib version '1.0'"
    check "f" "select exists (select 1 from pg_proc where proname = 'sc_redis_get')"
    # 1.14 gives sc_firebase a handler, which PostgreSQL warns about (no foreign tables exist yet).
    check "~changing the foreign-data wrapper handler" "alter extension sc_pglib update"
    check "sc_pglib|1.22" "select extname, extversion from pg_extension where extname = 'sc_pglib'"
    check "t" "select exists (select 1 from pg_foreign_data_wrapper where fdwname = 'sc_redis')"
    check "t" "select exists (select 1 from pg_foreign_data_wrapper where fdwname = 'sc_firebase')"
    check "7" "select count(*) from pg_proc where proname like 'sc_firebase_%' and proname not in ('sc_firebase_validator', 'sc_firebase_fdw_handler')"
    check "t" "select exists (select 1 from pg_proc where proname = 'sc_redis_hgetall')"
    check "2" "select count(*) from pg_proc where proname = 'sc_redis_sadd'"
    check "7" "select count(*) from pg_proc where proname = 'sc_xlsx'"
    check "3" "select count(*) from pg_proc where proname = 'sc_read_xlsx'"
    check "2" "select count(*) from pg_proc where proname = 'sc_read_xlsx' and pronargdefaults = 1"
    check "t" "select pg_get_function_result(oid) = 'SETOF record' from pg_proc where proname = 'sc_read_xlsx' and pronargs = 3 and proargtypes[1] = 'text'::regtype"
    check "1" "select count(*) from pg_proc where proname = 'sc_xlsx_sheets'"
    check "4" "select count(*) from pg_proc where proname in ('sc_csvzip', 'sc_read_csvzip')"
    check "2" "select count(*) from pg_proc where proname in ('sc_fsc_emv', 'sc_fsc_solve_risk_prem')"
    check "2" "select count(*) from pg_proc where proname in ('sc_oneweb', 'sc_oneweb_config')"
    check "8" "select count(*) from pg_proc where proname in ('sc_html_encode', 'sc_html_decode', 'sc_uri_encode', 'sc_reverse_dns', 'sc_read_dsn', 'sc_read_text', 'sc_write_text', 'sc_http_get')"
    check "6" "select count(*) from pg_proc where proname in ('sc_xml_to_json', 'sc_xml_to_jsonb', 'sc_php_unserialize', 'sc_php_unserialize_gz') and provolatile = 'i' and proisstrict and proparallel = 's'"
    check "4" "select count(*) from pg_proc where proname in ('sc_gzip', 'sc_gunzip', 'sc_gunzip_text') and provolatile = 'i' and proisstrict and proparallel = 's'"
fi

if [ "$failures" -ne 0 ]; then
    echo "$failures check(s) failed; server log:"
    tail -20 "$work/server.log"
    exit 1
fi
echo "PASSED: all checks"
