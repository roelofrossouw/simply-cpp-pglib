// XML as JSON, JSON as XML, and PHP's serialize() format as JSON (sc-pglib 1.19, 1.20), by sc-web's
// converters, the ones sc-phplib's SC\Xml uses, so a row converted here and a reply converted in PHP
// are the same bytes:
//
//   sc_xml_to_json(xml|text, options jsonb = '{}') -> json     the converter's text, as it is
//   sc_xml_to_jsonb(xml|text, options jsonb = '{}') -> jsonb   the same, as jsonb
//   sc_xml_rows(xml|text, element text, options) -> setof jsonb  one row for each such element (1.20)
//   sc_xml_is_xml(text) -> boolean                              well-formed XML (1.20)
//   sc_json_to_xml(json|jsonb, options) -> text                 JSON as XML (1.20)
//   sc_json_as_xml(json|jsonb, options) -> xml                  the same, as xml (1.21)
//   sc_xml_value(xml|text, path text, options) -> text          one element's or attribute's text (1.21)
//   sc_xml_keys(xml|text, options) -> table(path, type, count)  the JSON's keys, for a survey (1.21)
//   sc_php_unserialize(text, options jsonb = '{}') -> jsonb    serialize()'s text as json_encode() has it
//   sc_php_unserialize_gz(text, options jsonb = '{}') -> jsonb base64(gzcompress(serialize(...)))
//
// The XML options are sc::web::xml_json_options', xml_json_filter's and xml_json_shape's by name
// (soap, root, arrays, types, prefixes; strip_empty, drop_keys, drop_values, null_values, trim,
// nested_xml, string_keys, types as a list of keys; root_fallback, keep_keys, unwrap, rename,
// attribute_prefix, text_key, attributes, date_only, pretty, max_bytes, max_depth) and
// xml_json_extra's (nocase, boolean_values as {"Y": true, ...}, boolean_keys, number_format,
// number_keys, sort_keys; 1.21), plus null_result ("json": a JSON null; "null": SQL NULL) and
// on_error: "error" (the default), "null" for a batch that skips what can't be read, or "message"
// (to_json(b) and rows, 1.21) for {"error": "why"} in its place. sc_xml_value takes nocase, trim,
// null_values and on_error ("error" or "null"); sc_xml_keys what sc_xml_to_jsonb does but
// null_result and on_error "message". sc_json_to_xml's are sc::web::json_xml_options' (root, soap,
// namespace, declaration, nil, attribute_prefix, text_key, pretty) and on_error. The text is read as
// the database's (converted to UTF-8 first when that's another encoding), whatever its declaration says.

#include <cstring>
#include <exception>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

#include <nlohmann/json.hpp>
#include <sc/core/base64.h>
#include <sc/web/php_serialize.h>
#include <sc/web/xml_json.h>
#include <zlib.h>

#include "pg_glue.h"

extern "C" {
#include <catalog/pg_type.h>
#include <funcapi.h>
#include <mb/pg_wchar.h>
#include <utils/builtins.h>
#include <utils/jsonb.h>

PG_FUNCTION_INFO_V1(sc_xml_to_json);
PG_FUNCTION_INFO_V1(sc_xml_to_jsonb);
PG_FUNCTION_INFO_V1(sc_xml_rows);
PG_FUNCTION_INFO_V1(sc_xml_is_xml);
PG_FUNCTION_INFO_V1(sc_json_to_xml);
PG_FUNCTION_INFO_V1(sc_json_as_xml);
PG_FUNCTION_INFO_V1(sc_xml_value);
PG_FUNCTION_INFO_V1(sc_xml_keys);
PG_FUNCTION_INFO_V1(sc_php_unserialize);
PG_FUNCTION_INFO_V1(sc_php_unserialize_gz);
}

namespace {
    enum class kind { xml, rows, json_xml, php, php_gz, value, keys };

    struct settings {
        sc::web::xml_json_options options;
        sc::web::xml_json_filter filter;
        sc::web::xml_json_shape shape;
        sc::web::xml_json_extra extra;
        sc::web::json_xml_options to_xml;
        bool null_on_error = false;
        bool message_on_error = false; // {"error": "why"} in its place
        bool null_result = false; // a JSON null result is SQL NULL
    };

