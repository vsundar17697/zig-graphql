//! What std's request parser lets through and RFC 9112 does not. Each of these
//! can make a proxy and this server disagree on where a request ends, so that
//! one request's body is read as another request.
const std = @import("std");

/// Whether every line of a request head is well formed: a name that is a
/// token and touches its colon, no stray CR, LF or NUL, and a length in digits.
pub fn wellFormed(head: []const u8) bool {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    if (!clean(lines.first())) return false;
    while (lines.next()) |line| {
        if (line.len == 0) return true;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return false;
        const name = line[0..colon];
        if (name.len == 0 or !clean(line)) return false;
        for (name) |byte| if (!token(byte)) return false;
        if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (value.len == 0) return false;
            // The integer parser would also take a sign and underscores.
            for (value) |byte| if (!std.ascii.isDigit(byte)) return false;
        }
    }
    // No blank line: it was ended by something other than CRLF CRLF.
    return false;
}

fn clean(line: []const u8) bool {
    return std.mem.indexOfAny(u8, line, "\r\n\x00") == null;
}

fn token(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", byte) != null;
}

test "a head is refused where another parser could frame it differently" {
    const start = "POST / HTTP/1.1\r\n";
    for ([_][]const u8{
        start ++ "\r\n",
        start ++ "Host: x\r\nContent-Length: 5\r\n\r\n",
        start ++ "host:x\r\nX-Empty:\r\nx_y: a:b\tc\r\ncontent-length:\t5 \r\n\r\n",
        start ++ "X: caf\xc3\xa9\r\n\r\n",
    }) |head| try std.testing.expect(wellFormed(head));
    for ([_][]const u8{
        start ++ "Content-Length : 5\r\n\r\n",
        start ++ "Content-Length\t: 5\r\n\r\n",
        start ++ "Content-Length 5\r\n\r\n",
        start ++ "Transfer-Encoding : chunked\r\n\r\n",
        start ++ "Content-Length: +5\r\n\r\n",
        start ++ "Content-Length: 1_0\r\n\r\n",
        start ++ "Content-Length:\r\n\r\n",
        start ++ "Content-Length: 5, 5\r\n\r\n",
        start ++ ": 5\r\n\r\n",
        start ++ " X: 5\r\n\r\n",
        start ++ "X: a\nContent-Length: 5\r\n\r\n",
        start ++ "X: a\rContent-Length: 5\r\n\r\n",
        start ++ "X: a\x00b\r\n\r\n",
        "POST /\n HTTP/1.1\r\n\r\n",
        "POST / HTTP/1.1\nHost: x\n\n",
    }) |head| try std.testing.expect(!wellFormed(head));
}
