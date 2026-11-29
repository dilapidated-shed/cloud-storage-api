module google_drive_api;

import core.stdc.errno : errno, ENOENT;
import core.sys.posix.fcntl : open, O_CREAT, O_NOFOLLOW, O_NONBLOCK, O_RDONLY, O_RDWR;
import core.sys.posix.stdlib : mkstemp;
import core.sys.posix.sys.stat : fstat, stat_t, S_ISREG;
import core.sys.posix.unistd : close, fsync, geteuid, link, lockf, F_TLOCK;
import std.algorithm : startsWith;
import std.array : appender;
import std.conv : to;
import std.exception : enforce;
import std.digest : toHexString, LetterCase;
import std.digest.sha : SHA256, sha256Of;
import std.file : exists, mkdirRecurse, read, readText, remove, rename;
import std.format : formattedWrite, format;
import std.json : JSONValue, parseJSON;
import std.net.curl : HTTP, CurlException;
import std.path : baseName, dirName;
import std.process : environment;
import std.stdio : File, stdin, stdout, stderr;
import std.string : indexOf, split, strip, toStringz;

private enum api_base_default = "https://www.googleapis.com/drive/v3/";
private enum upload_base_default = "https://www.googleapis.com/upload/drive/v3/";

private enum method_surface = import("google-drive-v3-methods.tsv");

private struct DriveMethod {
    string id;
    string http_method;
    string path;
    bool has_json_body;
    bool has_resumable_upload;
    bool deprecated_;
}

private struct Pair {
    string name;
    string value;
}

private struct Response {
    ushort status;
    string[string] headers;
    ubyte[] body;
}

private noreturn fail(string message) {
    throw new Exception(message);
}

private DriveMethod[] methods() {
    DriveMethod[] result;
    foreach (line; method_surface.split('\n')) {
        if (line.length == 0) continue;
        auto columns = line.split('\t');
        enforce(columns.length == 6, "invalid embedded Drive method row");
        result ~= DriveMethod(
            columns[0],
            columns[1],
            columns[2],
            columns[3] == "json",
            columns[4] == "resumable",
            columns[5] == "deprecated"
        );
    }
    return result;
}

private DriveMethod lookup_method(string requested) {
    foreach (method; methods()) {
        if (method.id == requested) return method;
    }
    fail("unknown pinned Drive method: " ~ requested);
}

private Pair parse_pair(string raw, string option_name) {
    auto separator = raw.indexOf('=');
    if (separator < 0) fail(option_name ~ " needs NAME=VALUE: " ~ raw);
    auto name = raw[0 .. separator];
    if (name.length == 0) fail(option_name ~ " name must not be empty");
    return Pair(name, raw[separator + 1 .. $]);
}

private bool is_unreserved(ubyte value) {
    return (value >= 'A' && value <= 'Z') ||
           (value >= 'a' && value <= 'z') ||
           (value >= '0' && value <= '9') ||
           value == '-' || value == '.' || value == '_' || value == '~';
}

private string encode_component(string input) {
    auto encoded = appender!string;
    foreach (ubyte value; cast(const(ubyte)[]) input) {
        if (is_unreserved(value)) {
            encoded.put(cast(char) value);
        } else {
            formattedWrite(encoded, "%%%02X", value);
        }
    }
    return encoded.data;
}

private string replace_path_parameter(string path, Pair pair, string method_id) {
    auto placeholder = "{" ~ pair.name ~ "}";
    auto position = path.indexOf(placeholder);
    if (position < 0) fail("method " ~ method_id ~ " has no path parameter named " ~ pair.name);
    return path[0 .. position] ~ encode_component(pair.value) ~ path[position + placeholder.length .. $];
}

private string build_query(Pair[] pairs) {
    if (pairs.length == 0) return "";
    auto result = appender!string;
    result.put('?');
    foreach (index, pair; pairs) {
        if (index != 0) result.put('&');
        result.put(encode_component(pair.name));
        result.put('=');
        result.put(encode_component(pair.value));
    }
    return result.data;
}

private HTTP.Method http_method(string name) {
    switch (name) {
        case "GET": return HTTP.Method.get;
        case "POST": return HTTP.Method.post;
        case "PUT": return HTTP.Method.put;
        case "PATCH": return HTTP.Method.patch;
        case "DELETE": return HTTP.Method.del;
        default: fail("unsupported HTTP method in pinned Drive surface: " ~ name);
    }
}

