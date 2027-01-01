//! End-to-end HTTP behaviour, exercised over real sockets.

const std = @import("std");
const testing = std.testing;
const reverb = @import("reverb");
const harness = @import("harness.zig");

const Harness = harness.Harness;
const Route = harness.Route;

// ---------------------------------------------------------------------------
// Handlers
// ---------------------------------------------------------------------------

fn ping(ctx: *reverb.Context) !void {
    try ctx.STRING("pong");
}

fn echoBody(ctx: *reverb.Context) !void {
    try ctx.STRING(ctx.payload);
}

fn showUser(ctx: *reverb.Context) !void {
    const id = if (ctx.param("id")) |p| p.value else "none";
    try ctx.STRING(id);
}

const routes = [_]Route{
    .{ .method = .GET, .path = "/ping", .handler = ping },
    .{ .method = .POST, .path = "/echo", .handler = echoBody },
    .{ .method = .GET, .path = "/users/:id", .handler = showUser },
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "serves a simple GET" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const response = try h.roundTrip("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    try testing.expectEqualStrings("pong", try harness.body(response));
}

test "serves a POST body back" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const response = try h.roundTrip(
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nhello world",
    );
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    try testing.expectEqualStrings("hello world", try harness.body(response));
}

test "extracts a path parameter" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const response = try h.roundTrip("GET /users/42 HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer allocator.free(response);

    try testing.expectEqualStrings("42", try harness.body(response));
}

// Loom hands the handler exactly what one `read()` returned, so splitting a
// request across packets is Reverb's problem to solve. This is the case that
// `readCompleteHttpRequest` exists for.
test "a request split across packets is reassembled" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    const request = "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 11\r\n\r\nhello world";

    // Split mid-header, so neither piece is a valid request on its own.
    const split_at = 30;
    try conn.writeAll(request[0..split_at]);
    harness.sleepMs(20);
    try conn.writeAll(request[split_at..]);

    const response = try conn.readResponse(allocator);
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    try testing.expectEqualStrings("hello world", try harness.body(response));
}

// The inverse case: one `read()` delivering a header fragment one byte at a
// time. Slow but it covers every possible split point at once.
test "a request delivered one byte at a time is reassembled" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    const request = "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n";
    for (request) |byte| {
        try conn.writeAll(&[_]u8{byte});
    }

    const response = try conn.readResponse(allocator);
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
}

test "a keep-alive connection serves several requests" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    for (0..3) |_| {
        try conn.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
        const response = try conn.readResponse(allocator);
        defer allocator.free(response);

        try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
        try testing.expectEqualStrings("pong", try harness.body(response));
    }
}

test "an unknown route is refused, not crashed on" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const response = try h.roundTrip("GET /nothing-here HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 404), try harness.statusCode(response));
}

// A body larger than `max_body_size` has to be rejected before it is
// buffered, or a single client could exhaust the server's memory.
test "an oversized body is rejected" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const request = try std.fmt.allocPrint(
        allocator,
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: {d}\r\n\r\n",
        .{10 * 1024 * 1024},
    );
    defer allocator.free(request);

    const response = try h.roundTrip(request);
    defer allocator.free(response);

    // 413 is the specific answer; anything in the 4xx range means the
    // request was refused rather than buffered.
    const status = try harness.statusCode(response);
    try testing.expect(status >= 400 and status < 500);
}

test "an oversized header block is rejected" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var request: std.ArrayList(u8) = .empty;
    defer request.deinit(allocator);

    try request.appendSlice(allocator, "GET /ping HTTP/1.1\r\nHost: localhost\r\n");
    // Comfortably past MAX_HEADER_SIZE (16 KiB).
    for (0..1200) |i| {
        var line: [64]u8 = undefined;
        const written = try std.fmt.bufPrint(&line, "X-Pad-{d}: 0123456789abcdef\r\n", .{i});
        try request.appendSlice(allocator, written);
    }
    try request.appendSlice(allocator, "\r\n");

    var conn = try h.connect();
    defer conn.close();
    // The server may refuse and close mid-write, which surfaces as EPIPE.
    conn.writeAll(request.items) catch {};

    const response = try conn.readResponse(allocator);
    defer allocator.free(response);

    // Either an explicit rejection or a closed connection is acceptable;
    // accepting the request and allocating for it is not.
    if (response.len > 0) {
        const status = try harness.statusCode(response);
        try testing.expect(status >= 400 and status < 500);
    }
}

