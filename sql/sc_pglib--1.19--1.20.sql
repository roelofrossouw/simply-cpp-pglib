-- sc_pglib 1.19 -> 1.20: XML rows, a well-formed check, and JSON as XML. The XML options grew in
-- the library (1.23, 1.24): strip_empty, drop_keys, drop_values, null_values, trim, nested_xml,
-- string_keys, types as keys; root as a path, root_fallback, keep_keys, unwrap, rename,
-- attribute_prefix, text_key, attributes, date_only, pretty, max_bytes, max_depth, null_result.
\echo Use "ALTER EXTENSION sc_pglib UPDATE TO '1.20'" to load this file. \quit

-- One jsonb row for each element element names (a local name, or a path such as "Rpt/TxInfAndSts"),
-- in document order, not looking inside one found; its value with the options sc_xml_to_jsonb takes
-- (not root). With strip_empty, values that come out null are left out.
--   SELECT r ->> 'OrgnlEndToEndId', r ->> 'TxSts' FROM t, sc_xml_rows(t.doc, 'TxInfAndSts') r;
CREATE FUNCTION sc_xml_rows(document xml, element text, options jsonb DEFAULT '{}') RETURNS SETOF jsonb
    AS 'MODULE_PATHNAME', 'sc_xml_rows'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE ROWS 10;
CREATE FUNCTION sc_xml_rows(document text, element text, options jsonb DEFAULT '{}') RETURNS SETOF jsonb
    AS 'MODULE_PATHNAME', 'sc_xml_rows'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE ROWS 10;

-- Whether the text is well-formed XML with a root element (HTML error pages, "error code: 522" and
-- "false" aren't).
CREATE FUNCTION sc_xml_is_xml(document text) RETURNS boolean
    AS 'MODULE_PATHNAME', 'sc_xml_is_xml'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

-- JSON as XML, as sc_xml_to_jsonb reads it back: keys elements, "@name" attributes, "#text" text,
-- arrays repeated elements, null an empty element. options: root, soap, namespace, declaration
-- (true), nil, attribute_prefix, text_key, pretty, on_error. json keeps its keys' order; jsonb's
-- own order is shorter keys first.
CREATE FUNCTION sc_json_to_xml(document json, options jsonb DEFAULT '{}') RETURNS text
    AS 'MODULE_PATHNAME', 'sc_json_to_xml'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION sc_json_to_xml(document jsonb, options jsonb DEFAULT '{}') RETURNS text
    AS 'MODULE_PATHNAME', 'sc_json_to_xml'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