private string access_token() {
    auto token = environment.get("GOOGLE_ACCESS_TOKEN", "").strip;
    if (token.length == 0) {
        auto path = environment.get("GOOGLE_ACCESS_TOKEN_FILE", "");
        if (path.length != 0) token = readText(path).strip;
    }
    if (token.length == 0) fail("set GOOGLE_ACCESS_TOKEN or GOOGLE_ACCESS_TOKEN_FILE");
    return token.idup;
}

private void add_common_headers(ref HTTP http, string token) {
    http.addRequestHeader("Authorization", "Bearer " ~ token);
    auto resource_keys = environment.get("GOOGLE_DRIVE_RESOURCE_KEYS", "");
    if (resource_keys.length != 0) {
        http.addRequestHeader("X-Goog-Drive-Resource-Keys", resource_keys);
    }
}

private Response request_memory(
    string url,
    HTTP.Method method,
    string token,
    const(ubyte)[] body = null,
    string content_type = "",
    string[string] extra_headers = null,
    uint redirects = 5
) {
    auto response_body = appender!(ubyte[]);
    string[string] response_headers;
    ushort status;

    auto http = HTTP(url);
    http.method = method;
    http.maxRedirects = redirects;
    add_common_headers(http, token);
    foreach (name, value; extra_headers) http.addRequestHeader(name, value);

    if (body !is null) {
        http.setPostData(body, content_type.length == 0 ? "application/octet-stream" : content_type);
        http.method = method;
    } else if (method == HTTP.Method.post || method == HTTP.Method.put || method == HTTP.Method.patch) {
        http.contentLength = 0;
    }

    http.onReceiveStatusLine = (HTTP.StatusLine line) { status = line.code; };
    http.onReceiveHeader = (in char[] key, in char[] value) {
        if (key.length != 0) response_headers[key.idup] = value.idup.strip.idup;
    };
    http.onReceive = (ubyte[] data) {
        response_body.put(data);
        return data.length;
    };
    http.perform();

    return Response(status, response_headers, response_body.data);
}

private void request_to_stdout(
    string url,
    HTTP.Method method,
    string token,
    const(ubyte)[] body = null,
    string content_type = ""
) {
    ushort status;
    auto error_body = appender!(ubyte[]);

    auto http = HTTP(url);
    http.method = method;
    http.maxRedirects = 5;
    add_common_headers(http, token);
    if (body !is null) {
        http.setPostData(body, content_type.length == 0 ? "application/octet-stream" : content_type);
        http.method = method;
    } else if (method == HTTP.Method.post || method == HTTP.Method.put || method == HTTP.Method.patch) {
        http.contentLength = 0;
    }

    http.onReceiveStatusLine = (HTTP.StatusLine line) { status = line.code; };
    http.onReceive = (ubyte[] data) {
        if (status >= 400) error_body.put(data);
        else stdout.rawWrite(data);
        return data.length;
    };
    http.perform();

    if (status < 200 || status >= 300) {
        if (error_body.data.length != 0) stderr.rawWrite(error_body.data);
        fail(format("Drive request failed with HTTP %s", status));
    }
}

private const(ubyte)[] read_body(string path) {
    if (path == "-") {
        auto content = appender!(ubyte[]);
        ubyte[64 * 1024] buffer;
        while (true) {
            auto chunk = stdin.rawRead(buffer[]);
            if (chunk.length == 0) break;
            content.put(chunk);
        }
        return content.data;
    }
    if (!exists(path)) fail("JSON body file not found: " ~ path);
    return cast(const(ubyte)[]) read(path);
}

private string header_value(const Response response, string wanted) {
    foreach (name, value; response.headers) {
        if (name.length == wanted.length) {
            bool equal = true;
            foreach (index; 0 .. name.length) {
                char left = name[index];
                char right = wanted[index];
                if (left >= 'A' && left <= 'Z') left = cast(char)(left + ('a' - 'A'));
                if (right >= 'A' && right <= 'Z') right = cast(char)(right + ('a' - 'A'));
                if (left != right) { equal = false; break; }
            }
            if (equal) return value;
        }
    }
    return "";
}