test "malformed requests are refused, not crashed on" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const malformed = [_][]const u8{
        "NOTAMETHOD / HTTP/1.1\r\nHost: localhost\r\n\r\n",
        "GET\r\n\r\n",
        "\r\n\r\n",
        "GET / HTTP/1.1\r\nContent-Length: abc\r\n\r\n",
        "GET / HTTP/1.1\r\nContent-Type:\r\n\r\n",
        "GET / HTTP/1.1\r\nContent-Type: zzz/unknown\r\n\r\n",
        " \r\n\r\n",
        "\x00\x00\x00\x00\r\n\r\n",
    };

    for (malformed) |request| {
        var conn = try h.connect();
        defer conn.close();
        conn.writeAll(request) catch continue;

        const response = try conn.readResponse(allocator);
        defer allocator.free(response);
        // The assertion is implicit: the next iteration only happens if the
        // server is still alive.
    }

    // Still serving after all of that.
    const response = try h.roundTrip("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer allocator.free(response);
    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
}

// A client that opens a connection, sends a partial header and stops is the
// classic slow-loris. Loom's idle timeout is what should reap it; what this
// test pins down is that one such connection does not wedge the loop for
// everyone else.
test "a stalled connection does not block other clients" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var stalled = try h.connect();
    defer stalled.close();
    try stalled.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n");
    // Deliberately no terminator.

    const response = try h.roundTrip("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    try testing.expectEqualStrings("pong", try harness.body(response));
}

test "many concurrent connections are all served" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    // Open every connection before reading any reply, so they are genuinely
    // in flight together rather than being served one after another.
    const count = 16;
    var conns: [count]harness.Connection = undefined;
    var opened: usize = 0;
    defer for (conns[0..opened]) |*c| c.close();

    for (&conns) |*c| {
        c.* = try h.connect();
        opened += 1;
        try c.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    }

    for (conns[0..opened]) |*c| {
        const response = try c.readResponse(allocator);
        defer allocator.free(response);
        try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    }
}

test "the server shuts down cleanly on request" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);

    // Prove it is serving, then stop it and prove `listen` returned.
    const response = try h.roundTrip("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    allocator.free(response);

    // `stop` joins the serve thread; reaching the next line means the event
    // loop returned rather than having to be killed.
    h.stop();
}

// Two requests arriving in a single packet. Loom hands over one read's
// worth of bytes, so after serving the first request Reverb has to notice
// the second is already in hand rather than discarding it and waiting for
// a read that never comes.
test "two pipelined requests in one packet both get answered" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    try conn.writeAll(
        "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n" ++
            "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n",
    );

    const response = try conn.readResponses(allocator, 2);
    defer allocator.free(response);

    try testing.expectEqual(@as(usize, 2), harness.countResponses(response));
    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    // Both bodies came back, so neither request was dropped.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, response, "pong"));
}

// A pipelined pair where the bodies differ, so a response cannot be
// mistaken for the other request's.
test "pipelined requests are answered in order" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    try conn.writeAll(
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 5\r\n\r\nfirst" ++
            "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 6\r\n\r\nsecond",
    );

    const response = try conn.readResponses(allocator, 2);
    defer allocator.free(response);

    try testing.expectEqual(@as(usize, 2), harness.countResponses(response));
    const first_at = std.mem.indexOf(u8, response, "first") orelse return error.FirstBodyMissing;
    const second_at = std.mem.indexOf(u8, response, "second") orelse return error.SecondBodyMissing;
    try testing.expect(first_at < second_at);
}

// The awkward combination: a packet carrying one whole request plus the
// beginning of another. The remainder must be retained, not dropped, and
// not mistaken for a complete request.
test "a whole request plus a partial one is handled correctly" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    const second = "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n";
    try conn.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n" ++ "GET /ping HTTP/1.1\r\nHost: loc");

    // The first request is answered immediately; the fragment waits.
    const first = try conn.readResponses(allocator, 1);
    defer allocator.free(first);
    try testing.expectEqual(@as(usize, 1), harness.countResponses(first));

    // Completing the fragment produces the second answer.
    try conn.writeAll(second[second.len - 11 ..]);
    const rest = try conn.readResponses(allocator, 1);
    defer allocator.free(rest);
    try testing.expectEqual(@as(usize, 1), harness.countResponses(rest));
    try testing.expectEqual(@as(u16, 200), try harness.statusCode(rest));
}