    // The options jsonb as settings; false with error set for a mistake. Never raises.
    bool read_settings(const char *json, const kind what, settings &s, const char *function, sc_pglib::pending_error &error) noexcept {
        if (!json) return true;
        try {
            const auto parsed = nlohmann::json::parse(json);
            if (!parsed.is_object()) throw std::invalid_argument{"options must be an object"};
            const bool xml = what == kind::xml || what == kind::rows || what == kind::keys;
            const bool value_options = xml || what == kind::value; // what sc_xml_value takes too
            const bool to_xml = what == kind::json_xml;
            for (const auto &[name, value]: parsed.items()) {
                const auto flag = [&](bool &target) {
                    if (!value.is_boolean()) throw std::invalid_argument{name + " must be true or false"};
                    target = value.get<bool>();
                };
                const auto text = [&](std::string &target) {
                    if (value.is_null()) target.clear();
                    else if (value.is_string()) target = value.get<std::string>();
                    else throw std::invalid_argument{name + " must be a string"};
                };
                const auto count = [&](std::size_t &target) {
                    if (!value.is_number_unsigned()) throw std::invalid_argument{name + " must be a whole number, 0 or more"};
                    target = value.get<std::size_t>();
                };
                // A string or an array of strings
                const auto list = [&](std::vector<std::string> &target) {
                    target.clear();
                    if (value.is_string()) {
                        target.push_back(value.get<std::string>());
                        return;
                    }
                    if (!value.is_array()) throw std::invalid_argument{name + " must be a string or an array of strings"};
                    for (const auto &item: value) {
                        if (!item.is_string()) throw std::invalid_argument{name + " must be a string or an array of strings"};
                        target.push_back(item.get<std::string>());
                    }
                };
                if (name == "on_error") {
                    const bool message = what == kind::xml || what == kind::rows;
                    if (!value.is_string() || (value != "error" && value != "null" && (!message || value != "message")))
                        throw std::invalid_argument{message ? R"(on_error must be "error", "null" or "message")" : R"(on_error must be "error" or "null")"};
                    s.null_on_error = value == "null";
                    s.message_on_error = value == "message";
                } else if (value_options && name == "nocase") {
                    flag(s.extra.nocase);
                } else if (xml && name == "boolean_values") {
                    if (!value.is_object()) throw std::invalid_argument{R"(boolean_values must be an object: {"Y": true, "N": false, ...})"};
                    s.extra.boolean_values.clear();
                    for (const auto &[text_value, truth]: value.items()) {
                        if (!truth.is_boolean()) throw std::invalid_argument{"boolean_values' values must be true or false"};
                        s.extra.boolean_values.emplace_back(text_value, truth.get<bool>());
                    }
                } else if (xml && name == "boolean_keys") {
                    list(s.extra.boolean_keys);
                } else if (xml && name == "number_format") {
                    if (!value.is_null() && (!value.is_string() || (value != "za" && value != "en")))
                        throw std::invalid_argument{R"(number_format must be "za" or "en")"};
                    s.extra.number_format = value.is_null() ? "" : value.get<std::string>();
                } else if (xml && name == "number_keys") {
                    list(s.extra.number_keys);
                } else if (xml && name == "sort_keys") {
                    flag(s.extra.sort_keys);
                } else if (what == kind::xml && name == "null_result") {
                    if (!value.is_string() || (value != "json" && value != "null")) throw std::invalid_argument{R"(null_result must be "json" or "null")"};
                    s.null_result = value == "null";
                } else if (xml && name == "soap") {
                    flag(s.options.soap);
                } else if (xml && name == "types") {
                    if (value.is_boolean()) flag(s.options.types);
                    else if (value.is_string() || value.is_array()) list(s.filter.type_keys); // only these keys
                    else throw std::invalid_argument{"types must be true, false or a list of keys"};
                } else if (xml && name == "string_keys") {
                    list(s.filter.string_keys);
                } else if (xml && name == "strip_empty") {
                    flag(s.filter.strip_empty);
                } else if (value_options && name == "trim") {
                    flag(s.filter.trim);
                } else if (xml && name == "nested_xml") {
                    flag(s.filter.nested_xml);
                } else if (xml && name == "drop_keys") {
                    list(s.filter.drop_keys);
                } else if (xml && name == "drop_values") {
                    list(s.filter.drop_values);
                } else if (value_options && name == "null_values") {
                    list(s.filter.null_values);
                } else if (xml && name == "prefixes") {
                    flag(s.options.prefixes);
                } else if (what == kind::xml && name == "root") {
                    if (!value.is_string() && !value.is_null()) throw std::invalid_argument{"root must be an element's name or path"};
                    s.options.root = value.is_null() ? "" : value.get<std::string>();
                } else if (what == kind::xml && name == "root_fallback") {
                    flag(s.shape.root_fallback);
                } else if (xml && name == "arrays") {
                    list(s.options.arrays);
                } else if (xml && name == "keep_keys") {
                    list(s.shape.keep_keys);
                } else if (xml && name == "unwrap") {
                    list(s.shape.unwrap);
                } else if (xml && name == "rename") {
                    if (!value.is_object()) throw std::invalid_argument{R"(rename must be an object: {"pattern": "new name", ...})"};
                    for (const auto &[pattern, renamed]: value.items()) {
                        if (!renamed.is_string()) throw std::invalid_argument{"rename's names must be strings"};
                        s.shape.rename.emplace_back(pattern, renamed.get<std::string>());
                    }
                } else if ((xml || to_xml) && name == "attribute_prefix") {
                    text(xml ? s.shape.attribute_prefix : s.to_xml.attribute_prefix);
                } else if ((xml || to_xml) && name == "text_key") {
                    text(xml ? s.shape.text_key : s.to_xml.text_key);
                    if ((xml ? s.shape.text_key : s.to_xml.text_key).empty()) throw std::invalid_argument{"text_key can't be empty"};
                } else if (xml && name == "attributes") {
                    flag(s.shape.attributes);
                } else if (xml && name == "date_only") {
                    flag(s.shape.date_only);
                } else if ((xml || to_xml) && name == "pretty") {
                    flag(xml ? s.shape.pretty : s.to_xml.pretty);
                } else if (xml && name == "max_bytes") {
                    count(s.shape.max_bytes);
                } else if (xml && name == "max_depth") {
                    count(s.shape.max_depth);
                } else if (to_xml && name == "root") {
                    text(s.to_xml.root);
                } else if (to_xml && name == "soap") {
                    flag(s.to_xml.soap);
                } else if (to_xml && name == "namespace") {
                    text(s.to_xml.ns);
                } else if (to_xml && name == "declaration") {
                    flag(s.to_xml.declaration);
                } else if (to_xml && name == "nil") {
                    flag(s.to_xml.nil);
                } else {
                    throw std::invalid_argument{"unknown option " + name};
                }
            }
            return true;
        } catch (const std::exception &problem) {
            error.set(ERRCODE_INVALID_PARAMETER_VALUE, ERROR, "%s: %s", function, problem.what());
            return false;
        }
    }

