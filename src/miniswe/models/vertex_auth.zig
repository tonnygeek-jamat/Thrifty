//! Credencial nativa de Vertex AI: service account JSON → token OAuth2.
//!
//! Flujo «JWT bearer» de Google (RFC 7523), el mismo que usa test_srt con
//! `gcp_auth`: un JWT RS256 firmado con la clave privada del service account
//! se cambia en `token_uri` por un access token de una hora con el scope
//! `cloud-platform`. Todo con la stdlib de Zig (sin openssl ni gcloud):
//! PEM/DER PKCS#8 → (n, d) → firma PKCS#1 v1.5 con SHA-256 (`std.crypto.ff`).
//!
//! El token se guarda en memoria por proceso y se renueva 5 minutos antes de
//! vencer. Los modelos lo piden en cada request (authHeaders), así que una
//! sesión larga nunca manda uno vencido.
//!
//! Variables (las mismas que test_srt):
//!   VERTEX_CREDENTIALS | GOOGLE_APPLICATION_CREDENTIALS → ruta del JSON.
//!     Si no existe, se busca `vertex-service-account.json` en el directorio
//!     de config global de Thrifty (THRIFTY_VERTEX_DEFAULT_CREDENTIALS, que
//!     fija el binario al arrancar).
//!   VERTEX_PROJECT_ID | GCP_PROJECT_ID → proyecto (default: el del JSON).
//!   VERTEX_LOCATION → región (default `global`: Gemini 4 sólo está ahí).
//!   VERTEX_API_BASE → endpoint OpenAI-compatible completo (tests/proxy).
//!   VERTEX_TOKEN_URL → endpoint del token (default: `token_uri` del JSON).
const std = @import("std");
const EnvMap = std.process.Environ.Map;
const fsutil = @import("../fsutil.zig");
const httpclient = @import("../httpclient.zig");

pub const scope = "https://www.googleapis.com/auth/cloud-platform";
pub const default_location = "global";
pub const default_token_url = "https://oauth2.googleapis.com/token";
/// Nombre del JSON dentro del directorio de config global de Thrifty.
pub const default_credentials_file = "vertex-service-account.json";

/// Renovar con este margen (s) antes del vencimiento declarado.
const refresh_margin_s: i64 = 300;

pub const Error = error{
    VertexCredentialsMissing,
    VertexCredentialsInvalid,
    VertexKeyInvalid,
    VertexTokenRequestFailed,
};

pub const ServiceAccount = struct {
    client_email: []const u8,
    private_key_pem: []const u8,
    project_id: []const u8,
    token_uri: []const u8,
};

// ---------- configuración ----------

fn nonEmpty(env: *const EnvMap, key: []const u8) ?[]const u8 {
    const v = env.get(key) orelse return null;
    const t = std.mem.trim(u8, v, " \t\r\n");
    return if (t.len == 0) null else t;
}

/// Ruta del service account JSON, o null si no hay ninguna configurada.
pub fn credentialsPath(env: *const EnvMap) ?[]const u8 {
    if (nonEmpty(env, "VERTEX_CREDENTIALS")) |p| return p;
    if (nonEmpty(env, "GOOGLE_APPLICATION_CREDENTIALS")) |p| return p;
    return nonEmpty(env, "THRIFTY_VERTEX_DEFAULT_CREDENTIALS");
}

pub fn location(env: *const EnvMap) []const u8 {
    return nonEmpty(env, "VERTEX_LOCATION") orelse default_location;
}

/// Base OpenAI-compatible (SIN /chat/completions) del proyecto y la región.
pub fn openapiBase(alloc: std.mem.Allocator, project_id: []const u8, loc: []const u8) ![]const u8 {
    if (std.mem.eql(u8, loc, "global")) {
        return std.fmt.allocPrint(alloc, "https://aiplatform.googleapis.com/v1/projects/{s}/locations/global/endpoints/openapi", .{project_id});
    }
    return std.fmt.allocPrint(alloc, "https://{s}-aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/endpoints/openapi", .{ loc, project_id, loc });
}