private void ensure_parent_directory(string path) {
    auto parent = dirName(path);
    if (parent.length != 0 && parent != ".") mkdirRecurse(parent);
}

// Local files that hold upload session references are private from their
// first write. The lock is kept on a separate, never-replaced inode.
private int acquire_state_lock(string path) {
    ensure_parent_directory(path);
    auto fd = open((path ~ ".lock").toStringz, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK, 0x180);
    if (fd < 0) fail("cannot open upload state lock");
    scope(failure) close(fd);
    check_local_file(fd, true);
    if (lockf(fd, F_TLOCK, 0) != 0) fail("upload state is locked");
    return fd;
}

private void check_local_file(int fd, bool private_file) {
    stat_t state;
    if (fstat(fd, &state) != 0 || !S_ISREG(state.st_mode)) fail("expected a regular file");
    if (private_file && (state.st_uid != geteuid() || (state.st_mode & 0x3F) != 0 ||
                         state.st_nlink != 1)) fail("upload state must be private");
}

private File from_fd(int fd, string mode) {
    File result;
    scope(failure) close(fd);
    result.fdopen(fd, mode);
    return result;
}

private JSONValue read_state(string path) {
    auto fd = open(path.toStringz, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) {
        if (errno == ENOENT) return JSONValue.init;
        fail("cannot open upload state");
    }
    auto file = from_fd(fd, "rb");
    check_local_file(fd, true);
    ubyte[128 * 1024] buffer;
    auto bytes = file.rawRead(buffer[]);
    if (bytes.length == buffer.length) fail("upload state exceeds local size limit");
    return parseJSON(cast(const(char)[]) bytes);
}

private File temporary_file(string for_path, out string path) {
    auto name_buffer = (for_path ~ ".tmp.XXXXXX\0").dup;
    auto fd = mkstemp(name_buffer.ptr);
    if (fd < 0) fail("cannot create private temporary file");
    path = name_buffer[0 .. $ - 1].idup;
    return from_fd(fd, "w+b");
}

private void remove_if_present(string path) {
    if (exists(path)) remove(path);
}

private void sync_parent(string path) {
    auto directory = dirName(path);
    auto fd = open((directory.length == 0 ? "." : directory).toStringz, O_RDONLY);
    if (fd < 0) fail("cannot open upload state directory");
    scope(exit) close(fd);
    if (fsync(fd) != 0) fail("cannot synchronize upload state directory");
}

private void flush_file(ref File file) {
    file.flush();
    if (fsync(file.fileno()) != 0) fail("cannot synchronize staged file");
    file.close();
}

private void write_state(string path, JSONValue value) {
    string temporary;
    auto file = temporary_file(path, temporary);
    scope(exit) remove_if_present(temporary);
    file.write(value.toString() ~ "\n");
    flush_file(file);
    rename(temporary, path);
    sync_parent(path);
}

private struct Source {
    File file;
    ulong size;
    string sha256;
}

private Source open_source(string path) {
    auto fd = open(path.toStringz, O_RDONLY | O_NONBLOCK);
    if (fd < 0) fail("cannot open upload source");
    auto file = from_fd(fd, "rb");
    check_local_file(fd, false);
    SHA256 hash;
    hash.start();
    ubyte[64 * 1024] buffer;
    ulong size;
    for (auto bytes = file.rawRead(buffer[]); bytes.length; bytes = file.rawRead(buffer[])) {
        size += bytes.length;
        hash.put(bytes);
    }
    file.seek(0);
    return Source(file, size, hash.finish().toHexString!(LetterCase.lower).idup);
}

private JSONValue upload_binding(DriveMethod method, string api_path, Pair[] query_pairs,
                                  const(ubyte)[] metadata, string media_type, const Source source,
                                  string account) {
    return JSONValue([
        "method": JSONValue(method.id),
        "api_path": JSONValue(api_path),
        "upload_base": JSONValue(environment.get("GOOGLE_DRIVE_UPLOAD_BASE_URL", upload_base_default)),
        "query": JSONValue(build_query(query_pairs)),
        "metadata_sha256": JSONValue(sha256Of(metadata).toHexString!(LetterCase.lower).idup),
        "media_type": JSONValue(media_type),
        "media_size": JSONValue(source.size),
        "media_sha256": JSONValue(source.sha256),
        "account": JSONValue(account),
    ]);
}