// Chunked requests are decoded, and the handler sees the decoded bytes
// rather than the chunk framing.
test "a chunked request is decoded" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const response = try h.roundTrip(
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "5\r\nhello\r\n1\r\n \r\n5\r\nworld\r\n0\r\n\r\n",
    );
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    try testing.expectEqualStrings("hello world", try harness.body(response));
}

test "a chunked request split across packets is decoded" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    const request = "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" ++
        "5\r\nhello\r\n1\r\n \r\n5\r\nworld\r\n0\r\n\r\n";

    // Split mid-chunk, so neither half frames on its own.
    try conn.writeAll(request[0 .. request.len - 12]);
    harness.sleepMs(20);
    try conn.writeAll(request[request.len - 12 ..]);

    const response = try conn.readResponse(allocator);
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    try testing.expectEqualStrings("hello world", try harness.body(response));
}

// A chunked request followed by another request on the same connection.
// If the chunked body were mis-framed, the following request's bytes would
// be swallowed into it, or its own bytes read as a smuggled request.
test "a request after a chunked one is still served" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    try conn.writeAll(
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "3\r\nabc\r\n0\r\n\r\n" ++
            "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n",
    );

    const response = try conn.readResponses(allocator, 2);
    defer allocator.free(response);

    try testing.expectEqual(@as(usize, 2), harness.countResponses(response));
    try testing.expect(std.mem.indexOf(u8, response, "abc") != null);
    try testing.expect(std.mem.indexOf(u8, response, "pong") != null);
}

test "an empty chunked body is served as an empty payload" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const response = try h.roundTrip(
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    );
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    try testing.expectEqualStrings("", try harness.body(response));
}

test "a chunked body with trailers is decoded and the trailers ignored" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const response = try h.roundTrip(
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "3\r\nabc\r\n0\r\nX-Checksum: deadbeef\r\n\r\n",
    );
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
    try testing.expectEqualStrings("abc", try harness.body(response));
}

test "an unsupported transfer coding is refused" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const response = try h.roundTrip(
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: gzip\r\n\r\n",
    );
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 411), try harness.statusCode(response));
}

test "a request declaring both Content-Length and Transfer-Encoding is refused" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const response = try h.roundTrip(
        "POST /echo HTTP/1.1\r\nHost: localhost\r\n" ++
            "Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\nhello",
    );
    defer allocator.free(response);

    try testing.expectEqual(@as(u16, 411), try harness.statusCode(response));
}

// A client that sends `Connection: close` is telling the server it will not
// reuse the connection. Leaving it open holds one of the `max` connection
// slots until the idle timeout, so a client sending many such requests can
// occupy the whole table while doing nothing wrong.
test "Connection: close is honoured" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    try conn.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");

    const response = try conn.readResponse(allocator);
    defer allocator.free(response);
    try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));

    try testing.expect(try conn.peerClosed(500));
}

// Without the header, HTTP/1.1 defaults to keep-alive and the connection
// must stay usable.
test "a connection without Connection: close stays open" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    try conn.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    const response = try conn.readResponse(allocator);
    defer allocator.free(response);

    try testing.expect(!try conn.peerClosed(300));

    // And it really is still usable.
    try conn.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    const second = try conn.readResponse(allocator);
    defer allocator.free(second);
    try testing.expectEqual(@as(u16, 200), try harness.statusCode(second));
}

// A 404 is an ordinary response to a well-formed request, not a
// connection-level failure. Tearing the connection down makes a client
// reconnect for every missing route, and it contradicts the keep-alive the
// request asked for.
test "a 404 does not close a keep-alive connection" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    try conn.writeAll("GET /nothing-here HTTP/1.1\r\nHost: localhost\r\n\r\n");
    const missing = try conn.readResponse(allocator);
    defer allocator.free(missing);
    try testing.expectEqual(@as(u16, 404), try harness.statusCode(missing));

    try testing.expect(!try conn.peerClosed(300));

    // The connection is still good for a real request.
    try conn.writeAll("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    const ok = try conn.readResponse(allocator);
    defer allocator.free(ok);
    try testing.expectEqual(@as(u16, 200), try harness.statusCode(ok));
    try testing.expectEqualStrings("pong", try harness.body(ok));
}