/// Lee y valida el JSON del service account (las cadenas quedan en `alloc`).
pub fn loadServiceAccount(alloc: std.mem.Allocator, path: []const u8) !ServiceAccount {
    const raw = fsutil.readFileAlloc(alloc, path) catch return error.VertexCredentialsMissing;
    return parseServiceAccount(alloc, raw);
}

pub fn parseServiceAccount(alloc: std.mem.Allocator, raw: []const u8) !ServiceAccount {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{}) catch return error.VertexCredentialsInvalid;
    if (parsed != .object) return error.VertexCredentialsInvalid;
    const o = parsed.object;
    const field = struct {
        fn get(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
            const v = obj.get(key) orelse return null;
            return if (v == .string and v.string.len > 0) v.string else null;
        }
    }.get;
    if (field(o, "type")) |t| {
        if (!std.mem.eql(u8, t, "service_account")) return error.VertexCredentialsInvalid;
    }
    return .{
        .client_email = field(o, "client_email") orelse return error.VertexCredentialsInvalid,
        .private_key_pem = field(o, "private_key") orelse return error.VertexCredentialsInvalid,
        .project_id = field(o, "project_id") orelse "",
        .token_uri = field(o, "token_uri") orelse default_token_url,
    };
}

/// Proyecto efectivo: env > `project_id` del JSON.
pub fn projectId(env: *const EnvMap, sa_project: []const u8) []const u8 {
    if (nonEmpty(env, "VERTEX_PROJECT_ID")) |p| return p;
    if (nonEmpty(env, "GCP_PROJECT_ID")) |p| return p;
    return sa_project;
}

/// Base de la ruta `vertex` para provider_routes, que no tiene allocator:
/// VERTEX_API_BASE tal cual, o el endpoint del proyecto (env o `project_id`
/// del JSON) y la región. Cada combinación distinta se calcula una vez y queda
/// interna al proceso (nunca se libera), así el slice devuelto no caduca.
/// null = no hay proyecto (sin JSON legible ni VERTEX_PROJECT_ID).
pub fn routeBase(env: *const EnvMap) ?[]const u8 {
    if (nonEmpty(env, "VERTEX_API_BASE")) |b| return b;
    const path = credentialsPath(env) orelse "";
    const project_env = nonEmpty(env, "VERTEX_PROJECT_ID") orelse nonEmpty(env, "GCP_PROJECT_ID") orelse "";
    const loc = location(env);
    if (path.len == 0 and project_env.len == 0) return null;

    var key_buf: [2048]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "{s}\x00{s}\x00{s}", .{ path, project_env, loc }) catch return null;
    while (!base_mutex.tryLock()) std.atomic.spinLoopHint();
    defer base_mutex.unlock();
    for (base_entries.items) |e| {
        if (std.mem.eql(u8, e.key, key)) return e.base;
    }
    const gpa = std.heap.smp_allocator;
    const project = if (project_env.len > 0) project_env else blk: {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const sa = loadServiceAccount(arena_state.allocator(), path) catch return null;
        if (sa.project_id.len == 0) return null;
        break :blk gpa.dupe(u8, sa.project_id) catch return null;
    };
    const base = openapiBase(gpa, project, loc) catch return null;
    const owned_key = gpa.dupe(u8, key) catch return null;
    base_entries.append(gpa, .{ .key = owned_key, .base = base }) catch return null;
    return base;
}

const BaseEntry = struct { key: []const u8, base: []const u8 };
var base_mutex: std.atomic.Mutex = .unlocked;
var base_entries: std.ArrayList(BaseEntry) = .empty;

// ---------- RSA: PEM/DER → clave → firma PKCS#1 v1.5 SHA-256 ----------

const max_modulus_bits = 4096;
const Modulus = std.crypto.ff.Modulus(max_modulus_bits);
const Fe = Modulus.Fe;

pub const PrivateKey = struct {
    /// Big-endian sin ceros a la izquierda.
    modulus: []const u8,
    private_exponent: []const u8,
};

