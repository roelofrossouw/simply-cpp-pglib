-- sc_pglib 1.21 -> 1.22: one value gzipped and gunzipped in memory, for compressed bytea columns.
\echo Use "ALTER EXTENSION sc_pglib UPDATE TO '1.22'" to load this file. \quit

-- A gzip stream (RFC 1952) of the bytes, which PHP gzdecode() and gunzip read. level -1 (zlib's
-- default, 6) or 0 (stored) to 9 (smallest). The text form compresses the text's UTF-8 bytes.
--   UPDATE t SET result_gz = sc_gzip(t.result) WHERE ...;
CREATE FUNCTION sc_gzip(data bytea, level integer DEFAULT 6) RETURNS bytea
    AS 'MODULE_PATHNAME', 'sc_gzip'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION sc_gzip(data text, level integer DEFAULT 6) RETURNS bytea
    AS 'MODULE_PATHNAME', 'sc_gzip_text'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

-- gzip (members one after another too) or zlib data (PHP gzcompress()) decompressed; the header
-- tells which. Raw deflate (PHP gzdeflate()) has no header and isn't read. max_size caps the
-- result (a "gzip bomb" raises instead of filling memory); the default is the largest value
-- PostgreSQL holds, 1 GB less the header. Corrupt or truncated data raises 22P03.
--   SELECT sc_gunzip_text(t.result_gz) FROM t;
CREATE FUNCTION sc_gunzip(data bytea, max_size bigint DEFAULT 1073741819) RETURNS bytea
    AS 'MODULE_PATHNAME', 'sc_gunzip'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
-- The same, read as UTF-8 text (converted to the database's encoding); invalid UTF-8 raises.
CREATE FUNCTION sc_gunzip_text(data bytea, max_size bigint DEFAULT 1073741819) RETURNS text
    AS 'MODULE_PATHNAME', 'sc_gunzip_text'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