// A malformed request is different: the connection's framing is no longer
// trustworthy, so closing is the right move and the response says so.
test "a malformed request closes the connection" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    var conn = try h.connect();
    defer conn.close();

    try conn.writeAll("NOTAMETHOD / HTTP/1.1\r\nHost: localhost\r\n\r\n");
    const response = try conn.readResponse(allocator);
    defer allocator.free(response);

    try testing.expect(try harness.statusCode(response) >= 400);
    try testing.expect(try conn.peerClosed(500));
}

// Every response path has to report the same connection handling the server
// actually performs, or a client reuses a socket the server has dropped (or
// abandons one it could have kept).
test "the Connection response header matches what the server does" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    const Case = struct {
        name: []const u8,
        request: []const u8,
        expect_close: bool,
    };

    for ([_]Case{
        .{
            .name = "200 keep-alive",
            .request = "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n",
            .expect_close = false,
        },
        .{
            .name = "200 close",
            .request = "GET /ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            .expect_close = true,
        },
        .{
            .name = "404 keep-alive",
            .request = "GET /nope HTTP/1.1\r\nHost: localhost\r\n\r\n",
            .expect_close = false,
        },
        .{
            .name = "404 close",
            .request = "GET /nope HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            .expect_close = true,
        },
        .{
            .name = "OPTIONS keep-alive",
            .request = "OPTIONS /ping HTTP/1.1\r\nHost: localhost\r\n\r\n",
            .expect_close = false,
        },
        .{
            .name = "OPTIONS close",
            .request = "OPTIONS /ping HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            .expect_close = true,
        },
    }) |case| {
        var conn = try h.connect();
        defer conn.close();

        try conn.writeAll(case.request);
        const response = try conn.readResponse(allocator);
        defer allocator.free(response);

        const says_close = std.mem.indexOf(u8, response, "Connection: close") != null;
        const actually_closed = try conn.peerClosed(400);

        // What it says and what it does have to agree, and both have to
        // match what was asked for.
        testing.expectEqual(case.expect_close, says_close) catch |err| {
            std.debug.print("case '{s}': header mismatch\n", .{case.name});
            return err;
        };
        testing.expectEqual(case.expect_close, actually_closed) catch |err| {
            std.debug.print("case '{s}': behaviour mismatch\n", .{case.name});
            return err;
        };
    }
}

// HTTP/1.0 closes by default; keep-alive there is opt-in.
test "an HTTP/1.0 request closes unless it asks to stay open" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    {
        var conn = try h.connect();
        defer conn.close();
        try conn.writeAll("GET /ping HTTP/1.0\r\nHost: localhost\r\n\r\n");
        const response = try conn.readResponse(allocator);
        defer allocator.free(response);
        try testing.expect(try conn.peerClosed(400));
    }

    {
        var conn = try h.connect();
        defer conn.close();
        try conn.writeAll("GET /ping HTTP/1.0\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n");
        const response = try conn.readResponse(allocator);
        defer allocator.free(response);
        try testing.expect(!try conn.peerClosed(300));
    }
}

// A duplicated Connection header is a protocol error, and the kind of thing
// that happens when the value is emitted both in a status-line template and
// in the shared header builder.
test "responses carry exactly one Connection header" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    for ([_][]const u8{
        "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n",
        "GET /nope HTTP/1.1\r\nHost: localhost\r\n\r\n",
        "OPTIONS /ping HTTP/1.1\r\nHost: localhost\r\n\r\n",
        "POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 2\r\n\r\nhi",
    }) |request| {
        const response = try h.roundTrip(request);
        defer allocator.free(response);

        const head_end = std.mem.indexOf(u8, response, "\r\n\r\n") orelse
            return error.MalformedResponse;
        const head = response[0..head_end];

        var count: usize = 0;
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        _ = lines.next(); // status line
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "Connection")) {
                count += 1;
            }
        }
        try testing.expectEqual(@as(usize, 1), count);
    }
}

const Greeting = struct { message: []const u8 };

const long_message: [200]u8 = @splat('x');

fn greetJson(ctx: *reverb.Context) !void {
    try ctx.JSON(Greeting, .{ .message = &long_message });
}