/// PEM («PRIVATE KEY» PKCS#8 o «RSA PRIVATE KEY» PKCS#1) → DER.
pub fn pemToDer(alloc: std.mem.Allocator, pem: []const u8) ![]u8 {
    const begin = std.mem.indexOf(u8, pem, "-----BEGIN ") orelse return error.VertexKeyInvalid;
    const header_end = std.mem.indexOfPos(u8, pem, begin + 11, "-----") orelse return error.VertexKeyInvalid;
    const body_start = header_end + 5;
    const end = std.mem.indexOfPos(u8, pem, body_start, "-----END ") orelse return error.VertexKeyInvalid;
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const b64 = pem[body_start..end];
    const out = try alloc.alloc(u8, decoder.calcSizeUpperBound(b64.len));
    const n = decoder.decode(out, b64) catch return error.VertexKeyInvalid;
    return out[0..n];
}

const Tlv = struct { tag: u8, value: []const u8, next: usize };

fn readTlv(der: []const u8, at: usize) !Tlv {
    if (at + 2 > der.len) return error.VertexKeyInvalid;
    const tag = der[at];
    var i = at + 1;
    const first = der[i];
    i += 1;
    var len: usize = 0;
    if (first & 0x80 == 0) {
        len = first;
    } else {
        const n = first & 0x7f;
        if (n == 0 or n > 4 or i + n > der.len) return error.VertexKeyInvalid;
        for (der[i .. i + n]) |b| len = (len << 8) | b;
        i += n;
    }
    if (i + len > der.len) return error.VertexKeyInvalid;
    return .{ .tag = tag, .value = der[i .. i + len], .next = i + len };
}

fn stripLeadingZeros(v: []const u8) []const u8 {
    var i: usize = 0;
    while (i + 1 < v.len and v[i] == 0) : (i += 1) {}
    return v[i..];
}

/// RSAPrivateKey (PKCS#1): SEQUENCE { version, n, e, d, ... }.
fn parsePkcs1(der: []const u8) !PrivateKey {
    const seq = try readTlv(der, 0);
    if (seq.tag != 0x30) return error.VertexKeyInvalid;
    const body = seq.value;
    const version = try readTlv(body, 0);
    if (version.tag != 0x02) return error.VertexKeyInvalid;
    const n = try readTlv(body, version.next);
    if (n.tag != 0x02) return error.VertexKeyInvalid;
    const e = try readTlv(body, n.next);
    if (e.tag != 0x02) return error.VertexKeyInvalid;
    const d = try readTlv(body, e.next);
    if (d.tag != 0x02) return error.VertexKeyInvalid;
    return .{ .modulus = stripLeadingZeros(n.value), .private_exponent = stripLeadingZeros(d.value) };
}

/// DER de PKCS#8 (PrivateKeyInfo, lo que trae el JSON de Google) o PKCS#1.
pub fn parsePrivateKeyDer(der: []const u8) !PrivateKey {
    const seq = try readTlv(der, 0);
    if (seq.tag != 0x30) return error.VertexKeyInvalid;
    const body = seq.value;
    const version = try readTlv(body, 0);
    if (version.tag != 0x02) return error.VertexKeyInvalid;
    const second = try readTlv(body, version.next);
    // PKCS#8: SEQUENCE { version, AlgorithmIdentifier, OCTET STRING(RSAPrivateKey) }.
    if (second.tag == 0x30) {
        const octets = try readTlv(body, second.next);
        if (octets.tag != 0x04) return error.VertexKeyInvalid;
        return parsePkcs1(octets.value);
    }
    return parsePkcs1(der);
}

/// DigestInfo DER de SHA-256 (RFC 8017 §9.2, nota 1).
const sha256_digest_info_prefix = [_]u8{ 0x30, 0x31, 0x30, 0x0d, 0x06, 0x09, 0x60, 0x86, 0x48, 0x01, 0x65, 0x03, 0x04, 0x02, 0x01, 0x05, 0x00, 0x04, 0x20 };

