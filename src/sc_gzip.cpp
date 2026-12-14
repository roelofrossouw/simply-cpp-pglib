// sc_gzip.cpp: one value compressed and decompressed in memory (sc_pglib 1.22).
//
//   sc_gzip(data bytea, level integer = 6) -> bytea      a gzip stream (RFC 1952): PHP gzdecode(), gunzip
//   sc_gzip(data text, level integer = 6) -> bytea       the text's UTF-8 bytes, gzipped
//   sc_gunzip(data bytea, max_size bigint) -> bytea      gzip (members one after another too) or zlib
//                                                        (PHP gzcompress()), told apart by the header
//   sc_gunzip_text(data bytea, max_size bigint) -> text  the same, read as UTF-8 into the database's
//                                                        encoding (invalid UTF-8 raises)
//
// max_size caps what decompressing may produce, so a small "gzip bomb" can't fill memory: past it
// the call raises. The default, and the most there can ever be, is the largest value PostgreSQL
// holds (1 GB less the header). Output is allocated as it grows, never more than the cap.
//
// Errors: corrupt, truncated or unknown data raises invalid_binary_representation (22P03); a
// result over max_size or 1 GB program_limit_exceeded (54000); a bad level or max_size
// invalid_parameter_value (22023).
//
// Only zlib and PostgreSQL's C API here: no C++ object is alive when an error is raised.

#include <zlib.h>

#include "pg_glue.h"

extern "C" {
#include <mb/pg_wchar.h>
#include <utils/builtins.h>
}

extern "C" {
PG_FUNCTION_INFO_V1(sc_gzip);
PG_FUNCTION_INFO_V1(sc_gzip_text);
PG_FUNCTION_INFO_V1(sc_gunzip);
PG_FUNCTION_INFO_V1(sc_gunzip_text);
}

namespace {
    using sc_pglib::pending_error;

    constexpr Size largest_value = MaxAllocSize - VARHDRSZ;

    // bytes gzipped at level, as a new bytea, or nullptr with error set. Never raises.
    struct varlena *deflated(const char *bytes, const Size size, const int level, const char *function, pending_error &error) {
        z_stream stream{};
        if (deflateInit2(&stream, level, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) {
            error.set(ERRCODE_INTERNAL_ERROR, ERROR, "%s: zlib can't start", function);
            return nullptr;
        }
        const uLong bound = deflateBound(&stream, size);
        if (bound > largest_value) {
            deflateEnd(&stream);
            error.set(ERRCODE_PROGRAM_LIMIT_EXCEEDED, ERROR, "%s: the result could exceed the maximum value size", function);
            return nullptr;
        }
        auto *out = static_cast<struct varlena *>(sc_pglib::alloc_no_oom(VARHDRSZ + bound, error));
        if (!out) {
            deflateEnd(&stream);
            return nullptr;
        }
        stream.next_in = reinterpret_cast<Bytef *>(const_cast<char *>(bytes));
        stream.avail_in = static_cast<uInt>(size);
        stream.next_out = reinterpret_cast<Bytef *>(VARDATA(out));
        stream.avail_out = static_cast<uInt>(bound);
        const int status = deflate(&stream, Z_FINISH);
        const uLong written = stream.total_out;
        deflateEnd(&stream);
        if (status != Z_STREAM_END) {
            pfree(out);
            error.set(ERRCODE_INTERNAL_ERROR, ERROR, "%s: zlib failed (%d)", function, status);
            return nullptr;
        }
        SET_VARSIZE(out, VARHDRSZ + written);
        return out;
    }

    bool gzip_magic(const unsigned char *bytes, const Size size) { return size >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b; }

    bool zlib_header(const unsigned char *bytes, const Size size) {
        return size >= 2 && (bytes[0] & 0x0f) == Z_DEFLATED && (bytes[0] >> 4) <= 7 && ((bytes[0] << 8) | bytes[1]) % 31 == 0;
    }