    // gzcompress()'s zlib stream inflated. Throws std::runtime_error.
    std::string inflated(const std::string_view compressed) {
        z_stream stream{};
        if (inflateInit(&stream) != Z_OK) throw std::runtime_error{"zlib: can't start"};
        std::string out;
        out.resize(compressed.size() * 4 + 1024);
        stream.next_in = reinterpret_cast<Bytef *>(const_cast<char *>(compressed.data()));
        stream.avail_in = static_cast<uInt>(compressed.size());
        for (;;) {
            if (stream.total_out == out.size()) out.resize(out.size() * 2);
            stream.next_out = reinterpret_cast<Bytef *>(out.data() + stream.total_out);
            stream.avail_out = static_cast<uInt>(out.size() - stream.total_out);
            const int status = inflate(&stream, Z_NO_FLUSH);
            if (status == Z_STREAM_END) break;
            if (status == Z_OK || (status == Z_BUF_ERROR && stream.avail_out == 0)) continue; // more to come, or wants room
            const std::string why = status == Z_BUF_ERROR ? "it ends early" : stream.msg ? stream.msg : "bad data";
            inflateEnd(&stream);
            throw std::runtime_error{"not gzcompress()'d data (" + why + ")"};
        }
        const auto size = stream.total_out;
        inflateEnd(&stream);
        out.resize(size);
        return out;
    }