/// RSASSA-PKCS1-v1_5 con SHA-256. Devuelve la firma (longitud del módulo).
pub fn signRs256(alloc: std.mem.Allocator, key: PrivateKey, msg: []const u8) ![]u8 {
    const k = key.modulus.len;
    const t_len = sha256_digest_info_prefix.len + 32;
    if (k < t_len + 11 or k * 8 > max_modulus_bits) return error.VertexKeyInvalid;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(msg, &digest, .{});
    // EM = 0x00 || 0x01 || PS (0xff…) || 0x00 || DigestInfo.
    const em = try alloc.alloc(u8, k);
    defer alloc.free(em);
    em[0] = 0x00;
    em[1] = 0x01;
    const ps_end = k - t_len - 1;
    @memset(em[2..ps_end], 0xff);
    em[ps_end] = 0x00;
    @memcpy(em[ps_end + 1 ..][0..sha256_digest_info_prefix.len], &sha256_digest_info_prefix);
    @memcpy(em[k - 32 ..], &digest);

    const n = Modulus.fromBytes(key.modulus, .big) catch return error.VertexKeyInvalid;
    const m = Fe.fromBytes(n, em, .big) catch return error.VertexKeyInvalid;
    // Exponente secreto: la variante de tiempo constante.
    const s = n.powWithEncodedExponent(m, key.private_exponent, .big) catch return error.VertexKeyInvalid;
    const out = try alloc.alloc(u8, k);
    s.toBytes(out, .big) catch return error.VertexKeyInvalid;
    return out;
}

fn b64url(alloc: std.mem.Allocator, data: []const u8) ![]u8 {
    const enc = std.base64.url_safe_no_pad.Encoder;
    const out = try alloc.alloc(u8, enc.calcSize(data.len));
    _ = enc.encode(out, data);
    return out;
}

/// JWT RS256 firmado para el intercambio por token (iat = now, exp = +1 h).
pub fn signedJwt(alloc: std.mem.Allocator, sa: ServiceAccount, now_s: i64) ![]u8 {
    const header = try b64url(alloc, "{\"alg\":\"RS256\",\"typ\":\"JWT\"}");
    defer alloc.free(header);
    const claims_json = try std.json.Stringify.valueAlloc(alloc, .{
        .iss = sa.client_email,
        .scope = scope,
        .aud = sa.token_uri,
        .iat = now_s,
        .exp = now_s + 3600,
    }, .{});
    defer alloc.free(claims_json);
    const claims = try b64url(alloc, claims_json);
    defer alloc.free(claims);
    const unsigned = try std.fmt.allocPrint(alloc, "{s}.{s}", .{ header, claims });
    defer alloc.free(unsigned);

    const der = try pemToDer(alloc, sa.private_key_pem);
    defer {
        @memset(der, 0);
        alloc.free(der);
    }
    const key = try parsePrivateKeyDer(der);
    const sig = try signRs256(alloc, key, unsigned);
    defer alloc.free(sig);
    const sig_b64 = try b64url(alloc, sig);
    defer alloc.free(sig_b64);
    return std.fmt.allocPrint(alloc, "{s}.{s}", .{ unsigned, sig_b64 });
}

// ---------- token (cache de proceso) ----------

/// Transporte del POST al endpoint del token (los tests lo sustituyen).
pub const TokenPost = *const fn (alloc: std.mem.Allocator, url: []const u8, body: []const u8) anyerror!httpclient.Response;

fn realTokenPost(alloc: std.mem.Allocator, url: []const u8, body: []const u8) anyerror!httpclient.Response {
    return httpclient.post(alloc, url, body, .{ .timeout_seconds = 30, .idle_timeout_seconds = 30 });
}

pub var token_post: TokenPost = realTokenPost;