    // gzip or zlib data decompressed as a new varlena (bytea and text share the layout), at most
    // max_size bytes, or nullptr with error set. Never raises.
    struct varlena *inflated(const char *bytes, const Size size, const Size max_size, const char *function, pending_error &error) {
        const auto *in = reinterpret_cast<const unsigned char *>(bytes);
        const bool gzip = gzip_magic(in, size);
        if (!gzip && !zlib_header(in, size)) {
            error.set(ERRCODE_INVALID_BINARY_REPRESENTATION, ERROR, "%s: not gzip or zlib data", function);
            return nullptr;
        }
        z_stream stream{};
        if (inflateInit2(&stream, gzip ? 15 + 16 : 15) != Z_OK) {
            error.set(ERRCODE_INTERNAL_ERROR, ERROR, "%s: zlib can't start", function);
            return nullptr;
        }
        // One byte past max_size shows there was more; never past the largest value.
        const Size ceiling = max_size < largest_value ? max_size + 1 : largest_value;
        Size capacity = size * 4 + 1024;
        if (capacity > ceiling) capacity = ceiling;
        auto *out = static_cast<struct varlena *>(sc_pglib::alloc_no_oom(VARHDRSZ + capacity, error));
        if (!out) {
            inflateEnd(&stream);
            return nullptr;
        }
        Size used = 0;
        stream.next_in = const_cast<Bytef *>(in);
        stream.avail_in = static_cast<uInt>(size);
        const char *problem = nullptr;
        for (;;) {
            if (used == capacity) {
                if (capacity == ceiling) {
                    problem = "too large";
                    break;
                }
                Size grown = capacity * 2;
                if (grown > ceiling || grown < capacity) grown = ceiling;
                auto *bigger = static_cast<struct varlena *>(sc_pglib::alloc_no_oom(VARHDRSZ + grown, error));
                if (!bigger) break;
                std::memcpy(VARDATA(bigger), VARDATA(out), used);
                pfree(out);
                out = bigger;
                capacity = grown;
            }
            const Size room = capacity - used;
            stream.next_out = reinterpret_cast<Bytef *>(VARDATA(out) + used);
            stream.avail_out = static_cast<uInt>(room);
            const int status = inflate(&stream, Z_NO_FLUSH);
            used += room - stream.avail_out;
            if (used > max_size) {
                problem = "too large";
                break;
            }
            if (status == Z_STREAM_END) {
                if (stream.avail_in == 0) break;
                // gzip allows members one after another (gunzip reads them all).
                if (gzip && gzip_magic(stream.next_in, stream.avail_in) && inflateReset(&stream) == Z_OK) continue;
                problem = "data after the end of the stream";
                break;
            }
            if (status == Z_OK) continue;
            if (status == Z_BUF_ERROR && stream.avail_out == 0) continue; // wants room
            problem = status == Z_BUF_ERROR ? "it ends early" : status == Z_NEED_DICT ? "it needs a preset dictionary" : stream.msg ? stream.msg : "bad data";
            break;
        }
        inflateEnd(&stream);
        if (problem || error.any()) {
            pfree(out);
            if (error.any()) return nullptr;
            if (std::strcmp(problem, "too large") == 0) {
                if (max_size < largest_value)
                    error.set(ERRCODE_PROGRAM_LIMIT_EXCEEDED, ERROR, "%s: the data decompresses to more than max_size (%zu bytes)", function, static_cast<size_t>(max_size));
                else
                    error.set(ERRCODE_PROGRAM_LIMIT_EXCEEDED, ERROR, "%s: the data decompresses to more than the maximum value size", function);
            } else {
                error.set(ERRCODE_INVALID_BINARY_REPRESENTATION, ERROR, "%s: corrupt %s data (%s)", function, gzip ? "gzip" : "zlib", problem);
            }
            return nullptr;
        }
        SET_VARSIZE(out, VARHDRSZ + used);
        return out;
    }

    int level_of(FunctionCallInfo fcinfo, const char *function) {
        const int level = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : Z_DEFAULT_COMPRESSION;
        if (level < -1 || level > 9)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s: level must be -1 (zlib's default) to 9, not %d", function, level)));
        return level;
    }

    Size max_size_of(FunctionCallInfo fcinfo, const char *function) {
        if (PG_NARGS() < 2) return largest_value;
        const int64 max_size = PG_GETARG_INT64(1);
        if (max_size < 0) ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s: max_size can't be negative", function)));
        return static_cast<uint64>(max_size) < largest_value ? static_cast<Size>(max_size) : largest_value;
    }

    struct varlena *gunzipped(FunctionCallInfo fcinfo, const char *function) {
        const struct varlena *data = PG_GETARG_VARLENA_PP(0);
        const Size max_size = max_size_of(fcinfo, function);
        pending_error error;
        struct varlena *out = inflated(VARDATA_ANY(data), VARSIZE_ANY_EXHDR(data), max_size, function, error);
        error.raise();
        return out;
    }
}

// sc_gzip(data bytea, level integer) -> bytea
extern "C" Datum sc_gzip(PG_FUNCTION_ARGS) {
    const struct varlena *data = PG_GETARG_VARLENA_PP(0);
    const int level = level_of(fcinfo, "sc_gzip");
    pending_error error;
    struct varlena *out = deflated(VARDATA_ANY(data), VARSIZE_ANY_EXHDR(data), level, "sc_gzip", error);
    error.raise();
    PG_RETURN_BYTEA_P(out);
}

// sc_gzip(data text, level integer) -> bytea: the text's UTF-8 bytes.
extern "C" Datum sc_gzip_text(PG_FUNCTION_ARGS) {
    const text *data = PG_GETARG_TEXT_PP(0);
    const int level = level_of(fcinfo, "sc_gzip");
    const char *bytes = VARDATA_ANY(data);
    Size size = VARSIZE_ANY_EXHDR(data);
    const char *utf8 = pg_server_to_any(bytes, static_cast<int>(size), PG_UTF8);
    if (utf8 != bytes) size = std::strlen(utf8);
    pending_error error;
    struct varlena *out = deflated(utf8, size, level, "sc_gzip", error);
    error.raise();
    PG_RETURN_BYTEA_P(out);
}

// sc_gunzip(data bytea, max_size bigint) -> bytea
extern "C" Datum sc_gunzip(PG_FUNCTION_ARGS) { PG_RETURN_BYTEA_P(gunzipped(fcinfo, "sc_gunzip")); }

// sc_gunzip_text(data bytea, max_size bigint) -> text: UTF-8 in, the database's encoding out.
extern "C" Datum sc_gunzip_text(PG_FUNCTION_ARGS) {
    struct varlena *out = gunzipped(fcinfo, "sc_gunzip_text");
    const char *bytes = VARDATA(out);
    const int size = static_cast<int>(VARSIZE(out) - VARHDRSZ);
    const char *converted = pg_any_to_server(bytes, size, PG_UTF8); // raises on invalid UTF-8
    if (converted == bytes) PG_RETURN_TEXT_P(reinterpret_cast<text *>(out));
    PG_RETURN_TEXT_P(cstring_to_text(converted));
}