private ulong next_upload_offset(const Response response, ulong media_size) {
    if (response.status == 200 || response.status == 201) return media_size;
    if (response.status != 308) fail(format("resumable upload status failed with HTTP %s", response.status));

    auto range = header_value(response, "Range");
    if (range.length == 0) return 0;
    if (!range.startsWith("bytes=0-")) fail("unexpected resumable upload Range header: " ~ range);
    auto last = range[8 .. $].to!ulong;
    if (last >= media_size) fail("resumable upload Range exceeds media size");
    return last + 1;
}

private Response query_upload_status(string session_uri, string token, ulong media_size) {
    string[string] headers;
    headers["Content-Range"] = "bytes */" ~ media_size.to!string;
    try {
        return request_memory(session_uri, HTTP.Method.put, token, null, "", headers, uint.max);
    } catch (CurlException) {
        fail("resumable status request interrupted");
    }
}

private Response upload_from_offset(
    string session_uri,
    string token,
    ref File media,
    string media_type,
    ulong media_size,
    ulong offset
) {
    auto response_body = appender!(ubyte[]);
    string[string] response_headers;
    ushort status;
    media.seek(offset);
    auto remaining = media_size - offset;

    auto http = HTTP(session_uri);
    http.method = HTTP.Method.put;
    http.maxRedirects = uint.max;
    add_common_headers(http, token);
    http.addRequestHeader("Content-Type", media_type);
    http.contentLength = remaining;
    if (media_size != 0) {
        http.addRequestHeader(
            "Content-Range",
            "bytes " ~ offset.to!string ~ "-" ~ (media_size - 1).to!string ~ "/" ~ media_size.to!string
        );
    }

    http.onReceiveStatusLine = (HTTP.StatusLine line) { status = line.code; };
    http.onReceiveHeader = (in char[] key, in char[] value) {
        if (key.length != 0) response_headers[key.idup] = value.idup.strip.idup;
    };
    http.onSend = (void[] target) {
        if (target.length == 0) return cast(size_t) 0;
        auto bytes = cast(ubyte[]) target;
        auto chunk = media.rawRead(bytes);
        return chunk.length;
    };
    http.onReceive = (ubyte[] data) {
        response_body.put(data);
        return data.length;
    };
    try {
        http.perform();
    } catch (CurlException) {
        fail("resumable upload interrupted; retained state can be retried");
    }
    return Response(status, response_headers, response_body.data);
}

private string start_upload_session(
    DriveMethod method,
    string api_path,
    Pair[] query_pairs,
    const(ubyte)[] metadata,
    string token,
    string media_type,
    ulong media_size
) {
    query_pairs ~= Pair("uploadType", "resumable");
    auto upload_base = environment.get("GOOGLE_DRIVE_UPLOAD_BASE_URL", upload_base_default);
    string[string] headers;
    headers["X-Upload-Content-Type"] = media_type;
    headers["X-Upload-Content-Length"] = media_size.to!string;
    auto body = metadata.length == 0 ? cast(const(ubyte)[]) "{}" : metadata;

    Response response;
    try {
        response = request_memory(
            upload_base ~ api_path ~ build_query(query_pairs), http_method(method.http_method),
            token, body, "application/json; charset=UTF-8", headers, uint.max
        );
    } catch (CurlException) {
        fail("resumable upload initiation interrupted");
    }
    if (response.status == 409) return "";
    if (response.status < 200 || response.status >= 300) {
        fail(format("resumable upload initiation failed with HTTP %s", response.status));
    }
    auto location = header_value(response, "Location");
    if (location.length == 0) fail("resumable upload did not return a Location header");
    return location;
}

private bool completed_upload(const Response response) {
    return response.status == 200 || response.status == 201;
}

private string upload_origin(string url) {
    auto scheme_end = url.indexOf("://");
    if (scheme_end < 0) fail("invalid upload URL");
    auto host_end = url.indexOf('/', scheme_end + 3);
    if (host_end < 0) fail("invalid upload URL");
    return url[0 .. host_end];
}