    // The converted text (palloc'd; for rows, each row followed by a NUL, count set), or nullptr:
    // is_null set for an error on_error "null" skips (or a null result null_result "null" makes
    // SQL NULL), else error set. Never raises: every C++ object is gone when it returns.
    char *converted(const std::string_view input, const char *options, const std::string_view element, const kind what, const char *function,
                    bool &is_null, int &count, sc_pglib::pending_error &error) noexcept {
        settings s;
        if (!read_settings(options, what, s, function, error)) return nullptr;
        s.options.encoding = "UTF-8";
        try {
            std::string out;
            switch (what) {
                case kind::xml:
                    out = sc::web::xml_to_json(input, s.options, s.filter, s.shape, s.extra);
                    if (s.null_result && out == "null") {
                        is_null = true;
                        return nullptr;
                    }
                    break;
                case kind::rows:
                    for (const auto &row: sc::web::xml_to_json_rows(input, element, s.options, s.filter, s.shape, s.extra)) {
                        out += row;
                        out += '\0';
                        ++count;
                    }
                    break;
                case kind::value: {
                    const auto found = sc::web::xml_value(input, element, s.options, s.filter, s.extra);
                    if (!found) {
                        is_null = true;
                        return nullptr;
                    }
                    out = *found;
                    break;
                }
                case kind::keys:
                    for (const auto &key: sc::web::xml_json_keys(input, s.options, s.filter, s.shape, s.extra)) {
                        out += key.path;
                        out += '\0';
                        out += key.type;
                        out += '\0';
                        out += std::to_string(key.count);
                        out += '\0';
                        ++count;
                    }
                    break;
                case kind::json_xml:
                    out = sc::web::json_to_xml(input, s.to_xml);
                    break;
                case kind::php:
                    out = sc::web::php_unserialize_json(input);
                    break;
                case kind::php_gz:
                    out = sc::web::php_unserialize_json(inflated(sc::base64::decode(input)));
                    break;
            }
            return sc_pglib::new_cstring(out, error);
        } catch (const std::exception &problem) {
            if (s.null_on_error) {
                is_null = true;
                return nullptr;
            }
            if (s.message_on_error) {
                std::string out = sc::web::xml_json_error(problem.what());
                if (what == kind::rows) {
                    out += '\0';
                    count = 1;
                }
                return sc_pglib::new_cstring(out, error);
            }
            const bool xml = what == kind::xml || what == kind::rows || what == kind::value || what == kind::keys;
            error.set(xml ? ERRCODE_INVALID_XML_DOCUMENT : ERRCODE_INVALID_PARAMETER_VALUE, ERROR, "%s: %s", function,
                      problem.what());
        } catch (...) {
            error.set(ERRCODE_INTERNAL_ERROR, ERROR, "%s: unknown error", function);
        }
        return nullptr;
    }

    // An argument's bytes, in UTF-8 when it's text the converters read (serialize()'s lengths count
    // the bytes as they are, so PHP's text stays as it is).
    std::string_view text_argument(FunctionCallInfo fcinfo, const int n, const bool utf8) {
        const struct varlena *value = PG_GETARG_VARLENA_PP(n);
        const std::string_view bytes = sc_pglib::varlena_bytes(value);
        if (!utf8 || GetDatabaseEncoding() == PG_UTF8) return bytes;
        const char *converted_bytes = pg_server_to_any(bytes.data(), static_cast<int>(bytes.size()), PG_UTF8);
        if (converted_bytes == bytes.data()) return bytes;
        return converted_bytes;
    }