const Cache = struct {
    /// Mutex bloqueante (std.Io.Mutex): mientras un hilo pide el token OAuth
    /// por HTTPS, cualquier otro hilo duerme sin consumir CPU y reusa el token
    /// recién cacheado al despertar.
    mutex: std.Io.Mutex = .init,
    /// Ruta completa del JSON con la que se obtuvo el token (sin truncar).
    path_owned: ?[]u8 = null,
    token_buf: [4096]u8 = undefined,
    token_len: usize = 0,
    expires_at: i64 = 0,
    /// Último fallo, para el aviso del modelo.
    err_buf: [512]u8 = undefined,
    err_len: usize = 0,
};

var cache: Cache = .{};

fn nowSeconds() i64 {
    return @intFromFloat(fsutil.nowF64());
}

/// Motivo del último fallo de `accessToken` ("" si no hubo).
pub fn lastError(buf: []u8) []const u8 {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    const n = @min(buf.len, cache.err_len);
    @memcpy(buf[0..n], cache.err_buf[0..n]);
    return buf[0..n];
}

fn setError(comptime fmt: []const u8, args: anytype) void {
    var w: std.Io.Writer = .fixed(&cache.err_buf);
    w.print(fmt, args) catch {};
    cache.err_len = w.end;
}

/// Olvida el token en memoria (tests; o tras un 401 de Vertex).
pub fn invalidate() void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    if (cache.path_owned) |old| {
        std.heap.smp_allocator.free(old);
        cache.path_owned = null;
    }
    cache.token_len = 0;
    cache.expires_at = 0;
}

/// Access token vigente para el service account de `path`, copiado en
/// `alloc`. Lo pide a Google si no hay uno en memoria o está por vencer.
pub fn accessToken(alloc: std.mem.Allocator, env: *const EnvMap) ![]const u8 {
    const path = credentialsPath(env) orelse return error.VertexCredentialsMissing;
    var threaded: std.Io.Threaded = .init_single_threaded;
    const io = threaded.io();
    cache.mutex.lockUncancelable(io);
    defer cache.mutex.unlock(io);
    const now = nowSeconds();
    if (cache.token_len > 0 and now + refresh_margin_s < cache.expires_at and
        cache.path_owned != null and std.mem.eql(u8, cache.path_owned.?, path))
    {
        return alloc.dupe(u8, cache.token_buf[0..cache.token_len]);
    }

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sa = loadServiceAccount(arena, path) catch |err| {
        setError("no se pudo leer el service account {s}: {s}", .{ path, @errorName(err) });
        return err;
    };
    const jwt = signedJwt(arena, sa, now) catch |err| {
        setError("no se pudo firmar el JWT con la clave de {s}: {s}", .{ sa.client_email, @errorName(err) });
        return err;
    };
    const token_url = nonEmpty(env, "VERTEX_TOKEN_URL") orelse sa.token_uri;
    const body = try std.json.Stringify.valueAlloc(arena, .{
        .grant_type = "urn:ietf:params:oauth:grant-type:jwt-bearer",
        .assertion = jwt,
    }, .{});
    const resp = token_post(arena, token_url, body) catch |err| {
        setError("sin conexión con {s}: {s}", .{ token_url, @errorName(err) });
        return error.VertexTokenRequestFailed;
    };
    if (resp.status != 200) {
        setError("{s} devolvió HTTP {d}: {s}", .{ token_url, resp.status, resp.body[0..@min(resp.body.len, 300)] });
        return error.VertexTokenRequestFailed;
    }
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, resp.body, .{}) catch {
        setError("respuesta del token ilegible", .{});
        return error.VertexTokenRequestFailed;
    };
    const tok = if (parsed == .object) parsed.object.get("access_token") else null;
    if (tok == null or tok.? != .string or tok.?.string.len == 0 or tok.?.string.len > cache.token_buf.len) {
        setError("respuesta del token sin access_token", .{});
        return error.VertexTokenRequestFailed;
    }
    const expires_in: i64 = blk: {
        const v = parsed.object.get("expires_in") orelse break :blk 3600;
        break :blk switch (v) {
            .integer => |i| i,
            .float => |f| @intFromFloat(f),
            else => 3600,
        };
    };
    const token = tok.?.string;
    const duped_path = try std.heap.smp_allocator.dupe(u8, path);
    if (cache.path_owned) |old| std.heap.smp_allocator.free(old);
    cache.path_owned = duped_path;
    @memcpy(cache.token_buf[0..token.len], token);
    cache.token_len = token.len;
    cache.expires_at = now + expires_in;
    cache.err_len = 0;
    return alloc.dupe(u8, token);
}

