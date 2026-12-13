const std = @import("std");

pub const Media = enum {
    legacy,
    graphql,
    /// A REST endpoint: the bare data, or a problem.
    endpoint,

    pub fn contentType(self: Media) []const u8 {
        return switch (self) {
            .legacy => "application/json",
            .graphql => "application/graphql-response+json",
            .endpoint => "application/json",
        };
    }
};

const Match = struct {
    specificity: u8 = 0,
    quality: f32 = 0,

    fn consider(self: *Match, specificity: u8, quality: f32) void {
        if (specificity > self.specificity or
            (specificity == self.specificity and quality > self.quality))
            self.* = .{ .specificity = specificity, .quality = quality };
    }
};

pub fn negotiate(request: *const std.http.Server.Request) ?Media {
    var headers = request.iterateHeaders();
    var present = false;
    var legacy: Match = .{};
    var graphql: Match = .{};
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "accept")) continue;
        present = true;
        var ranges = std.mem.splitScalar(u8, header.value, ',');
        while (ranges.next()) |range| {
            var parts = std.mem.splitScalar(u8, range, ';');
            const media = std.mem.trim(u8, parts.first(), " \t");
            const quality = readQuality(&parts) orelse continue;
            if (std.ascii.eqlIgnoreCase(media, Media.legacy.contentType())) {
                legacy.consider(3, quality);
            } else if (std.ascii.eqlIgnoreCase(media, Media.graphql.contentType())) {
                graphql.consider(3, quality);
            } else if (std.ascii.eqlIgnoreCase(media, "application/*") or std.mem.eql(u8, media, "*/*")) {
                const specificity: u8 = if (media[0] == '*') 1 else 2;
                legacy.consider(specificity, quality);
                graphql.consider(specificity, quality);
            }
        }
    }
    if (!present) return .legacy;
    if (graphql.quality == 0 and legacy.quality == 0) return null;
    if (graphql.quality > legacy.quality or
        (graphql.quality == legacy.quality and graphql.specificity >= legacy.specificity and graphql.specificity == 3))
        return .graphql;
    return .legacy;
}

pub fn acceptsGzip(request: *const std.http.Server.Request) bool {
    var headers = request.iterateHeaders();
    var named: ?f32 = null;
    var any: ?f32 = null;
    while (headers.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "accept-encoding")) continue;
        var ranges = std.mem.splitScalar(u8, header.value, ',');
        while (ranges.next()) |range| {
            var parts = std.mem.splitScalar(u8, range, ';');
            const coding = std.mem.trim(u8, parts.first(), " \t");
            const quality = readQuality(&parts) orelse continue;
            if (std.ascii.eqlIgnoreCase(coding, "gzip")) named = quality;
            if (std.mem.eql(u8, coding, "*")) any = quality;
        }
    }
    return (named orelse any orelse 0) > 0;
}

fn readQuality(parts: *std.mem.SplitIterator(u8, .scalar)) ?f32 {
    var quality: f32 = 1;
    var seen_quality = false;
    while (parts.next()) |part| {
        const equals = std.mem.indexOfScalar(u8, part, '=') orelse return null;
        const key = std.mem.trim(u8, part[0..equals], " \t");
        const value = std.mem.trim(u8, part[equals + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(key, "q")) {
            if (seen_quality or value.len == 0 or (value[0] != '0' and value[0] != '1')) return null;
            if (value.len > 1) {
                if (value[1] != '.' or value.len > 5) return null;
                for (value[2..]) |digit| if (!std.ascii.isDigit(digit)) return null;
            }
            quality = std.fmt.parseFloat(f32, value) catch return null;
            if (quality > 1) return null;
            seen_quality = true;
        } else if (!seen_quality) {
            // The representations carry UTF-8 JSON and no other parameters.
            if (!std.ascii.eqlIgnoreCase(key, "charset") or
                (!std.ascii.eqlIgnoreCase(value, "utf-8") and !std.ascii.eqlIgnoreCase(value, "\"utf-8\""))) return null;
        }
    }
    return quality;
}