// The server's allocator lives as long as the process, so a response body
// built from it is held until shutdown: a leak per request. All requests go
// over one keep-alive connection so that per-connection setup, which is
// not what this is about, is not measured.
test "JSON responses do not grow the server's memory per request" {
    var ta: reverb.TrackingAllocator = undefined;
    const tracked = ta.init(std.heap.page_allocator);
    defer ta.deinit();

    var h = try Harness.startWith(testing.allocator, &.{.{ .method = .GET, .path = "/json", .handler = greetJson }}, .{
        .server_allocator = tracked,
    });
    defer h.stop();
    var conn = try h.connect();
    defer conn.close();

    const request = "GET /json HTTP/1.1\r\nHost: x\r\n\r\n";
    const exchange = struct {
        fn run(c: *const harness.Connection) !void {
            try c.writeAll(request);
            const response = try c.readResponse(testing.allocator);
            defer testing.allocator.free(response);
            try testing.expectEqual(@as(u16, 200), try harness.statusCode(response));
        }
    }.run;

    // Warm up, so one-time setup is not counted as growth.
    for (0..16) |_| try exchange(&conn);
    const after_warmup = ta.bytesAllocated();

    const iterations: usize = 256;
    for (0..iterations) |_| try exchange(&conn);
    const growth = ta.bytesAllocated() -| after_warmup;

    testing.expect(growth < iterations) catch {
        std.debug.print(
            "JSON retained {d} bytes across {d} responses ({d} per response)\n",
            .{ growth, iterations, growth / iterations },
        );
        return error.JsonRetainsMemoryPerRequest;
    };
}