private void validate_session_url(string url) {
    auto base = environment.get("GOOGLE_DRIVE_UPLOAD_BASE_URL", upload_base_default);
    auto origin = upload_origin(base);
    if (upload_origin(url) != origin || url.length == origin.length + 1 ||
        url.indexOf('\r') >= 0 || url.indexOf('\n') >= 0 || url.indexOf('\\') >= 0) {
        fail("upload session changed provider origin");
    }
}

private Response transfer_upload(DriveMethod method, string api_path, Pair[] query_pairs,
                                  const(ubyte)[] metadata, Source source, string media_type,
                                  string session_file, string token, string account,
                                  bool replayable_create) {
    auto binding = upload_binding(method, api_path, query_pairs, metadata, media_type, source, account);
    auto saved = read_state(session_file);
    string session_uri;
    ulong offset;
    if (saved != JSONValue.init) {
        auto previous = "binding" in saved.object;
        if (previous is null || *previous != binding) {
            fail("resumable session does not match the request and source bytes");
        }
        session_uri = saved["session_uri"].str;
        validate_session_url(session_uri);
        auto status = query_upload_status(session_uri, token, source.size);
        if (completed_upload(status)) return status;
        if (status.status == 404 || status.status == 410) {
            if (method.id == "drive.files.create" && !replayable_create) {
                fail("expired create session has an uncertain outcome; reconcile before starting a new upload");
            }
            session_uri = "";
        } else {
            offset = next_upload_offset(status, source.size);
            if (offset != 0 && offset >= source.size) fail("incomplete session acknowledged every byte");
        }
    }
    if (session_uri.length == 0) {
        session_uri = start_upload_session(
            method, api_path, query_pairs.dup, metadata, token, media_type, source.size
        );
        if (session_uri.length == 0) return Response(409, null, null);
        validate_session_url(session_uri);
        write_state(session_file, JSONValue([
            "binding": binding,
            "session_uri": JSONValue(session_uri),
        ]));
    }

    while (true) {
        auto response = upload_from_offset(session_uri, token, source.file, media_type, source.size, offset);
        if (completed_upload(response) || response.status == 409) return response;
        if (response.status != 308) fail(format("resumable upload failed with HTTP %s", response.status));
        auto acknowledged = next_upload_offset(response, source.size);
        if (acknowledged <= offset || acknowledged >= source.size) {
            fail("resumable upload did not acknowledge a progressing incomplete byte range");
        }
        offset = acknowledged;
    }
}

private string authenticated_account(string token) {
    auto api_base = environment.get("GOOGLE_DRIVE_API_BASE_URL", api_base_default);
    auto response = request_memory(api_base ~ "about?fields=user%28permissionId%29", HTTP.Method.get, token);
    if (response.status != 200) fail(format("Drive account lookup failed with HTTP %s", response.status));
    auto account = parseJSON(cast(const(char)[]) response.body)["user"]["permissionId"].str;
    if (account.length == 0) fail("Drive account identity unavailable");
    return account;
}

private void upload_resumable(DriveMethod method, string api_path, Pair[] query_pairs,
                              string body_path, string media_file, string media_type,
                              string session_file, string token) {
    if (!method.has_resumable_upload) {
        fail(method.id ~ " does not advertise media upload in the pinned discovery document");
    }
    if (session_file.length == 0) fail("--session-file is required with --media");
    auto lock = acquire_state_lock(session_file);
    scope(exit) close(lock);
    auto source = open_source(media_file);
    auto metadata = body_path.length == 0 ? null : read_body(body_path);
    auto response = transfer_upload(
        method, api_path, query_pairs, metadata, source, media_type, session_file, token,
        authenticated_account(token), false
    );
    if (!completed_upload(response)) fail("resumable upload failed with HTTP 409");
    stdout.rawWrite(response.body);
    remove_if_present(session_file);
}

private enum archive_fields = "id,name,parents,mimeType,trashed,shared,ownedByMe,driveId,size,sha256Checksum,version";
private enum archive_mime = "application/octet-stream";

private Response get_file(string id, string fields, string token) {
    auto base = environment.get("GOOGLE_DRIVE_API_BASE_URL", api_base_default);
    string[string] headers = ["Cache-Control": "no-cache"];
    return request_memory(base ~ "files/" ~ encode_component(id) ~
                          "?fields=" ~ encode_component(fields), HTTP.Method.get, token, null, "", headers, uint.max);
}

