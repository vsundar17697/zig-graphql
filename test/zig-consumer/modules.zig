//! A signed-in GraphQL endpoint with no database, from this package's general
//! modules alone: what each is worth to a program that wants nothing else.
const std = @import("std");
const graphql = @import("graphql");
const http_client = @import("http_client");
const http_transport = @import("http_transport");
const json_numbers = @import("json_numbers");
const jwt = @import("jwt");
const ttl_cache = @import("ttl_cache");

const Dispatcher = http_transport.Dispatcher;
const signer: jwt.Config = .{ .key = "a-shared-key-of-at-least-32-bytes", .issuer = "consumer", .audience = "modules" };

const Service = struct {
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
            var out: std.Io.Writer.Allocating = .init(a);
            try out.writer.print("{{\"{s}\":\"{s}\"}}", .{
                document.operations[0].selection_set[0].field.name, try jwt.stringField(claims, "sub"),
            });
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
    var service: Service = .{ .io = io, .gpa = init.gpa, .queue = .init(&held), .answers = .{ .gpa = init.gpa } };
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
    // The second answer is the cache's; the last caller is no one.
    for ([_][]const u8{ good, good, "Bearer nobody" }, [_]std.http.Status{ .ok, .ok, .unauthorized }) |authorization, expected| {
        const accepting = try std.Thread.spawn(.{}, Service.accept, .{ &service, &listener });
        const answer = try http_client.fetch(io, a, .{
            .url = url,
            .payload = "{ whoami }",
            .headers = &.{.{ .name = "authorization", .value = authorization }},
        });
        accepting.join();
        if (answer.status != expected) return error.WrongAnswer;
        if (expected == .ok and !std.mem.eql(u8, answer.body, "{\"whoami\":\"alice\"}")) return error.WrongAnswer;
    }
    if (service.executed.load(.monotonic) != 1) return error.WrongAnswer;
    if (json_numbers.fitsDouble("0.12345678901234567890")) return error.WrongAnswer;
    std.debug.print("modules: ok\n", .{});
}
