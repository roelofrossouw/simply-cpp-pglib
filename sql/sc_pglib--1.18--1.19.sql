-- sc_pglib 1.18 -> 1.19: XML and PHP's serialize() format as JSON.
\echo Use "ALTER EXTENSION sc_pglib UPDATE TO '1.19'" to load this file. \quit

-- XML as JSON (sc::web::xml_to_json, sc-web), byte for byte what sc-phplib's SC\Xml::toJson() gives:
-- a SOAP Envelope is its Body's value, namespace prefixes go, text is a string, repeated elements an
-- array, attributes "@name", mixed text "#text", xsi:nil and empty elements null. options (jsonb):
--   soap      true: an Envelope gives its Body's value
--   root      start at the first element with this name (its value; null when there's none)
--   arrays    elements that are always arrays: ["Item", ...]
--   types     false: true/false and plain numbers stay strings ("04012345" keeps its zero)
--   prefixes  false: namespace prefixes go
--   on_error  "error" (the default) or "null": XML that can't be read gives NULL instead
-- The text is read in the database's encoding, whatever its declaration says.
--   SELECT sc_xml_to_jsonb(result) -> 'GetVehicleInfoResponse' FROM vehicle.enatis_vehicle_data_raw;
--   UPDATE t SET doc = sc_xml_to_jsonb(xml_text, '{"on_error": "null"}');
-- sc_xml_to_json gives the converter's text as it is (json keeps it; jsonb reorders keys).
CREATE FUNCTION sc_xml_to_json(document xml, options jsonb DEFAULT '{}') RETURNS json
    AS 'MODULE_PATHNAME', 'sc_xml_to_json'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION sc_xml_to_json(document text, options jsonb DEFAULT '{}') RETURNS json
    AS 'MODULE_PATHNAME', 'sc_xml_to_json'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION sc_xml_to_jsonb(document xml, options jsonb DEFAULT '{}') RETURNS jsonb
    AS 'MODULE_PATHNAME', 'sc_xml_to_jsonb'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION sc_xml_to_jsonb(document text, options jsonb DEFAULT '{}') RETURNS jsonb
    AS 'MODULE_PATHNAME', 'sc_xml_to_jsonb'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;

-- PHP's serialize() text as jsonb, as json_encode() would have it (lists arrays, other arrays
-- objects); sc_php_unserialize_gz for base64(gzcompress(serialize(...))). options: on_error.
--   SELECT sc_xml_to_jsonb(sc_php_unserialize_gz(result) -> 'Result' ->> 'response') FROM vehicle.tu_value_lookup;
CREATE FUNCTION sc_php_unserialize(serialized text, options jsonb DEFAULT '{}') RETURNS jsonb
    AS 'MODULE_PATHNAME', 'sc_php_unserialize'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
CREATE FUNCTION sc_php_unserialize_gz(data text, options jsonb DEFAULT '{}') RETURNS jsonb
    AS 'MODULE_PATHNAME', 'sc_php_unserialize_gz'
    LANGUAGE C IMMUTABLE STRICT PARALLEL SAFE;