private void check_private_parent(string id, string token, bool writable) {
    auto response = get_file(id, "id,mimeType,trashed,shared,ownedByMe,driveId,capabilities(canAddChildren)", token);
    if (response.status != 200) fail(format("archive destination lookup failed with HTTP %s", response.status));
    auto parent = parseJSON(cast(const(char)[]) response.body);
    if (parent["id"].str != id || parent["mimeType"].str != "application/vnd.google-apps.folder" ||
        parent["trashed"].boolean || parent["shared"].boolean || !parent["ownedByMe"].boolean ||
        "driveId" in parent.object || (writable && !parent["capabilities"]["canAddChildren"].boolean)) {
        fail(writable ? "archive destination is not the expected writable private folder" :
                        "archive parent is not the expected private folder");
    }
}

private string generate_file_id(string token) {
    auto base = environment.get("GOOGLE_DRIVE_API_BASE_URL", api_base_default);
    auto response = request_memory(base ~ "files/generateIds?count=1&space=drive", HTTP.Method.get, token);
    if (response.status != 200) fail(format("archive ID generation failed with HTTP %s", response.status));
    auto ids = parseJSON(cast(const(char)[]) response.body)["ids"].array;
    if (ids.length != 1 || ids[0].str.length == 0) fail("Drive did not provide one archive ID");
    return ids[0].str;
}

private string verified_file_version(JSONValue state, Response response) {
    if (response.status != 200) fail(format("archive metadata lookup failed with HTTP %s", response.status));
    auto file = parseJSON(cast(const(char)[]) response.body);
    auto parents = file["parents"].array;
    if (file["id"] != state["id"] || file["name"] != state["name"] || parents.length != 1 || parents[0] != state["parent"] ||
        file["mimeType"].str != archive_mime || file["trashed"].boolean || file["shared"].boolean ||
        !file["ownedByMe"].boolean || "driveId" in file.object ||
        file["size"].str.to!ulong != state["size"].str.to!ulong) {
        fail("archive metadata does not match the saved object and private parent");
    }
    auto checksum = "sha256Checksum" in file.object;
    if (checksum !is null && *checksum != state["sha256"]) {
        fail("archive provider checksum does not match the source");
    }
    auto version_ = file["version"].str;
    if (version_.length == 0) fail("archive version missing");
    return version_;
}

private void readback(JSONValue state, string token, ref File staged) {
    auto base = environment.get("GOOGLE_DRIVE_API_BASE_URL", api_base_default);
    auto url = base ~ "files/" ~ encode_component(state["id"].str) ~ "?alt=media";
    auto size = state["size"].str.to!ulong;
    ulong received;
    ushort status;
    bool excessive;
    SHA256 hash;
    hash.start();

    auto http = HTTP(url);
    http.method = HTTP.Method.get;
    http.maxRedirects = uint.max;
    add_common_headers(http, token);
    http.addRequestHeader("Cache-Control", "no-cache");
    http.onReceiveStatusLine = (HTTP.StatusLine line) { status = line.code; };
    http.onReceive = (ubyte[] data) {
        if (status != 200) return data.length;
        if (data.length > size - received) {
            excessive = true;
            return cast(size_t) 0;
        }
        received += data.length;
        hash.put(data);
        if (staged.isOpen) staged.rawWrite(data);
        return data.length;
    };
    try {
        http.perform();
    } catch (CurlException) {
        if (excessive) fail("archive readback exceeds its recorded size");
        fail("archive readback interrupted");
    }
    if (status != 200) fail(format("archive readback failed with HTTP %s", status));
    if (received != size || hash.finish().toHexString!(LetterCase.lower) != state["sha256"].str) {
        fail("archive readback does not match the source bytes");
    }
}

