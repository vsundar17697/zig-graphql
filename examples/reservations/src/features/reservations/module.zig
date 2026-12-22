//! The reserveSeat command and seatAvailability query, over GraphQL and REST.
//! The command is the only way a member can take a seat: the role has no
//! generated write on any of these tables.

const std = @import("std");
const pg_gql = @import("pg_gql");
const rules = @import("rules.zig");

const engine = pg_gql.engine;
const QueryParam = pg_gql.executor.QueryParam;

pub const module: engine.Module = .{ .id = "reservations", .api = 1, .commands = &.{ .{
    .name = "reserveSeat",
    .arguments = &.{ .{ .name = "seat_id", .type = .Int }, .{ .name = "quantity", .type = .Int } },
    .result = &.{.{ .name = "reservation_id", .type = .Int }},
    .roles = &.{"member"},
    .claims = &.{"x-hasura-user-id"},
    .rest = .{ .path = "/api/v1/reservations", .status = .created, .location = "/api/v1/reservations/{reservation_id}" },
    .run = reserveSeat,
}, .{
    .name = "seatAvailability",
    .arguments = &.{.{ .name = "seat_id", .type = .Int }},
    .result = &.{.{ .name = "available", .type = .Int }},
    .roles = &.{ "member", "viewer" },
    .kind = .query,
    .rest = .{ .method = .GET, .path = "/api/v1/availability" },
    .run = seatAvailability,
}, .{
    .name = "getReservation",
    .arguments = &.{.{ .name = "reservation_id", .type = .Int }},
    .result = &.{ .{ .name = "seat_id", .type = .Int }, .{ .name = "quantity", .type = .Int } },
    .roles = &.{"member"},
    .claims = &.{"x-hasura-user-id"},
    .kind = .query,
    .rest = .{ .method = .GET, .path = "/api/v1/reservations/{reservation_id}", .validator = true },
    .run = getReservation,
}, .{
    .name = "changeReservation",
    .arguments = &.{ .{ .name = "reservation_id", .type = .Int }, .{ .name = "quantity", .type = .Int } },
    .result = &.{.{ .name = "quantity", .type = .Int }},
    .roles = &.{"member"},
    .claims = &.{"x-hasura-user-id"},
    .graphql = false,
    .rest = .{ .method = .PUT, .path = "/api/v1/reservations/{reservation_id}" },
    .run = changeReservation,
} } };

/// Changes how many of a seat a reservation holds, if the caller has seen it
/// as it is now.
fn changeReservation(ctx: *engine.Context) !void {
    const quantity = ctx.int("quantity");
    rules.checkQuantity(quantity) catch return ctx.reject("invalid_quantity");
    const user = ctx.claimInt("x-hasura-user-id") catch return ctx.reject("not_found");
    const id = try number(ctx, ctx.int("reservation_id"));
    // Locked first: a second writer waits, then finds the version moved on.
    var found = try ctx.query(
        "SELECT seat_id, quantity FROM reservation WHERE reservation_id = $1::int AND user_id = $2::int FOR UPDATE",
        &.{ id, try number(ctx, user) },
    );
    defer found.deinit();
    if (found.rows.len == 0) return ctx.reject("not_found");
    const seat = try std.fmt.parseInt(i64, found.rows[0].columns[0].?, 10);
    const held = try std.fmt.parseInt(i64, found.rows[0].columns[1].?, 10);
    try ctx.precondition(.{ .seat_id = seat, .quantity = held });

    var moved = try ctx.query(
        "UPDATE seat SET available = available - $2::int WHERE seat_id = $1::int AND available >= $2::int RETURNING seat_id",
        &.{ try number(ctx, seat), try number(ctx, quantity - held) },
    );
    defer moved.deinit();
    if (moved.rows.len == 0) return ctx.reject("seat_taken");
    var changed = try ctx.query("UPDATE reservation SET quantity = $2::int WHERE reservation_id = $1::int", &.{ id, try number(ctx, quantity) });
    defer changed.deinit();
    try ctx.set("quantity", .{ .integer = quantity });
}

/// Another member's reservation is answered like one that does not exist.
fn getReservation(ctx: *engine.Context) !void {
    const user = ctx.claimInt("x-hasura-user-id") catch return ctx.reject("not_found");
    var found = try ctx.query(
        "SELECT seat_id, quantity FROM reservation WHERE reservation_id = $1::int AND user_id = $2::int",
        &.{ try number(ctx, ctx.int("reservation_id")), try number(ctx, user) },
    );
    defer found.deinit();
    if (found.rows.len == 0) return ctx.reject("not_found");
    try ctx.set("seat_id", .{ .integer = try std.fmt.parseInt(i64, found.rows[0].columns[0].?, 10) });
    try ctx.set("quantity", .{ .integer = try std.fmt.parseInt(i64, found.rows[0].columns[1].?, 10) });
}

fn seatAvailability(ctx: *engine.Context) !void {
    var found = try ctx.query("SELECT available FROM seat WHERE seat_id = $1::int", &.{try number(ctx, ctx.int("seat_id"))});
    defer found.deinit();
    if (found.rows.len == 0) return ctx.reject("unknown_seat");
    try ctx.set("available", .{ .integer = try std.fmt.parseInt(i64, found.rows[0].columns[0].?, 10) });
}

fn number(ctx: *engine.Context, value: i64) !QueryParam {
    return .{ .text = try std.fmt.allocPrint(ctx.arena, "{d}", .{value}) };
}

fn reserveSeat(ctx: *engine.Context) !void {
    const quantity = ctx.int("quantity");
    rules.checkQuantity(quantity) catch return ctx.reject("invalid_quantity");
    const user = ctx.claimInt("x-hasura-user-id") catch return ctx.reject("user_required");
    const seat = try number(ctx, ctx.int("seat_id"));
    const count = try number(ctx, quantity);

    // The row lock makes concurrent callers take turns; the loser sees none left.
    var taken = try ctx.query(
        "UPDATE seat SET available = available - $2::int WHERE seat_id = $1::int AND available >= $2::int RETURNING seat_id",
        &.{ seat, count },
    );
    defer taken.deinit();
    if (taken.rows.len == 0) return ctx.reject("seat_taken");

    var made = try ctx.query(
        "INSERT INTO reservation (seat_id, user_id, quantity) VALUES ($1::int, $2::int, $3::int) RETURNING reservation_id",
        &.{ seat, try number(ctx, user), count },
    );
    defer made.deinit();
    const id = made.rows[0].columns[0].?;
    // Durable with the reservation; whatever delivers it runs after commit.
    var event = try ctx.query(
        "INSERT INTO reservation_event (reservation_id, kind) VALUES ($1::int, 'reserved')",
        &.{.{ .text = id }},
    );
    defer event.deinit();
    try ctx.set("reservation_id", .{ .integer = try std.fmt.parseInt(i64, id, 10) });
}