// ---------- tests ----------

/// Clave RSA-1024 DESECHABLE generada solo para este test
/// (`openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:1024`). No
/// pertenece a ninguna cuenta. La firma esperada salió de
/// `openssl dgst -sha256 -sign` sobre el mismo mensaje.
const test_key_pkcs8 =
    \\-----BEGIN PRIVATE KEY-----
    \\MIICdgIBADANBgkqhkiG9w0BAQEFAASCAmAwggJcAgEAAoGBANfXKlhao/4SdUbT
    \\0rMWoL1Zp3KFbmxq+gQmZro+Mz/wkaYNqTireEDw1GRX6vs727HLXB5ioWYaRgmX
    \\yVXhQsC5dCBnNA18bSBqvBZ04tL4fDoNlCFEv1ag/fXtdZB952+jhQjS0U2azt3o
    \\vN6dDrXAgwRtZ1YuQTV7DFS1InflAgMBAAECgYEAxv6jFc6Lf4V5BpHooiBsleaA
    \\kP8f7Wk7lHPrJi6OhZbAUb4qlArS1dyzlMfR50sqo+L/zSvV7hKvG80LXNhP9zl7
    \\lRnz6XBvV1VlUxUtoS1lsk9g6Ex5dTHeEgjsQZaDnstd1pxI4nYSc3tPiJHmtxfl
    \\GFDpIy4p6sBN+9BDPYECQQD3qeRtBxujeOS72dppW2j2Pveca2bTGY5PMcJdirHK
    \\pCCqbzX77XyFn8x6hqGx0iZQVS3ADKw4m10BHemh4hVVAkEA3xsN5igD/P98u53x
    \\VHnweV4qDvxYIDUiUmkvrU/F4sl3s7mczUhnwAtclcen/tKIYIKkkD/LFhsm8TAD
    \\UDLYUQJATP81tCvMjPMt8bUWMUEpDb2fz7KYYjMEylxG+DwBcGW8fiBbITrBRu3a
    \\bZFjvdv+62S/94A5HtQ2gv1gwGKAjQJAFa6KZkCjSpYFqDIMPvpuvUzCZ5xscAzZ
    \\3gps4Lns8EJGCMhUDbsoogg4ojG6CNCrAj4QAhjBAs/2s9/HoqaeUQJAc/IrCvhc
    \\MMcF9YRuflFHZCp2WYVXoBjv53jgRluEqHEZofTkYfXQKKboE/AdrR7hw7fbtTT3
    \\BK40bUJ97lVl3w==
    \\-----END PRIVATE KEY-----
;