    // A jsonb argument as text; nullptr for SQL NULL or an empty object when empty_is_null.
    const char *jsonb_argument(FunctionCallInfo fcinfo, const int n, const bool empty_is_null) {
        if (PG_NARGS() <= n || PG_ARGISNULL(n)) return nullptr;
        Jsonb *value = PG_GETARG_JSONB_P(n);
        if (empty_is_null && JB_ROOT_COUNT(value) == 0 && JB_ROOT_IS_OBJECT(value)) return nullptr; // '{}'
        return JsonbToCString(nullptr, &value->root, VARSIZE(value));
    }

    // The converted text for the call, in the database's encoding; nullptr for a NULL result.
    char *result_of(FunctionCallInfo fcinfo, const std::string_view input, const char *options, const std::string_view element, const kind what,
                    const char *function, int &count) {
        sc_pglib::pending_error error;
        bool is_null = false;
        char *out = converted(input, options, element, what, function, is_null, count, error);
        error.raise();
        if (is_null) return nullptr;
        return out;
    }

    char *to_server(char *text) {
        if (GetDatabaseEncoding() == PG_UTF8) return text;
        return pg_any_to_server(text, static_cast<int>(std::strlen(text)), PG_UTF8);
    }

    char *json_of(FunctionCallInfo fcinfo, const kind what, const char *function) {
        const std::string_view input = text_argument(fcinfo, 0, what == kind::xml);
        int count = 0;
        char *json = result_of(fcinfo, input, jsonb_argument(fcinfo, 1, true), {}, what, function, count);
        return json ? to_server(json) : nullptr;
    }
}

namespace {
    // JSON as XML, as text (xml is stored the same way); nullptr for a NULL result.
    text *xml_of(FunctionCallInfo fcinfo, const char *function) {
        const Oid type = get_fn_expr_argtype(fcinfo->flinfo, 0);
        const char *json = type == JSONBOID ? jsonb_argument(fcinfo, 0, false) : nullptr;
        const std::string_view input = json ? std::string_view{json} : text_argument(fcinfo, 0, true);
        int count = 0;
        char *xml = result_of(fcinfo, input, jsonb_argument(fcinfo, 1, true), {}, kind::json_xml, function, count);
        return xml ? cstring_to_text(to_server(xml)) : nullptr;
    }

    // A text argument in UTF-8, as a C string.
    const char *utf8_cstring(FunctionCallInfo fcinfo, const int n) {
        const char *value = text_to_cstring(PG_GETARG_TEXT_PP(n));
        if (GetDatabaseEncoding() != PG_UTF8) value = pg_server_to_any(value, static_cast<int>(std::strlen(value)), PG_UTF8);
        return value;
    }
}

// sc_xml_to_json(xml|text, options jsonb) -> json
extern "C" Datum sc_xml_to_json(PG_FUNCTION_ARGS) {
    char *json = json_of(fcinfo, kind::xml, "sc_xml_to_json");
    if (!json) PG_RETURN_NULL();
    PG_RETURN_TEXT_P(cstring_to_text(json)); // json is stored as its text
}

// sc_xml_to_jsonb(xml|text, options jsonb) -> jsonb
extern "C" Datum sc_xml_to_jsonb(PG_FUNCTION_ARGS) {
    char *json = json_of(fcinfo, kind::xml, "sc_xml_to_jsonb");
    if (!json) PG_RETURN_NULL();
    PG_RETURN_DATUM(DirectFunctionCall1(jsonb_in, CStringGetDatum(json)));
}

// sc_xml_rows(xml|text, element text, options jsonb) -> setof jsonb
extern "C" Datum sc_xml_rows(PG_FUNCTION_ARGS) {
    const std::string_view input = text_argument(fcinfo, 0, true);
    const char *element = utf8_cstring(fcinfo, 1);
    int count = 0;
    char *rows = result_of(fcinfo, input, jsonb_argument(fcinfo, 2, true), element, kind::rows, "sc_xml_rows", count);
    InitMaterializedSRF(fcinfo, MAT_SRF_USE_EXPECTED_DESC | MAT_SRF_BLESS);
    ReturnSetInfo *result = reinterpret_cast<ReturnSetInfo *>(fcinfo->resultinfo);
    for (int i = 0; rows && i < count; ++i) {
        const std::size_t size = std::strlen(rows);
        Datum values[1] = {DirectFunctionCall1(jsonb_in, CStringGetDatum(to_server(rows)))};
        bool nulls[1] = {false};
        tuplestore_putvalues(result->setResult, result->setDesc, values, nulls);
        rows += size + 1;
    }
    return static_cast<Datum>(0);
}