private string verify_archive(JSONValue state, string token, string destination = "") {
    check_private_parent(state["parent"].str, token, false);
    auto id = state["id"].str;
    auto first = verified_file_version(state, get_file(id, archive_fields, token));
    auto committed = state["version"].str;
    if (committed.length != 0 && first != committed) fail("archive revision differs from the receipt");

    File staged;
    string temporary;
    if (destination.length != 0) {
        if (exists(destination)) fail("archive restore destination exists");
        staged = temporary_file(destination, temporary);
    }
    scope(exit) if (temporary.length != 0) remove_if_present(temporary);
    readback(state, token, staged);
    auto last = verified_file_version(state, get_file(id, archive_fields, token));
    if (first != last) fail("archive revision changed during readback");
    check_private_parent(state["parent"].str, token, false);

    if (staged.isOpen) {
        flush_file(staged);
        if (link(temporary.toStringz, destination.toStringz) != 0) {
            fail("could not publish restored bytes without replacing the destination");
        }
        sync_parent(destination);
    }
    return last;
}

private string archive_api() {
    return environment.get("GOOGLE_DRIVE_API_BASE_URL", api_base_default);
}

private void validate_archive_state(JSONValue state, string account) {
    if (state["schema"].str != "drive-archive-v1" || state["api_base"].str != archive_api() ||
        state["account"].str != account || state["id"].str.length == 0 || state["parent"].str.length == 0) {
        fail("archive receipt does not match this Drive account and API");
    }
}

private void publish_archive(string parent, string media, string state_file, string expected_sha256, string token) {
    auto source = open_source(media);
    if (expected_sha256.length != 0 && source.sha256 != expected_sha256) {
        fail("archive source does not match the expected SHA-256");
    }
    auto account = authenticated_account(token);
    auto name = baseName(media);
    auto state = read_state(state_file);
    if (state == JSONValue.init) {
        check_private_parent(parent, token, true);
        state = JSONValue([
            "schema": JSONValue("drive-archive-v1"),
            "api_base": JSONValue(archive_api()),
            "account": JSONValue(account),
            "id": JSONValue(generate_file_id(token)),
            "parent": JSONValue(parent),
            "name": JSONValue(name),
            "size": JSONValue(source.size.to!string),
            "sha256": JSONValue(source.sha256),
            "version": JSONValue(""),
        ]);
        write_state(state_file, state);
    }
    validate_archive_state(state, account);
    if (state["parent"].str != parent ||
        state["size"].str.to!ulong != source.size || state["sha256"].str != source.sha256) {
        fail("archive receipt does not match the requested parent and source");
    }

    auto id = state["id"].str;
    auto session_file = state_file ~ ".session";
    auto existing = get_file(id, archive_fields, token);
    if (existing.status == 404 && state["version"].str.length == 0) {
        check_private_parent(parent, token, true);
        auto metadata = JSONValue([
            "id": state["id"],
            "name": state["name"],
            "parents": JSONValue([state["parent"]]),
            "mimeType": JSONValue(archive_mime),
        ]).toString();
        auto response = transfer_upload(
            lookup_method("drive.files.create"), "files",
            [Pair("fields", "id"), Pair("supportsAllDrives", "true")],
            cast(const(ubyte)[]) metadata, source, archive_mime, session_file,
            token, account, true
        );
        if (completed_upload(response) && parseJSON(cast(const(char)[]) response.body)["id"].str != id) {
            fail("upload completion returned a different archive ID");
        }
    } else {
        verified_file_version(state, existing);
    }
    auto version_ = verify_archive(state, token);
    state["version"] = JSONValue(version_);
    write_state(state_file, state);
    remove_if_present(session_file);
    stdout.writeln(state.toString());
}

private void archive_command(string[] arguments) {
    string[string] options;
    auto publish = arguments[1] == "archive.put";
    for (size_t index = 2; index < arguments.length; index += 2) {
        auto key = arguments[index];
        if (key != "--state" && (publish ? key != "--parent" && key != "--media" && key != "--sha256" : key != "--output")) {
            fail("unknown archive option: " ~ key);
        }
        if (index + 1 == arguments.length || key in options || arguments[index + 1].length == 0) {
            fail("archive option needs one nonempty value: " ~ key);
        }
        options[key] = arguments[index + 1];
    }
    auto state_file = options.get("--state", "");
    if (state_file.length == 0 || (publish ? "--parent" !in options || "--media" !in options : "--output" !in options)) {
        fail(publish ? "archive.put requires --state, --parent and --media" :
                       "archive.restore requires --state and --output");
    }

    auto token = access_token();
    auto lock = acquire_state_lock(state_file);
    scope(exit) close(lock);
    if (publish) {
        publish_archive(options["--parent"], options["--media"], state_file, options.get("--sha256", ""), token);
    } else {
        auto state = read_state(state_file);
        if (state == JSONValue.init || state["version"].str.length == 0) {
            fail("archive restore requires a verified receipt");
        }
        validate_archive_state(state, authenticated_account(token));
        verify_archive(state, token, options["--output"]);
        stdout.writeln(state.toString());
    }
}

