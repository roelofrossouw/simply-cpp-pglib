-- sc_pglib 1.20 -> 1.21: one value from a document, a survey of its keys, and JSON as xml. The XML
-- options grew in the library (1.25): nocase, boolean_values, boolean_keys, number_format,
-- number_keys, sort_keys, and on_error "message" ({"error": "why"} in place of the value or row).
\echo Use "ALTER EXTENSION sc_pglib UPDATE TO '1.21'" to load this file. \quit

-- The text of the first element path names ("Result/VinOrChassis", "/Envelope/Body/R/Id"), or of an
-- attribute ("Vehicle/@n"), entities decoded; NULL when it's empty, nil or not there. Reads only up
-- to the match, so it's quick on a large document. options: nocase, trim, null_values, on_error.
--   SELECT sc_xml_value(t.reply, 'Result/VinOrChassis', '{"trim": true}') FROM t;
CREATE FUNCTION sc_xml_value(document xml, path text, options jsonb DEFAULT '{}') RETURNS text
    AS 'MODULE_PATHNAME', 'sc_xml_value'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION sc_xml_value(document text, path text, options jsonb DEFAULT '{}') RETURNS text
    AS 'MODULE_PATHNAME', 'sc_xml_value'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

-- The keys of sc_xml_to_jsonb's JSON with these options: each key's path ("/R/Vehicle/Make"; array
-- items add no part), what its value is (object, array, string, number, boolean, null, or empty for
-- "", {} and []) and how often. Over a table, which keys there are and how often they're empty:
--   SELECT k.path, k.type, sum(k.count) FROM t, sc_xml_keys(t.reply) k GROUP BY 1, 2 ORDER BY 1;
CREATE FUNCTION sc_xml_keys(document xml, options jsonb DEFAULT '{}') RETURNS TABLE(path text, type text, count integer)
    AS 'MODULE_PATHNAME', 'sc_xml_keys'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE ROWS 50;
CREATE FUNCTION sc_xml_keys(document text, options jsonb DEFAULT '{}') RETURNS TABLE(path text, type text, count integer)
    AS 'MODULE_PATHNAME', 'sc_xml_keys'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE ROWS 50;

-- sc_json_to_xml's XML as the xml type, for xpath() and xml columns.
CREATE FUNCTION sc_json_as_xml(document json, options jsonb DEFAULT '{}') RETURNS xml
    AS 'MODULE_PATHNAME', 'sc_json_as_xml'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION sc_json_as_xml(document jsonb, options jsonb DEFAULT '{}') RETURNS xml
    AS 'MODULE_PATHNAME', 'sc_json_as_xml'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