const test_key_pkcs1 =
    \\-----BEGIN RSA PRIVATE KEY-----
    \\MIICXAIBAAKBgQDX1ypYWqP+EnVG09KzFqC9WadyhW5savoEJma6PjM/8JGmDak4
    \\q3hA8NRkV+r7O9uxy1weYqFmGkYJl8lV4ULAuXQgZzQNfG0garwWdOLS+Hw6DZQh
    \\RL9WoP317XWQfedvo4UI0tFNms7d6LzenQ61wIMEbWdWLkE1ewxUtSJ35QIDAQAB
    \\AoGBAMb+oxXOi3+FeQaR6KIgbJXmgJD/H+1pO5Rz6yYujoWWwFG+KpQK0tXcs5TH
    \\0edLKqPi/80r1e4SrxvNC1zYT/c5e5UZ8+lwb1dVZVMVLaEtZbJPYOhMeXUx3hII
    \\7EGWg57LXdacSOJ2EnN7T4iR5rcX5RhQ6SMuKerATfvQQz2BAkEA96nkbQcbo3jk
    \\u9naaVto9j73nGtm0xmOTzHCXYqxyqQgqm81++18hZ/MeoahsdImUFUtwAysOJtd
    \\AR3poeIVVQJBAN8bDeYoA/z/fLud8VR58HleKg78WCA1IlJpL61PxeLJd7O5nM1I
    \\Z8ALXJXHp/7SiGCCpJA/yxYbJvEwA1Ay2FECQEz/NbQrzIzzLfG1FjFBKQ29n8+y
    \\mGIzBMpcRvg8AXBlvH4gWyE6wUbt2m2RY73b/utkv/eAOR7UNoL9YMBigI0CQBWu
    \\imZAo0qWBagyDD76br1MwmecbHAM2d4KbOC57PBCRgjIVA27KKIIOKIxugjQqwI+
    \\EAIYwQLP9rPfx6KmnlECQHPyKwr4XDDHBfWEbn5RR2QqdlmFV6AY7+d44EZbhKhx
    \\GaH05GH10Cim6BPwHa0e4cO327U09wSuNG1Cfe5VZd8=
    \\-----END RSA PRIVATE KEY-----
;

const test_msg = "eyJhbGciOiJSUzI1NiJ9.eyJ0ZXN0Ijp0cnVlfQ";
const test_sig_hex = "49706121c7d2ed64ef2ad9a09e43ff11ca0242b4f01995ed1a7029705936e098c7ffa85da34d56bc2609ce5b8cc45fbb56d6e345b056f6821ea27f925f974c23c8757da4d96cdb1d7dd3e3ba98aaa49aae2121a57b70d3419a57b96049281d12ae60cc1d9726d8944acca277bbeab902ead9d94023c0f28da222f1c0da9ffd92";

test "vertex_auth: la firma RS256 coincide byte a byte con openssl (PKCS#8 y PKCS#1)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var expected: [128]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, test_sig_hex);
    for ([_][]const u8{ test_key_pkcs8, test_key_pkcs1 }) |pem| {
        const der = try pemToDer(a, pem);
        const key = try parsePrivateKeyDer(der);
        try std.testing.expectEqual(@as(usize, 128), key.modulus.len);
        const sig = try signRs256(a, key, test_msg);
        try std.testing.expectEqualSlices(u8, &expected, sig);
    }
}

test "vertex_auth: el JSON del service account y su clave con \\n escapados" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const json = try std.json.Stringify.valueAlloc(a, .{
        .type = "service_account",
        .project_id = "proj-x",
        .private_key = test_key_pkcs8,
        .client_email = "bot@proj-x.iam.gserviceaccount.com",
        .token_uri = "https://oauth2.googleapis.com/token",
    }, .{});
    const sa = try parseServiceAccount(a, json);
    try std.testing.expectEqualStrings("proj-x", sa.project_id);
    try std.testing.expectEqualStrings("bot@proj-x.iam.gserviceaccount.com", sa.client_email);
    const jwt = try signedJwt(a, sa, 1_700_000_000);
    // header.claims.firma, la firma de 128 bytes en base64url sin relleno.
    var parts = std.mem.splitScalar(u8, jwt, '.');
    _ = parts.next().?;
    const claims_b64 = parts.next().?;
    const sig_b64 = parts.next().?;
    try std.testing.expect(parts.next() == null);
    try std.testing.expectEqual(@as(usize, 171), sig_b64.len);
    const dec = std.base64.url_safe_no_pad.Decoder;
    const claims = try a.alloc(u8, try dec.calcSizeForSlice(claims_b64));
    try dec.decode(claims, claims_b64);
    try std.testing.expect(std.mem.indexOf(u8, claims, "\"scope\":\"https://www.googleapis.com/auth/cloud-platform\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claims, "\"exp\":1700003600") != null);

    try std.testing.expectError(error.VertexCredentialsInvalid, parseServiceAccount(a, "{\"type\":\"authorized_user\"}"));
    try std.testing.expectError(error.VertexCredentialsInvalid, parseServiceAccount(a, "[]"));
}