// sc_xml_is_xml(text) -> boolean
extern "C" Datum sc_xml_is_xml(PG_FUNCTION_ARGS) {
    const std::string_view input = text_argument(fcinfo, 0, true);
    static const std::string utf8 = "UTF-8"; // built once, never freed: nothing to unwind
    PG_RETURN_BOOL(sc::web::is_xml(input, utf8));
}

// sc_json_to_xml(json|jsonb, options jsonb) -> text. jsonb's keys are in its own order (shorter first).
extern "C" Datum sc_json_to_xml(PG_FUNCTION_ARGS) {
    text *xml = xml_of(fcinfo, "sc_json_to_xml");
    if (!xml) PG_RETURN_NULL();
    PG_RETURN_TEXT_P(xml);
}

// sc_json_as_xml(json|jsonb, options jsonb) -> xml: the same; what json_to_xml writes is well-formed
// (a list as root: well-formed content), so it's stored as it is.
extern "C" Datum sc_json_as_xml(PG_FUNCTION_ARGS) {
    text *xml = xml_of(fcinfo, "sc_json_as_xml");
    if (!xml) PG_RETURN_NULL();
    PG_RETURN_POINTER(xml);
}

// sc_xml_value(xml|text, path text, options jsonb) -> text
extern "C" Datum sc_xml_value(PG_FUNCTION_ARGS) {
    const std::string_view input = text_argument(fcinfo, 0, true);
    const char *path = utf8_cstring(fcinfo, 1);
    int count = 0;
    char *value = result_of(fcinfo, input, jsonb_argument(fcinfo, 2, true), path, kind::value, "sc_xml_value", count);
    if (!value) PG_RETURN_NULL();
    PG_RETURN_TEXT_P(cstring_to_text(to_server(value)));
}

// sc_xml_keys(xml|text, options jsonb) -> table(path text, type text, count integer)
extern "C" Datum sc_xml_keys(PG_FUNCTION_ARGS) {
    const std::string_view input = text_argument(fcinfo, 0, true);
    int count = 0;
    char *keys = result_of(fcinfo, input, jsonb_argument(fcinfo, 1, true), {}, kind::keys, "sc_xml_keys", count);
    InitMaterializedSRF(fcinfo, 0);
    ReturnSetInfo *result = reinterpret_cast<ReturnSetInfo *>(fcinfo->resultinfo);
    for (int i = 0; keys && i < count; ++i) {
        const char *path = keys;
        keys += std::strlen(keys) + 1;
        const char *type = keys;
        keys += std::strlen(keys) + 1;
        const int32 often = pg_strtoint32(keys);
        keys += std::strlen(keys) + 1;
        Datum values[3] = {PointerGetDatum(cstring_to_text(to_server(const_cast<char *>(path)))), PointerGetDatum(cstring_to_text(type)),
                           Int32GetDatum(often)};
        bool nulls[3] = {false, false, false};
        tuplestore_putvalues(result->setResult, result->setDesc, values, nulls);
    }
    return static_cast<Datum>(0);
}

// sc_php_unserialize(text, options jsonb) -> jsonb
extern "C" Datum sc_php_unserialize(PG_FUNCTION_ARGS) {
    char *json = json_of(fcinfo, kind::php, "sc_php_unserialize");
    if (!json) PG_RETURN_NULL();
    PG_RETURN_DATUM(DirectFunctionCall1(jsonb_in, CStringGetDatum(json)));
}

// sc_php_unserialize_gz(text, options jsonb) -> jsonb
extern "C" Datum sc_php_unserialize_gz(PG_FUNCTION_ARGS) {
    char *json = json_of(fcinfo, kind::php_gz, "sc_php_unserialize_gz");
    if (!json) PG_RETURN_NULL();
    PG_RETURN_DATUM(DirectFunctionCall1(jsonb_in, CStringGetDatum(json)));
}
