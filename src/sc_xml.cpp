// XML as JSON, and PHP's serialize() format as JSON (sc-pglib 1.19), by sc-web's converters, the ones
// sc-phplib's SC\Xml uses, so a row converted here and a reply converted in PHP are the same bytes:
//
//   sc_xml_to_json(xml|text, options jsonb = '{}') -> json     the converter's text, as it is
//   sc_xml_to_jsonb(xml|text, options jsonb = '{}') -> jsonb   the same, as jsonb
//   sc_php_unserialize(text, options jsonb = '{}') -> jsonb    serialize()'s text as json_encode() has it
//   sc_php_unserialize_gz(text, options jsonb = '{}') -> jsonb base64(gzcompress(serialize(...)))
//
// The options are sc::web::xml_json_options by name: soap, root, arrays, types, prefixes; since 1.23
// sc::web::xml_json_filter's: strip_empty, drop_keys, drop_values, null_values, trim, nested_xml,
// string_keys, and types as a list of keys (its type_keys); and on_error, "error" (the default) or
// "null", for a batch that skips what can't be read. The text is read as the
// database's (converted to UTF-8 first when that's another encoding), whatever its declaration says.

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
#include <mb/pg_wchar.h>
#include <utils/builtins.h>
#include <utils/jsonb.h>

PG_FUNCTION_INFO_V1(sc_xml_to_json);
PG_FUNCTION_INFO_V1(sc_xml_to_jsonb);
PG_FUNCTION_INFO_V1(sc_php_unserialize);
PG_FUNCTION_INFO_V1(sc_php_unserialize_gz);
}

namespace {
    struct settings {
        sc::web::xml_json_options options;
        sc::web::xml_json_filter filter;
        bool null_on_error = false;
    };

    // The options jsonb as settings; false with error set for a mistake. Never raises.
    bool read_settings(const char *json, const bool xml, settings &s, const char *function, sc_pglib::pending_error &error) noexcept {
        if (!json) return true;
        try {
            const auto parsed = nlohmann::json::parse(json);
            if (!parsed.is_object()) throw std::invalid_argument{"options must be an object"};
            for (const auto &[name, value]: parsed.items()) {
                const auto flag = [&](bool &target) {
                    if (!value.is_boolean()) throw std::invalid_argument{name + " must be true or false"};
                    target = value.get<bool>();
                };
                // A string or an array of strings
                const auto list = [&](std::vector<std::string> &target, const nlohmann::json &from) {
                    target.clear();
                    if (from.is_string()) {
                        target.push_back(from.get<std::string>());
                        return;
                    }
                    if (!from.is_array()) throw std::invalid_argument{name + " must be a string or an array of strings"};
                    for (const auto &item: from) {
                        if (!item.is_string()) throw std::invalid_argument{name + " must be a string or an array of strings"};
                        target.push_back(item.get<std::string>());
                    }
                };
                if (name == "on_error") {
                    if (!value.is_string() || (value != "error" && value != "null"))
                        throw std::invalid_argument{R"(on_error must be "error" or "null")"};
                    s.null_on_error = value == "null";
                } else if (xml && name == "soap") {
                    flag(s.options.soap);
                } else if (xml && name == "types") {
                    if (value.is_boolean()) flag(s.options.types);
                    else if (value.is_string() || value.is_array()) list(s.filter.type_keys, value); // only these keys
                    else throw std::invalid_argument{"types must be true, false or a list of keys"};
                } else if (xml && name == "string_keys") {
                    list(s.filter.string_keys, value);
                } else if (xml && name == "strip_empty") {
                    flag(s.filter.strip_empty);
                } else if (xml && name == "trim") {
                    flag(s.filter.trim);
                } else if (xml && name == "nested_xml") {
                    flag(s.filter.nested_xml);
                } else if (xml && name == "drop_keys") {
                    list(s.filter.drop_keys, value);
                } else if (xml && name == "drop_values") {
                    list(s.filter.drop_values, value);
                } else if (xml && name == "null_values") {
                    list(s.filter.null_values, value);
                } else if (xml && name == "prefixes") {
                    flag(s.options.prefixes);
                } else if (xml && name == "root") {
                    if (!value.is_string() && !value.is_null()) throw std::invalid_argument{"root must be an element's name"};
                    s.options.root = value.is_null() ? "" : value.get<std::string>();
                } else if (xml && name == "arrays") {
                    list(s.options.arrays, value);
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

    enum class kind { xml, php, php_gz };

    // The JSON text (palloc'd), or nullptr: is_null set for an error on_error "null" skips, else
    // error set. Never raises: every C++ object is gone when it returns.
    char *converted(const std::string_view input, const char *options, const kind what, const char *function, bool &is_null,
                    sc_pglib::pending_error &error) noexcept {
        settings s;
        if (!read_settings(options, what == kind::xml, s, function, error)) return nullptr;
        s.options.encoding = "UTF-8";
        try {
            std::string json;
            switch (what) {
                case kind::xml:
                    json = sc::web::xml_to_json(input, s.options, s.filter);
                    break;
                case kind::php:
                    json = sc::web::php_unserialize_json(input);
                    break;
                case kind::php_gz:
                    json = sc::web::php_unserialize_json(inflated(sc::base64::decode(input)));
                    break;
            }
            return sc_pglib::new_cstring(json, error);
        } catch (const std::exception &problem) {
            if (s.null_on_error) {
                is_null = true;
                return nullptr;
            }
            error.set(what == kind::xml ? ERRCODE_INVALID_XML_DOCUMENT : ERRCODE_INVALID_PARAMETER_VALUE, ERROR, "%s: %s", function,
                      problem.what());
        } catch (...) {
            error.set(ERRCODE_INTERNAL_ERROR, ERROR, "%s: unknown error", function);
        }
        return nullptr;
    }

    // The first argument's bytes, in UTF-8 when it's XML (serialize()'s lengths count the bytes as
    // they are).
    std::string_view input_argument(FunctionCallInfo fcinfo, const bool xml) {
        const struct varlena *value = PG_GETARG_VARLENA_PP(0);
        const std::string_view bytes = sc_pglib::varlena_bytes(value);
        if (!xml || GetDatabaseEncoding() == PG_UTF8) return bytes;
        const char *converted_bytes = pg_server_to_any(bytes.data(), static_cast<int>(bytes.size()), PG_UTF8);
        if (converted_bytes == bytes.data()) return bytes;
        return converted_bytes;
    }

    const char *options_argument(FunctionCallInfo fcinfo) {
        if (PG_NARGS() < 2 || PG_ARGISNULL(1)) return nullptr;
        Jsonb *value = PG_GETARG_JSONB_P(1);
        if (JB_ROOT_COUNT(value) == 0 && JB_ROOT_IS_OBJECT(value)) return nullptr; // '{}'
        return JsonbToCString(nullptr, &value->root, VARSIZE(value));
    }

    // The JSON text for the call, in the database's encoding; nullptr for a NULL result.
    char *json_of(FunctionCallInfo fcinfo, const kind what, const char *function) {
        const std::string_view input = input_argument(fcinfo, what == kind::xml);
        const char *options = options_argument(fcinfo);
        sc_pglib::pending_error error;
        bool is_null = false;
        char *json = converted(input, options, what, function, is_null, error);
        error.raise();
        if (is_null) return nullptr;
        if (GetDatabaseEncoding() != PG_UTF8) json = pg_any_to_server(json, static_cast<int>(std::strlen(json)), PG_UTF8);
        return json;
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