// The request's method picks a route tree. There were five, for seven
// methods, so these two indexed past the end and took the server down.
test "TRACE and CONNECT are answered like any other method" {
    const allocator = testing.allocator;
    var h = try Harness.start(allocator, &routes);
    defer h.stop();

    for ([_][]const u8{ "TRACE", "CONNECT", "OPTIONS", "HEAD" }) |method| {
        const request = try std.fmt.allocPrint(allocator, "{s} /nope HTTP/1.1\r\nHost: localhost\r\n\r\n", .{method});
        defer allocator.free(request);
        const response = try h.roundTrip(request);
        defer allocator.free(response);
        errdefer std.debug.print("{s}: {s}\n", .{ method, response });
        try testing.expectEqual(@as(u16, if (std.mem.eql(u8, method, "OPTIONS")) 200 else 404), try harness.statusCode(response));
    }

    const response = try h.roundTrip("GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer allocator.free(response);
    try testing.expectEqualStrings("pong", try harness.body(response));
}

fn listNames(ctx: *reverb.Context) !void {
    try ctx.ARRAY([]const []const u8, &.{ "a", "b" });
}

fn upload(ctx: *reverb.Context) !void {
    const form = try ctx.parseMulti();
    var out = std.Io.Writer.Allocating.init(ctx.requestAllocator());
    for (form.form_data.items) |part| {
        try out.writer.print("{s}|{s}|{s}|{s};", .{ part.field_name, part.filename orelse "-", part.content_type, part.content });
    }
    try ctx.STRING(out.written());
}

fn setupMore(server: *harness.Server) !void {
    try server.groupRoutes("/api", &.{
        .{ .path = "/ping", .method = .GET, .handler = ping, .middlewares = &.{} },
        .{ .path = "/echo", .method = .POST, .handler = echoBody, .middlewares = &.{} },
        .{ .path = "/users/:id", .method = .DELETE, .handler = showUser, .middlewares = &.{} },
    });
    try server.addRoute("/names", .GET, listNames, &.{});
    try server.trace("/ping", ping, &.{});
    try server.connect("/ping", ping, &.{});
    try server.post("/upload", upload, &.{});
    try server.useStatic("tests/static");
}

fn expectBody(h: *Harness, request: []const u8, status: u16, expected: ?[]const u8) !void {
    const response = try h.roundTrip(request);
    defer testing.allocator.free(response);
    errdefer std.debug.print("request: {s}\nresponse: {s}\n", .{ request, response });
    try testing.expectEqual(status, try harness.statusCode(response));
    if (expected) |text| try testing.expectEqualStrings(text, try harness.body(response));
}

test "grouped routes, addRoute, trace and connect" {
    var h = try Harness.startWith(testing.allocator, &routes, .{ .setup = setupMore });
    defer h.stop();
    try expectBody(&h, "GET /api/ping HTTP/1.1\r\nHost: l\r\n\r\n", 200, "pong");
    try expectBody(&h, "POST /api/echo HTTP/1.1\r\nHost: l\r\nContent-Length: 2\r\n\r\nhi", 200, "hi");
    try expectBody(&h, "DELETE /api/users/7 HTTP/1.1\r\nHost: l\r\n\r\n", 200, "7");
    try expectBody(&h, "TRACE /ping HTTP/1.1\r\nHost: l\r\n\r\n", 200, "pong");
    try expectBody(&h, "CONNECT /ping HTTP/1.1\r\nHost: l\r\n\r\n", 200, "pong");
    const response = try h.roundTrip("GET /names HTTP/1.1\r\nHost: l\r\n\r\n");
    defer testing.allocator.free(response);
    const names = try std.json.parseFromSlice([]const []const u8, testing.allocator, try harness.body(response), .{});
    defer names.deinit();
    try testing.expectEqual(@as(usize, 2), names.value.len);
    try testing.expectEqualStrings("b", names.value[1]);
}

test "useStatic serves the folder's files and nothing else" {
    var h = try Harness.startWith(testing.allocator, &routes, .{ .setup = setupMore });
    defer h.stop();
    try expectBody(&h, "GET /tests/static/hello.txt HTTP/1.1\r\nHost: l\r\n\r\n", 200, "hello\n");
    try expectBody(&h, "GET /tests/static/two%20words.txt HTTP/1.1\r\nHost: l\r\n\r\n", 200, "spaced\n");
    const response = try h.roundTrip("GET /tests/static/hello.txt?v=1 HTTP/1.1\r\nHost: l\r\n\r\n");
    defer testing.allocator.free(response);
    try testing.expect(std.mem.indexOf(u8, response, "text/plain") != null);
    try expectBody(&h, "GET /tests/static/hello.txt?next=/a/b HTTP/1.1\r\nHost: l\r\n\r\n", 200, "hello\n");
    for ([_][]const u8{
        "/tests/static/missing.txt",
        "/tests/static/..",
        "/tests/static/../harness.zig",
        "/tests/static/..%2Fharness.zig",
        "/tests/static/%2e%2e%2fharness.zig",
        "/tests/static/..%5charness.zig",
        "/tests/static/..?x=/a",
        "/tests/static/harness.zig?x=/../../",
        "/tests/static/inner",
        "/tests/static/inner/deep.txt",
        "/tests/static/inner%2Fdeep.txt",
        "/tests/static/hello.txt%00.png",
    }) |path| {
        const request = try std.fmt.allocPrint(testing.allocator, "GET {s} HTTP/1.1\r\nHost: l\r\n\r\n", .{path});
        defer testing.allocator.free(request);
        try expectBody(&h, request, 404, null);
    }
    try expectBody(&h, "GET /ping HTTP/1.1\r\nHost: l\r\n\r\n", 200, "pong");
}

test "parseMulti reads fields and files, binary ones too" {
    var h = try Harness.startWith(testing.allocator, &routes, .{ .setup = setupMore });
    defer h.stop();
    const form = "--X1\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\nA; \"b\"\r\n" ++
        "--X1\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a;b.bin\"\r\nContent-Type: image/png\r\n\r\n\x01\n\r\n--X\n\r\n" ++
        "--X1\r\nContent-Disposition: form-data; name=\"empty\"\r\n\r\n\r\n--X1--\r\n";
    const head = "POST /upload HTTP/1.1\r\nHost: l\r\nContent-Type: multipart/form-data; boundary=X1\r\nContent-Length: ";
    var buf: [1024]u8 = undefined;
    try expectBody(
        &h,
        try std.fmt.bufPrint(&buf, head ++ "{d}\r\n\r\n{s}", .{ form.len, form }),
        200,
        "title|-|text/plain|A; \"b\";file|a;b.bin|image/png|\x01\n\r\n--X\n;empty|-|text/plain|;",
    );
    // Cut short or not a form at all: an error, not a crash.
    for ([_][]const u8{ "", "--", "--X1", "--X1\r\n", "--X1\r\n\r\n", form[0 .. form.len - 8], "hello\r\n" }) |broken| {
        try expectBody(&h, try std.fmt.bufPrint(&buf, head ++ "{d}\r\n\r\n{s}", .{ broken.len, broken }), 500, null);
    }
    try expectBody(&h, "GET /ping HTTP/1.1\r\nHost: l\r\n\r\n", 200, "pong");
}