test "vertex_auth: endpoint por región y precedencia de variables" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "https://aiplatform.googleapis.com/v1/projects/p1/locations/global/endpoints/openapi",
        try openapiBase(a, "p1", "global"),
    );
    try std.testing.expectEqualStrings(
        "https://us-central1-aiplatform.googleapis.com/v1/projects/p1/locations/us-central1/endpoints/openapi",
        try openapiBase(a, "p1", "us-central1"),
    );
    var env = EnvMap.init(a);
    try std.testing.expect(credentialsPath(&env) == null);
    try env.put("THRIFTY_VERTEX_DEFAULT_CREDENTIALS", "/cfg/vertex-service-account.json");
    try std.testing.expectEqualStrings("/cfg/vertex-service-account.json", credentialsPath(&env).?);
    try env.put("GOOGLE_APPLICATION_CREDENTIALS", "/gac.json");
    try std.testing.expectEqualStrings("/gac.json", credentialsPath(&env).?);
    try env.put("VERTEX_CREDENTIALS", "/vx.json");
    try std.testing.expectEqualStrings("/vx.json", credentialsPath(&env).?);
    try std.testing.expectEqualStrings("global", location(&env));
    try std.testing.expectEqualStrings("from-json", projectId(&env, "from-json"));
    try env.put("GCP_PROJECT_ID", "from-env");
    try std.testing.expectEqualStrings("from-env", projectId(&env, "from-json"));
}

test "vertex_auth: el token se pide una vez, se cachea y se renueva al cambiar el JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    invalidate();
    defer invalidate();

    const Fake = struct {
        var calls: usize = 0;
        var last_body: [8192]u8 = undefined;
        var last_len: usize = 0;
        fn post(alloc: std.mem.Allocator, url: []const u8, body: []const u8) anyerror!httpclient.Response {
            _ = alloc;
            calls += 1;
            try std.testing.expectEqualStrings("https://oauth2.example/token", url);
            last_len = @min(body.len, last_body.len);
            @memcpy(last_body[0..last_len], body[0..last_len]);
            return .{ .status = 200, .body = "{\"access_token\":\"ya29.fake\",\"expires_in\":3599,\"token_type\":\"Bearer\"}" };
        }
    };
    const saved = token_post;
    token_post = Fake.post;
    defer token_post = saved;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sa_json = try std.json.Stringify.valueAlloc(a, .{
        .type = "service_account",
        .project_id = "proj-x",
        .private_key = test_key_pkcs8,
        .client_email = "bot@proj-x.iam.gserviceaccount.com",
        .token_uri = "https://oauth2.example/token",
    }, .{});
    const path1 = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/sa1.json", .{tmp.sub_path[0..]});
    const path2 = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/sa2.json", .{tmp.sub_path[0..]});
    try fsutil.writeFile(a, path1, sa_json);
    try fsutil.writeFile(a, path2, sa_json);

    var env = EnvMap.init(a);
    try env.put("VERTEX_CREDENTIALS", path1);
    try std.testing.expectEqualStrings("ya29.fake", try accessToken(a, &env));
    try std.testing.expectEqualStrings("ya29.fake", try accessToken(a, &env));
    try std.testing.expectEqual(@as(usize, 1), Fake.calls);
    const sent = Fake.last_body[0..Fake.last_len];
    try std.testing.expect(std.mem.indexOf(u8, sent, "urn:ietf:params:oauth:grant-type:jwt-bearer") != null);

    try env.put("VERTEX_CREDENTIALS", path2);
    _ = try accessToken(a, &env);
    try std.testing.expectEqual(@as(usize, 2), Fake.calls);

    // Sin archivo: error claro, sin red.
    invalidate();
    try env.put("VERTEX_CREDENTIALS", "/no/existe.json");
    try std.testing.expectError(error.VertexCredentialsMissing, accessToken(a, &env));
    try std.testing.expectEqual(@as(usize, 2), Fake.calls);
    var buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, lastError(&buf), "/no/existe.json") != null);
}
