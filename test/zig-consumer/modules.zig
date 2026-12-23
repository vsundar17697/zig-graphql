//! A signed-in GraphQL endpoint with no database, from this package's general
//! modules alone: what each is worth to a program that wants nothing else.
const std = @import("std");
const graphql = @import("graphql");
const graphql_types = @import("graphql_types");
const http_client = @import("http_client");
const http_transport = @import("http_transport");
const json_numbers = @import("json_numbers");
const jwt = @import("jwt");
const ttl_cache = @import("ttl_cache");

const Dispatcher = http_transport.Dispatcher;
const signer: jwt.Config = .{ .key = "a-shared-key-of-at-least-32-bytes", .issuer = "consumer", .audience = "modules" };

const sdl = "type Query { whoami(as: Style): String } enum Style { PLAIN }";

const Service = struct {
    types: graphql_types.TypeSystem,
    io: std.Io,
    gpa: std.mem.Allocator,
    queue: Dispatcher.Queue,
    dispatcher: Dispatcher = undefined,
    answers: ttl_cache.Cache,
    executed: std.atomic.Value(u32) = .init(0),
    active: std.atomic.Value(u64) = .init(0),
    timeouts: std.atomic.Value(u64) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),

    fn accept(self: *Service, listener: *std.Io.net.Server) void {
        const stream = listener.accept(self.io) catch return;
        if (!self.dispatcher.admit(self.io, stream)) stream.close(self.io);
    }

    fn work(self: *Service) void {
        while (true) {
            var conn = self.queue.getOne(self.io) catch return;
            conn.served += 1;
            const kept = self.serve(&conn) catch false;
            if (kept) self.dispatcher.park(self.io, conn) else self.dispatcher.finish(self.io, conn);
        }
    }

    fn serve(self: *Service, conn: *Dispatcher.Conn) !bool {
        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [4096]u8 = undefined;
        var reader: http_transport.DeadlineReader = .init(self.io, conn.stream, &read_buffer);
        var writer: http_transport.DeadlineWriter = .init(self.io, conn.stream.socket.handle, &write_buffer, 5000);
        reader.begin(5000);
        writer.begin();
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        if (!http_transport.wellFormed(request.head_buffer)) return error.BadRequest;

        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var headers = request.iterateHeaders();
        const token = while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization") and std.mem.startsWith(u8, header.value, "Bearer "))
                break try a.dupe(u8, header.value["Bearer ".len..]);
        } else "";
        const claims = jwt.verify(a, signer, token, std.Io.Clock.real.now(self.io).toSeconds()) catch {
            try request.respond("{}", .{ .status = .unauthorized });
            return true;
        };

        const text = try (try request.readerExpectContinue(&.{})).allocRemaining(a, .limited(4096));
        var hash: ttl_cache.Key = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &hash, .{});
        const now_ms = std.Io.Clock.awake.now(self.io).toMilliseconds();
        const answer = try self.answers.get(self.io, a, hash, now_ms) orelse blk: {
            const document = try graphql.parse(a, text);
            const operation = graphql_types.prepare(a, &document, null, null, &self.types) catch {
                try request.respond("{}", .{ .status = .bad_request });
                return true;
            };
            const field = operation.root_fields[0];
            var out: std.Io.Writer.Allocating = .init(a);
            if (std.mem.eql(u8, field.name, "whoami"))
                try out.writer.print("{{\"{s}\":\"{s}\"}}", .{ field.responseKey(), try jwt.stringField(claims, "sub") })
            else
                try std.json.Stringify.value(try graphql_types.executeIntrospection(a, &self.types, operation.root_fields), .{}, &out.writer);
            _ = self.executed.fetchAdd(1, .monotonic);
            self.answers.put(self.io, hash, out.written(), now_ms + 60_000);
            break :blk out.written();
        };
        try request.respond(answer, .{});
        return true;
    }
};

fn sign(a: std.mem.Allocator, payload: []const u8) ![]const u8 {
    const encoder = std.base64.url_safe_no_pad.Encoder;
    const header = "{\"alg\":\"HS256\"}";
    const signed = try std.fmt.allocPrint(a, "{s}.{s}", .{
        encoder.encode(try a.alloc(u8, encoder.calcSize(header.len)), header),
        encoder.encode(try a.alloc(u8, encoder.calcSize(payload.len)), payload),
    });
    const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, signed, signer.key);
    var encoded: [encoder.calcSize(mac.len)]u8 = undefined;
    return std.fmt.allocPrint(a, "{s}.{s}", .{ signed, encoder.encode(&encoded, &mac) });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    var held: [4]Dispatcher.Conn = undefined;
    var service: Service = .{ .types = try graphql_types.readSdl(a, sdl), .io = io, .gpa = init.gpa, .queue = .init(&held), .answers = .{ .gpa = init.gpa } };
    defer service.answers.deinit();
    service.dispatcher = try .init(init.gpa, &service.queue, held.len, 5000, 5000, .{
        .active = &service.active,
        .read_timeouts = &service.timeouts,
    });
    defer service.dispatcher.deinit();
    var listener = try http_transport.listen(try .parse("127.0.0.1", 0));
    defer listener.deinit(io);
    const held_loop = try std.Thread.spawn(.{}, Dispatcher.run, .{ &service.dispatcher, io, &service.stopping });
    const worker = try std.Thread.spawn(.{}, Service.work, .{&service});
    defer {
        service.stopping.store(true, .release);
        held_loop.join();
        service.queue.close(io);
        worker.join();
    }

    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/", .{listener.socket.address.getPort()});
    if (!http_client.secure(url) or http_client.secure("http://example.com/")) return error.WrongAnswer;
    const good = try std.fmt.allocPrint(a, "Bearer {s}", .{try sign(a,
        \\{"iss":"consumer","aud":"modules","sub":"alice","exp":4102444800}
    )});
    const whoami = "{ me: whoami(as: PLAIN) }";
    for ([_]struct { authorization: []const u8 = "", query: []const u8 = whoami, status: std.http.Status = .ok, body: []const u8 = "{}" }{
        .{ .authorization = good, .body = "{\"me\":\"alice\"}" },
        // From the cache.
        .{ .authorization = good, .body = "{\"me\":\"alice\"}" },
        .{ .authorization = good, .query = "{ __type(name: \"Style\") { kind } }", .body = "{\"__type\":{\"kind\":\"ENUM\"}}" },
        .{ .authorization = good, .query = "{ whoami(as: LOUD) }", .status = .bad_request },
        .{ .authorization = "Bearer nobody", .status = .unauthorized },
    }) |case| {
        const accepting = try std.Thread.spawn(.{}, Service.accept, .{ &service, &listener });
        const answer = try http_client.fetch(io, a, .{
            .url = url,
            .payload = case.query,
            .headers = &.{.{ .name = "authorization", .value = case.authorization }},
        });
        accepting.join();
        if (answer.status != case.status or !std.mem.eql(u8, answer.body, case.body)) {
            std.debug.print("{s}: {d} {s}\n", .{ case.query, @backingInt(answer.status), answer.body });
            return error.WrongAnswer;
        }
    }
    if (service.executed.load(.monotonic) != 2) return error.WrongAnswer;
    if (json_numbers.fitsDouble("0.12345678901234567890")) return error.WrongAnswer;
    std.debug.print("modules: ok\n", .{});
}