private void usage() {
    stdout.write(
`usage:
  google-drive-api-d methods
  google-drive-api-d surface
  google-drive-api-d METHOD [OPTIONS]
  google-drive-api-d archive.put --parent ID --media FILE --state FILE [--sha256 EXPECTED]
  google-drive-api-d archive.restore --state FILE --output NEW_FILE

METHOD is a pinned Google Drive v3 discovery method ID. The leading "drive."
may be omitted.

Options:
  --path NAME=VALUE
  --query NAME=VALUE
  --body FILE
  --media FILE
  --media-type MIME_TYPE
  --session-file FILE

Environment:
  GOOGLE_ACCESS_TOKEN
  GOOGLE_ACCESS_TOKEN_FILE
  GOOGLE_DRIVE_RESOURCE_KEYS

The D implementation uses the pinned 64-method Drive v3 surface and keeps
provider IDs, query parameters, request bodies, uploads, and response bytes
provider-native.
`
    );
}

int main(string[] arguments) {
    try {
        if (arguments.length < 2 || arguments[1] == "-h" || arguments[1] == "--help") {
            usage();
            return 0;
        }
        if (arguments[1] == "methods") {
            foreach (method; methods()) stdout.writeln(method.id);
            return 0;
        }
        if (arguments[1] == "surface") {
            stdout.write(method_surface);
            return 0;
        }

        if (arguments[1] == "archive.put" || arguments[1] == "archive.restore") {
            archive_command(arguments);
            return 0;
        }

        auto requested_method = arguments[1];
        if (!requested_method.startsWith("drive.")) requested_method = "drive." ~ requested_method;
        auto method = lookup_method(requested_method);
        auto api_path = method.path;
        Pair[] query_pairs;
        string body_path;
        string media_file;
        string media_type = "application/octet-stream";
        string session_file;

        for (size_t index = 2; index < arguments.length;) {
            auto option = arguments[index];
            if (option == "--path" || option == "--query" || option == "--body" ||
                option == "--media" || option == "--media-type" || option == "--session-file") {
                if (index + 1 >= arguments.length) fail(option ~ " needs a value");
                auto value = arguments[index + 1];
                if (option == "--path") {
                    api_path = replace_path_parameter(api_path, parse_pair(value, option), method.id);
                } else if (option == "--query") {
                    query_pairs ~= parse_pair(value, option);
                } else if (option == "--body") {
                    body_path = value;
                } else if (option == "--media") {
                    media_file = value;
                } else if (option == "--media-type") {
                    media_type = value;
                } else {
                    session_file = value;
                }
                index += 2;
                continue;
            }
            if (option == "-h" || option == "--help") {
                usage();
                return 0;
            }
            fail("unknown option: " ~ option);
        }

        if (api_path.indexOf('{') >= 0) {
            fail("missing --path value for " ~ method.id ~ " path " ~ api_path);
        }
        if (!method.has_json_body && body_path.length != 0) {
            fail(method.id ~ " has no request body in the pinned discovery document");
        }
        if (media_file.length == 0 &&
            (session_file.length != 0 || media_type != "application/octet-stream")) {
            fail("--media-type and --session-file require --media");
        }

        auto token = access_token();
        if (media_file.length != 0) {
            upload_resumable(
                method, api_path, query_pairs, body_path, media_file, media_type, session_file, token
            );
            return 0;
        }

        const(ubyte)[] body;
        if (body_path.length != 0) body = read_body(body_path);
        auto api_base = environment.get("GOOGLE_DRIVE_API_BASE_URL", api_base_default);
        request_to_stdout(
            api_base ~ api_path ~ build_query(query_pairs),
            http_method(method.http_method),
            token,
            body,
            body_path.length == 0 ? "" : "application/json"
        );
        return 0;
    } catch (Exception error) {
        if (error.msg.length != 0) stderr.writeln(error.msg);
        return 2;
    }
}
