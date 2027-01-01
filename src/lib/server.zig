const std = @import("std");
const Allocator = std.mem.Allocator;
const Tripwire = @import("Tripwire.zig");
const TrackingAllocator = @import("TrackingAllocator.zig");
const posix = std.posix;
const system = std.posix.system;
const print = std.debug.print;
const log = std.log.scoped(.tcp_demo);
const Parsed = std.json.Parsed;
const net = std.net;
const helpers = @import("helpers.zig");
const WebSocket = @import("loom").WebSocket;
const Abstractions = @import("Abstractions.zig");
const builtin = @import("builtin");

// const Loom = @import("engine/Loom.zig");
// const Scheduler = @import("engine/async/Scheduler.zig");
const Radix = @import("trees/radix.zig");
const Cors = @import("core/Cors.zig");
const Context = @import("context.zig");
const Reply = @import("Reply.zig");
const Metrics = @import("metrics.zig");
const Buckets = @import("metrics/Buckets.zig");
const getAllRoutes = Metrics.getAllRoutes;
const healthCheck = Metrics.healthCheck;
const EndPoints = Metrics.EndPoints;
// const handle = @import("handler.zig").handler;
const Ctx_pm = @import("handler.zig").Ctx_pm;
const StringBuilder = @import("core/builders.zig").String;
const ContentType = @import("helpers.zig").ContentType;
const WSS = @import("wss.zig").WSS;
const loompkg = @import("loom");
const Logger = loompkg.Logger;
const Loom = loompkg.Loom;
const Client = loompkg.Client;

pub fn Server(comptime Config: type) type {
    return struct {
        const Reverb = @This();
        pub const MAX_RECV_SIZE: usize = (Config{}).max_body_size;

        var use_cors: bool = false;
        /// One radix tree per entry of `Methods`, in its order.
        routes: [method_count]Radix,
        arena: Allocator,
        config: Config,
        tracking_allocator: ?*TrackingAllocator = null,
        // cors: ?Cors = null,
        logger: Logger = undefined,
        // Event Loop
        loom: Loom(*Reverb),
        tripwire: Tripwire = undefined,
        wss: ?WSS = null,
        context_pool: Abstractions.ManagedMemoryPool(Context),
        context_slots: []*Context,
        request_buffers: []RequestBuffer,
        /// Where one request is copied out of its request buffer before it
        /// is served. `MAX_RECV_SIZE` bytes, so it cannot live on the stack:
        /// the main thread gets 16 MiB, and two such frames overflowed it.
        /// Shared by every connection -- only the loop thread serves, one
        /// request at a time.
        recv_scratch: []u8,
        /// Registered route paths per method, reported by
        /// `/metrics/allroutes`. Allocated from this server's arena, so it
        /// has to live on the instance — see `Metrics.EndPoints`.
        end_points: EndPoints = .{},
        /// Where `Context.deferReply` allocates its `Reply`. Must be
        /// threadsafe: a reply is filled on a worker thread and freed on
        /// the loop thread. `arena` usually is not. Set before `listen`.
        reply_allocator: Allocator = std.heap.smp_allocator,

        // ctx: *Context = undefined,

        const HandlerFunc = *const fn (*Context) anyerror!void;
        pub const Next = *const fn (*Context) anyerror!void;
        pub const MiddleFunc = *const fn (Next, *Context) anyerror!HandlerFunc;
        pub const GroupRoute = struct {
            path: []const u8,
            method: Methods,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        };

        const MethodLookup = struct {
            // First level lookup based on the first character of the method.
            first_char: [256]u8,

            /// Initializes a lookup table with predefined values for known HTTP methods.
            pub fn init() @This() {
                var table = @This(){
                    // Create an array of 256 bytes, all initialized to 0.
                    .first_char = @splat(0),
                };

                // Assign a unique integer for each known HTTP method based on its first letter.
                // Note: If multiple methods share the same first letter (e.g. POST and PATCH),
                // they will both map to the same value.
                table.first_char['G'] = 0; // GET
                table.first_char['P'] = 1; // POST (or PATCH)
                table.first_char['D'] = 2; // DELETE
                table.first_char['H'] = 3; // HEAD
                table.first_char['O'] = 4; // OPTIONS
                table.first_char['C'] = 5; // CONNECT
                table.first_char['T'] = 6; // TRACE

                return table;
            }

            /// Returns the associated integer for a given HTTP method.
            /// If the method is empty or unknown, returns 0 (the default value).
            pub fn lookup(self: *const MethodLookup, method: []const u8) u8 {
                if (method.len == 0) return 0;
                return self.first_char[method[0]];
            }
        }.init();

        fn parseMiddleWare(reverb: *Reverb, func_num: usize, my_Handler: HandlerFunc, middleswares: []const MiddleFunc, ctx: *Context) !void {
            if (func_num + 1 > middleswares.len) {
                my_Handler(ctx) catch |err| {
                    log.debug("Handler error: {any}", .{err});
                    return err;
                };
            } else {
                const first_func = middleswares[func_num];
                const wrappedFunc = first_func(my_Handler, ctx) catch |err| {
                    return err;
                };
                try reverb.parseMiddleWare(func_num + 1, wrappedFunc, middleswares, ctx);
            }
        }

        const Methods = enum {
            GET,
            POST,
            DELETE,
            HEAD,
            OPTIONS,
            CONNECT,
            TRACE,
        };
        const method_count = @typeInfo(Methods).@"enum".field_names.len;

        /// Accumulates bytes for one connection until a whole request has
        /// arrived.
        ///
        /// Loom applies no framing — a `process` call gets exactly what one
        /// `read()` returned — so reassembly is Reverb's job. These are
        /// indexed by `client.slot`, which loom guarantees is unique among
        /// live connections, and a slot can be reused once its connection
        /// closes; `generation` is what distinguishes the new occupant from
        /// the old one.
        const RequestBuffer = struct {
            generation: ?u32 = null,
            data: ?[]u8 = null,
            len: usize = 0,
            /// Bytes at the front already served. Non-zero only while a
            /// pipelined packet is being worked through.
            consumed: usize = 0,

            fn reset(self: *RequestBuffer, allocator: Allocator) void {
                if (self.data) |data| {
                    allocator.free(data);
                }
                self.* = .{};
            }

            fn bytes(self: *const RequestBuffer) []const u8 {
                const data = self.data orelse return "";
                return data[self.consumed..self.len];
            }

            /// Marks `n` bytes of the front of the buffer as served.
            ///
            /// Bytes are not moved here: a packet usually holds one request,
            /// so the common case is to consume everything and reset the
            /// offsets. `compact` handles the leftover case.
            fn consume(self: *RequestBuffer, n: usize) void {
                self.consumed += n;
                if (self.consumed >= self.len) {
                    // Everything served; start the next read at the front.
                    self.consumed = 0;
                    self.len = 0;
                }
            }

            /// Moves any unserved tail to the front, so the next append has
            /// room and the buffer does not grow without bound on a
            /// long-lived pipelined connection.
            fn compact(self: *RequestBuffer) void {
                if (self.consumed == 0) return;
                const data = self.data orelse return;
                const remaining = self.len - self.consumed;
                std.mem.copyForwards(u8, data[0..remaining], data[self.consumed..self.len]);
                self.consumed = 0;
                self.len = remaining;
            }

            fn append(
                self: *RequestBuffer,
                allocator: Allocator,
                client: *Client,
                chunk: []const u8,
                max_len: usize,
            ) !void {
                // Only a different generation means a different connection
                // has taken over this slot. Not the socket: the kernel
                // hands a closed descriptor's number to the next accept, so
                // a new connection could inherit the old one's unserved
                // bytes. Nor `client.read_timeout`: it is an idle deadline
                // that loom refreshes on every read, so comparing it
                // discarded the bytes buffered so far every time a request
                // arrived in more than one packet.
                if (self.generation == null or self.generation.? != client.generation) {
                    self.reset(allocator);
                    self.generation = client.generation;
                }

                // Reclaim any already-served prefix before measuring room,
                // so a pipelined connection is not reported as full because
                // of bytes that have already been answered.
                self.compact();

                if (chunk.len > max_len - self.len) return error.RequestTooLarge;
                try self.ensureCapacity(allocator, self.len + chunk.len, max_len);

                const data = self.data.?;
                @memcpy(data[self.len .. self.len + chunk.len], chunk);
                self.len += chunk.len;
            }

            fn ensureCapacity(
                self: *RequestBuffer,
                allocator: Allocator,
                needed: usize,
                max_len: usize,
            ) !void {
                if (self.data) |data| {
                    if (needed <= data.len) return;

                    const next_cap = @min(max_len, @max(needed, data.len * 2));
                    const next = try allocator.alloc(u8, next_cap);
                    @memcpy(next[0..self.len], data[0..self.len]);
                    allocator.free(data);
                    self.data = next;
                    return;
                }

                const initial_cap = @min(max_len, @max(needed, @as(usize, 4096)));
                self.data = try allocator.alloc(u8, initial_cap);
            }
        };

        /// This function adds the route to the reverb radix tree.
        /// Deinitializes the reverb instance recursively calls routes deinit routes from radix tree
        /// # Parameters:
        /// - `target`: *Reverb.
        /// - `path`: []const u8
        /// - `method`: Methods,
        /// - `handler`: HandlerFunc
        /// - `middlewares`: []const MiddleFunc
        ///
        /// # Returns:
        /// !void.
        pub fn addRoute(
            reverb: *Reverb,
            path: []const u8,
            method: Methods,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        ) !void {
            std.log.debug("addRoute {s} {t}", .{ path, method });
            // const idx = MethodLookup.first_char[method[0]];
            var radix = reverb.routes[@as(usize, @backingInt(method))];
            const out = try std.fmt.allocPrint(reverb.arena, "{s}", .{path});
            try radix.addRoute(out, handler, middlewares);
            const end_colon_op = std.mem.indexOf(u8, path, "/:");
            var route_path: []const u8 = path;
            if (end_colon_op) |end_colon| {
                route_path = path[0..end_colon];
            }
            // Add the path to the appropriate endpoints array
            switch (method) {
                inline else => |m| try addToEndpoints(&@field(reverb.end_points, @tagName(m)), route_path, reverb.arena),
            }
            return;
        }

        /// This function adds the route to the reverb Get radix tree.
        /// Deinitializes the reverb instance recursively calls routes deinit routes from radix tree
        /// # Parameters:
        /// - `target`: *Reverb.
        /// - `path`: []const u8
        /// - `handler`: HandlerFunc
        /// - `middlewares`: []const MiddleFunc
        ///
        /// # Returns:
        /// !void.
        pub fn get(
            reverb: *Reverb,
            path: []const u8,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        ) !void {
            var radix = reverb.routes[@as(usize, @backingInt(Methods.GET))];
            const out = try std.fmt.allocPrint(reverb.arena, "{s}", .{path});
            try radix.addRoute(out, handler, middlewares);
            const end_colon_op = std.mem.indexOf(u8, path, "/:");
            var route_path: []const u8 = path;
            if (end_colon_op) |end_colon| {
                route_path = path[0..end_colon];
            }
            // Add the path to the appropriate endpoints array
            try addToEndpoints(&reverb.end_points.GET, route_path, reverb.arena);
            return;
        }

        /// This function adds the route to the reverb Get radix tree.
        /// Deinitializes the reverb instance recursively calls routes deinit routes from radix tree
        /// # Parameters:
        /// - `target`: *Reverb.
        /// - `path`: []const u8
        /// - `handler`: HandlerFunc
        /// - `middlewares`: []const MiddleFunc
        ///
        /// # Returns:
        /// !void.
        pub fn all(
            reverb: *Reverb,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        ) !void {
            var radix = reverb.routes[@as(usize, @backingInt(Methods.GET))];
            radix.universal_mode = true;
            try radix.addUniversalRoute(handler, middlewares);
            radix.universal_mode = true;
            reverb.routes[@as(usize, @backingInt(Methods.GET))] = radix;
            return;
        }

        /// This function adds the route to the reverb Delete radix tree.
        /// Deinitializes the reverb instance recursively calls routes deinit routes from radix tree
        /// # Parameters:
        /// - `target`: *Reverb.
        /// - `path`: []const u8
        /// - `handler`: HandlerFunc
        /// - `middlewares`: []const MiddleFunc
        ///
        /// # Returns:
        /// !void.
        pub fn delete(
            reverb: *Reverb,
            path: []const u8,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        ) !void {
            var radix = reverb.routes[@as(usize, @backingInt(Methods.DELETE))];
            const out = try std.fmt.allocPrint(reverb.arena, "{s}", .{path});
            try radix.addRoute(out, handler, middlewares);
            const end_colon_op = std.mem.indexOf(u8, path, "/:");
            var route_path: []const u8 = path;
            if (end_colon_op) |end_colon| {
                route_path = path[0..end_colon];
            }
            // Add the path to the appropriate endpoints array
            try addToEndpoints(&reverb.end_points.DELETE, route_path, reverb.arena);
            return;
        }

        /// This function adds the route to the POST radix tree.
        /// Deinitializes the reverb instance recursively calls routes deinit routes from radix tree
        /// # Parameters:
        /// - `target`: *Reverb.
        /// - `path`: []const u8
        /// - `handler`: HandlerFunc
        /// - `middlewares`: []const MiddleFunc
        ///
        /// # Returns:
        /// !void.
        pub fn post(
            reverb: *Reverb,
            path: []const u8,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        ) !void {
            var radix = reverb.routes[@as(usize, @backingInt(Methods.POST))];
            const out = try std.fmt.allocPrint(reverb.arena, "{s}", .{path});
            try radix.addRoute(out, handler, middlewares);
            const end_colon_op = std.mem.indexOf(u8, path, "/:");
            var route_path: []const u8 = path;
            if (end_colon_op) |end_colon| {
                route_path = path[0..end_colon];
            }
            // Add the path to the appropriate endpoints array
            try addToEndpoints(&reverb.end_points.POST, route_path, reverb.arena);
            return;
        }

        /// This function adds the route to the reverb Head radix tree.
        /// Deinitializes the reverb instance recursively calls routes deinit routes from radix tree
        /// # Parameters:
        /// - `target`: *Reverb.
        /// - `path`: []const u8
        /// - `handler`: HandlerFunc
        /// - `middlewares`: []const MiddleFunc
        ///
        /// # Returns:
        /// !void.
        pub fn head(
            reverb: *Reverb,
            path: []const u8,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        ) !void {
            var radix = reverb.routes[@as(usize, @backingInt(Methods.HEAD))];
            const out = try std.fmt.allocPrint(reverb.arena, "{s}", .{path});
            try radix.addRoute(out, handler, middlewares);
            const end_colon_op = std.mem.indexOf(u8, path, "/:");
            var route_path: []const u8 = path;
            if (end_colon_op) |end_colon| {
                route_path = path[0..end_colon];
            }
            // Add the path to the appropriate endpoints array
            try addToEndpoints(&reverb.end_points.HEAD, route_path, reverb.arena);
            return;
        }

        /// This function adds the route to the reverb Options radix tree.
        /// Deinitializes the reverb instance recursively calls routes deinit routes from radix tree
        /// # Parameters:
        /// - `target`: *Reverb.
        /// - `path`: []const u8
        /// - `handler`: HandlerFunc
        /// - `middlewares`: []const MiddleFunc
        ///
        /// # Returns:
        /// !void.
        pub fn options(
            reverb: *Reverb,
            path: []const u8,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        ) !void {
            var radix = reverb.routes[@as(usize, @backingInt(Methods.OPTIONS))];
            const out = try std.fmt.allocPrint(reverb.arena, "{s}", .{path});
            try radix.addRoute(out, handler, middlewares);
            const end_colon_op = std.mem.indexOf(u8, path, "/:");
            var route_path: []const u8 = path;
            if (end_colon_op) |end_colon| {
                route_path = path[0..end_colon];
            }
            // Add the path to the appropriate endpoints array
            try addToEndpoints(&reverb.end_points.OPTIONS, route_path, reverb.arena);
            return;
        }

        /// This function adds the route to the reverb Connect radix tree.
        /// Deinitializes the reverb instance recursively calls routes deinit routes from radix tree
        /// # Parameters:
        /// - `target`: *Reverb.
        /// - `path`: []const u8
        /// - `handler`: HandlerFunc
        /// - `middlewares`: []const MiddleFunc
        ///
        /// # Returns:
        /// !void.
        pub fn connect(
            reverb: *Reverb,
            path: []const u8,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        ) !void {
            var radix = reverb.routes[@as(usize, @backingInt(Methods.CONNECT))];
            const out = try std.fmt.allocPrint(reverb.arena, "{s}", .{path});
            try radix.addRoute(out, handler, middlewares);
            const end_colon_op = std.mem.indexOf(u8, path, "/:");
            var route_path: []const u8 = path;
            if (end_colon_op) |end_colon| {
                route_path = path[0..end_colon];
            }
            // Add the path to the appropriate endpoints array
            try addToEndpoints(&reverb.end_points.CONNECT, route_path, reverb.arena);
            return;
        }

        /// This function adds the route to the reverb Trace radix tree.
        /// Deinitializes the reverb instance recursively calls routes deinit routes from radix tree
        /// # Parameters:
        /// - `target`: *Reverb.
        /// - `path`: []const u8
        /// - `handler`: HandlerFunc
        /// - `middlewares`: []const MiddleFunc
        ///
        /// # Returns:
        /// !void.
        pub fn trace(
            reverb: *Reverb,
            path: []const u8,
            handler: HandlerFunc,
            middlewares: []const MiddleFunc,
        ) !void {
            var radix = reverb.routes[@as(usize, @backingInt(Methods.TRACE))];
            const out = try std.fmt.allocPrint(reverb.arena, "{s}", .{path});
            try radix.addRoute(out, handler, middlewares);
            const end_colon_op = std.mem.indexOf(u8, path, "/:");
            var route_path: []const u8 = path;
            if (end_colon_op) |end_colon| {
                route_path = path[0..end_colon];
            }
            // Add the path to the appropriate endpoints array
            try addToEndpoints(&reverb.end_points.TRACE, route_path, reverb.arena);
            return;
        }

        /// Helper function to add a path to the respective endpoints array
        fn addToEndpoints(endpoints: *?[][]const u8, path: []const u8, allocator: std.mem.Allocator) !void {
            if (endpoints.*) |existing| {
                // Resize the existing array to accommodate one more path
                var new_endpoints = try allocator.realloc(existing, existing.len + 1);
                // Duplicate the path string to ensure it's owned by the endpoints
                new_endpoints[existing.len] = try allocator.dupe(u8, path);
                endpoints.* = new_endpoints;
            } else {
                // Create a new array with one path
                var new_endpoints = try allocator.alloc([]const u8, 1);
                new_endpoints[0] = try allocator.dupe(u8, path);
                endpoints.* = new_endpoints;
            }
        }

        pub fn groupRoutes(
            reverb: *Reverb,
            group_path: []const u8,
            grouped_routes: []const GroupRoute,
        ) !void {
            // pick a sane upper bound for your paths:
            // const MaxPathLen = 256;
            // var buf: [MaxPathLen]u8 = undefined;

            for (grouped_routes) |gr| {
                const out = try std.fmt.allocPrint(reverb.arena, "{s}{s}", .{ group_path, gr.path });
                try reverb.addRoute(out, gr.method, gr.handler, gr.middlewares);
            }
        }

        pub fn detectConfig(file: std.Io.File) Config {
            const force_color: ?bool = if (builtin.os.tag == .wasi)
                null // wasi does not support environment variables
            else if (std.process.Environ.containsConstant("NO_COLOR"))
                false
            else if (std.process.Environ.containsConstant("CLICOLOR_FORCE"))
                true
            else
                null;

            if (force_color == false) return .no_color;

            if (file.getOrEnableAnsiEscapeSupport()) return .escape_codes;

            return if (force_color == true) .escape_codes else .no_color;
        }

        // Radix is a Radix tree routes is a hashmap with the method, each method has a radix tree
        pub fn callRoute(reverb: *Reverb, ctx_pm: Ctx_pm, passed_ctx: *Context) !void {
            const idx = MethodLookup.first_char[ctx_pm.method[0]];
            var radix = reverb.routes[idx];

            // this cuts almost half
            const entry = radix.searchRoute(ctx_pm.path) catch return error.SearchRoute;

            if (entry == null) {
                // const ret_addr = @returnAddress();
                // // const debug_info = std.debug.getSelfDebugInfo() catch @panic("Could not get debug_info");
                // // // 1) Prepare a big enough buffer on the stack
                // var buffer: [512]u8 = undefined;
                // var stream = std.Io.Writer.fixed(&buffer);
                // const writer = &stream;
                // //
                // // // 3) Call printSourceAtAddress into *your* writer
                // // const tty = detectConfig(std.fs.File.stderr());
                // // try std.debug.printSourceAtAddress(debug_info, writer, ret_addr, tty);
                //
                // var threaded: std.Io.Threaded = .init(reverb.arena, .{});
                // const io = threaded.io();
                // defer threaded.deinit();
                //
                // var text_arena = std.heap.ArenaAllocator.init());
                // defer text_arena.deinit();
                //
                // const debug_info = std.debug.getSelfDebugInfo() catch @panic("Could not get debug_info");
                //
                // std.debug.printSourceAtAddress(
                //     io,
                //     &text_arena,
                //     debug_info,
                //     .{ .writer = writer }, // or detect from stderr
                //     .{ .address = ret_addr },
                // ) catch {};
                //
                // const outSlice = buffer[0..stream.end];
                // const start = std.mem.indexOf(u8, outSlice, "src") orelse std.mem.indexOf(u8, outSlice, "std") orelse 0;
                // const src = buffer[start..stream.end];
                // var sections = std.mem.splitScalar(u8, src, ':');
                // var indents = std.mem.splitScalar(u8, src, '\n');
                // const file_name = sections.next() orelse return;
                // const line = sections.next() orelse return;
                // const u32_line_n: u32 = std.fmt.parseInt(u32, line, 10) catch return;
                // _ = indents.next().?;
                // const fn_name = indents.next().?;
                // const err_str = try std.fmt.allocPrint(reverb.arena, "{any}", .{error.MethodNotSupported});
                // const function_name = try std.fmt.allocPrint(reverb.arena, "{s}", .{fn_name[0 .. fn_name.len - 2]});
                // const file_name_alloc = try std.fmt.allocPrint(reverb.arena, "{s}", .{file_name});
                // _ = Tripwire.Error{
                //     .timestamp = std.time.timestamp(),
                //     .error_name = err_str,
                //     .line = u32_line_n,
                //     .file = file_name_alloc,
                //     .request = ctx_pm.path,
                //     .function = function_name,
                // };
                // Reverb.instance.tripwire.recordError(payload);
                return error.RouteNotSupported;
            }
            if (entry.?.route_func == null) {
                return error.MethodNotSupported;
            }
            const entry_fn = entry.?.route_func.?.handler_func;
            const middlewares = entry.?.route_func.?.middlewares;
            const param_args_op = entry.?.param_args;
            if (param_args_op) |param_args| {
                if (param_args.items.len > 0) {
                    for (param_args.items) |param| {
                        // Path parameters are recorded in both places. They
                        // belong in `params` — that is what `ctx.param()`
                        // reads, and until now nothing populated it, so that
                        // accessor could never return a value. They are also
                        // still added to `query_params`, because that is
                        // where they used to land and handlers may read them
                        // through `ctx.queryParam()`.
                        passed_ctx.addParam(param.param, param.value) catch |err| {
                            try reverb.logger.err("AppendParam Error: {any}", .{err}, null);
                            return error.AppendParam;
                        };
                        passed_ctx.addQueryParam(param.param, param.value) catch |err| {
                            try reverb.logger.err("AppendQueryParam Error: {any}", .{err}, null);
                            return error.AppendQueryParam;
                        };
                    }
                }
            }

            if (middlewares.len > 0) {
                reverb.parseMiddleWare(0, entry_fn, middlewares, passed_ctx) catch return error.ParsingMiddleware;
            } else {
                entry_fn(passed_ctx) catch |err| {
                    // const ret_addr = @intFromPtr(entry_fn);
                    // const debug_info = std.debug.getSelfDebugInfo() catch @panic("Could not get debug_info");
                    // // 1) Prepare a big enough buffer on the stack
                    // // 1) Prepare a big enough buffer on the stack
                    // var buffer: [512]u8 = undefined;
                    // var stream = std.Io.Writer.fixed(&buffer);
                    // const writer = &stream;
                    //
                    // // 3) Call printSourceAtAddress into *your* writer
                    // const tty = std.io.tty.detectConfig(std.fs.File.stderr());
                    // try std.debug.printSourceAtAddress(debug_info, writer, ret_addr, tty);
                    // const outSlice = buffer[0..stream.end];
                    // const start = std.mem.indexOf(u8, outSlice, "src") orelse std.mem.indexOf(u8, outSlice, "std") orelse 0;
                    // const src = buffer[start..stream.end];
                    // var sections = std.mem.splitScalar(u8, src, ':');
                    // var indents = std.mem.splitScalar(u8, src, '\n');
                    // const file_name = sections.next() orelse return;
                    // const file_name_alloc = try std.fmt.allocPrint(reverb.arena, "{s}", .{file_name});
                    // const line = sections.next() orelse return;
                    // const u32_line_n: u32 = try std.fmt.parseInt(u32, line, 10);
                    // _ = indents.next().?;
                    // const fn_name = indents.next().?;
                    // const err_str = try std.fmt.allocPrint(reverb.arena, "{any}", .{error.MethodNotSupported});
                    // const function_name = try std.fmt.allocPrint(reverb.arena, "{s}", .{fn_name[0 .. fn_name.len - 2]});
                    // _ = Tripwire.Error{
                    //     .timestamp = std.time.timestamp(),
                    //     .error_name = err_str,
                    //     .line = u32_line_n,
                    //     .file = file_name_alloc,
                    //     .request = ctx_pm.path,
                    //     .function = function_name,
                    // };
                    // Reverb.instance.tripwire.recordError(payload);
                    return err;
                };
            }
        }

        // Radix is a Radix tree routes is a hashmap with the method, each method has a radix tree
        pub fn getRoute(t: *Reverb, ctx_pm: Ctx_pm) !?HandlerFunc {
            const idx = MethodLookup.first_char[ctx_pm.method[0]];
            var radix = t.routes[idx];
            // var op_method_rdx_tree: ?Radix = null;
            // op_method_rdx_tree = reverb.routes.get(ctx_pm.method);
            // var rdx_tree = op_method_rdx_tree orelse return null;
            // // const path = try reverb.arena.dupe(u8, ctx_pm.path);
            const entry = try radix.searchRoute(ctx_pm.path);
            if (entry == null) {
                return error.MethodNotSupported;
            }
            if (entry.?.route_func == null) {
                return error.MethodNotSupported;
            }
            const entry_fn: HandlerFunc = @ptrCast(entry.?.route_func.?.handler_func);
            // return apiTest;
            return entry_fn;
        }

        // fn createContext(reverb: *Reverb, comptime T: type, data: T) !Context {
        //     const ctx = try Context.init(reverb.arena, data);
        //     return ctx;
        // }

        /// This is the Cors struct default set to null
        pub var cors: ?Cors = null;
        pub fn new(target: *Reverb, config: Config, arena: Allocator) !void {
            var routes: [method_count]Radix = undefined;
            for (&routes) |*radix| try radix.init(arena);

            // An optional field, so existing Config types keep loom's own
            // default of 0.0.0.0 and only callers that ask for a specific
            // interface get one.
            const server_addr = if (@hasField(Config, "host")) config.host else "0.0.0.0";

            var loom: Loom(*Reverb) = undefined;
            try loom.new(.{
                .server_addr = server_addr,
                .server_port = config.port,
                .max = config.max,
                .max_body_size = config.max_body_size,
                // How long a deferred request may wait for its reply.
                .reply_timeout_ms = if (@hasField(Config, "reply_timeout_ms"))
                    config.reply_timeout_ms
                else
                    (loompkg.Loom(*Reverb).Config{}).reply_timeout_ms,
            }, arena, target);

            var logger: Logger = undefined;
            logger.init();
            // Buckets.init(arena);

            // var buckets_thread = try std.Thread.spawn(.{}, Buckets.loop, .{});
            // buckets_thread.detach();

            target.* = .{
                .arena = arena,
                .routes = routes,
                .logger = logger,
                .loom = loom,
                .config = config,
                .context_pool = Abstractions.ManagedMemoryPool(Context).init(arena),
                .context_slots = try arena.alloc(*Context, config.max),
                .request_buffers = try arena.alloc(RequestBuffer, config.max),
                .recv_scratch = try arena.alloc(u8, MAX_RECV_SIZE),
            };

            for (target.request_buffers) |*request_buffer| {
                request_buffer.* = .{};
            }

            // `getAllRoutes` is a plain handler with no path back to its
            // server, so it reaches the endpoint lists through this pointer.
            Metrics.active_end_points = &target.end_points;

            for (0..target.context_slots.len) |i| {
                const ctx_op = try target.context_pool.create();
                ctx_op.* = try Context.init(
                    target.arena,
                    "",
                    "",
                    null,
                    null,
                    ContentType.None,
                    null,
                    20,
                );
                ctx_op.defer_hook = .{ .server = target, .deferFn = deferReplyHook };
                target.context_slots[i] = ctx_op;
            }
        }

        /// Tears the server down. Call it once `listen` has returned, and
        /// after every `Workers` pool that may still `send` a reply has
        /// been `deinit`ed: loom's teardown runs the replies they posted,
        /// which find their connections closed and free themselves.
        pub fn deinit(self: *Reverb) void {
            // Clear the signal handler's target first: once this instance is
            // torn down, a late signal must not reach it.
            if (signal_target == self) signal_target = null;
            if (Metrics.active_end_points == &self.end_points) {
                Metrics.active_end_points = null;
            }

            // First, while everything a reply task might touch still
            // exists: loom closes every connection and then runs the
            // replies posted after the loop stopped.
            self.loom.deinit();

            // Contexts are pooled one per connection slot and allocate
            // buffers at startup; nothing used to release them.
            for (self.context_slots) |ctx| {
                ctx.deinit();
            }
            self.arena.free(self.context_slots);

            for (&self.routes) |*radix| {
                radix.deinit();
            }
            for (self.request_buffers) |*request_buffer| {
                request_buffer.reset(self.arena);
            }
            self.arena.free(self.request_buffers);
            inline for (@typeInfo(EndPoints).@"struct".field_names) |name| {
                if (@field(self.end_points, name)) |paths| {
                    for (paths) |path| self.arena.free(path);
                    self.arena.free(paths);
                }
            }
        }

        fn getOrCreateContextForClient(reverb: *Reverb, client: *Client) !*Context {
            const slot_index = client.slot;
            if (slot_index >= reverb.context_slots.len) return error.ContextSlotOutOfRange;
            return reverb.context_slots[slot_index];
        }

        pub fn process(reverb: *Reverb, new_client: *Client, new_recv_data: []const u8) !void {
            handle(reverb, new_client, new_recv_data) catch |err| {
                return err;
            };
        }

        pub fn useWss(reverb: *Reverb, wss_config: WSS.Config) !void {
            reverb.wss = try WSS.init(wss_config);
        }

        pub fn useTripwire(reverb: *Reverb) !void {
            reverb.tripwire.init(&reverb.arena);
        }
        //
        fn initMetrics(reverb: *Reverb) !void {
            // try metrics.mapRoutes();
            try reverb.addRoute("/metrics/allroutes", .GET, getAllRoutes, &[_]MiddleFunc{});
            try reverb.addRoute("/metrics/healthcheck", .GET, healthCheck, &[_]MiddleFunc{});
            // try nimbus.addRoute("/metrics/allroutes", "GET", Metrics.allEndPoints, &[_]MiddleFunc{});
            // try nimbus.addRoute("/metrics/server-status", "GET", dashboard.serverStatus, &[_]MiddleFunc{});
            // try nimbus.addRoute("/dashboard/request-metrics", "GET", dashboard.requestMetrics, &[_]MiddleFunc{});
        }

        pub fn useCors(_: *Reverb, corsConfig: Cors) !void {
            cors = corsConfig;
            use_cors = true;
        }

        /// Serves the files directly in `dir` (relative to the working
        /// directory) at `/dir/<file>`: `useStatic("assets")` answers
        /// `GET /assets/logo.svg` with `./assets/logo.svg`. Folders inside
        /// `dir` are not served; call it once for each.
        pub fn useStatic(reverb: *Reverb, dir: []const u8) !void {
            const path = try std.fmt.allocPrint(reverb.arena, "/{s}/:file", .{std.mem.trim(u8, dir, "/")});
            defer reverb.arena.free(path);
            try reverb.addRoute(path, .GET, staticHandler, &[_]MiddleFunc{});
        }

        fn staticHandler(ctx: *Context) !void {
            const requested = ctx.param("file") orelse return ctx.ERROR(404, "Not found");
            const name = std.Uri.percentDecodeInPlace(try ctx.requestAllocator().dupe(u8, requested.value));
            // Only a name in the folder itself: no way up, down or out of it.
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or
                std.mem.indexOfAny(u8, name, "/\\\x00") != null) return ctx.ERROR(404, "Not found");

            // All but the last segment is the path `useStatic` registered.
            // `route` still has the query string, which may hold slashes too.
            const route = ctx.route[0 .. std.mem.indexOfScalar(u8, ctx.route, '?') orelse ctx.route.len];
            const folder = route[0 .. std.mem.lastIndexOfScalar(u8, route, '/') orelse 0];
            const path = try std.fmt.allocPrint(ctx.requestAllocator(), ".{s}/{s}", .{ folder, name });

            const io = ctx.client.?.io;
            const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return ctx.ERROR(404, "Not found");
            const stat = file.stat(io) catch |err| {
                file.close(io);
                return err;
            };
            if (stat.kind != .file) {
                file.close(io);
                return ctx.ERROR(404, "Not found");
            }
            // Loom closes the file once it is sent.
            try ctx.FILE(file);
        }

        /// Backing store for the assembled CORS header block.
        ///
        /// `Context.cors_headers` is a global holding a slice of this, read
        /// on every preflight for the life of the process, so the buffer
        /// cannot be a local of `prepare`.
        var cors_header_buffer: [4096]u8 = undefined;

        /// Applies configuration that has to be in place before the first
        /// request is served. Idempotent, and called by both `listen` and
        /// `bindListener`.
        fn prepare(reverb: *Reverb) !void {
            _ = reverb;
            if (use_cors) {
                var str_builder = StringBuilder.new(&cors_header_buffer);
                try cors.?.checkHeadersStr(&str_builder);
                // Emitting a half-built CORS block would silently relax the
                // policy the caller configured, so refuse to start instead.
                if (str_builder.overflowed) return error.CorsHeadersTooLarge;
                Context.cors_headers = str_builder.slice();
            }
        }

        /// Runs the event loop until `stop` is called.
        ///
        /// # Returns:
        /// !void.
        pub fn listen(reverb: *Reverb) !void {
            try reverb.prepare();
            try reverb.loom.serve();
        }

        /// Binds and arms the listening socket without entering the event
        /// loop.
        ///
        /// Split out from `listen` so a caller can read `boundPort` before
        /// the loop takes over the thread — which is what makes
        /// `port = 0` (an ephemeral, kernel-assigned port) usable, and what
        /// lets a test bind first and connect without racing the server.
        /// Idempotent.
        pub fn bindListener(reverb: *Reverb) !void {
            try reverb.prepare();
            try reverb.loom.bindListener();
        }

        /// The port the listener actually bound to. Only meaningful after
        /// `bindListener` or `listen`.
        pub fn boundPort(reverb: *Reverb) !u16 {
            return reverb.loom.boundPort();
        }

        /// The instance a received signal should stop.
        ///
        /// A signal handler cannot take arguments, so the target has to be
        /// reachable from a global. Only one server per process can install
        /// handlers; `installSignalHandlers` reports a conflict rather than
        /// silently overwriting.
        var signal_target: ?*Reverb = null;

        // The signal-number type is platform-specific (an enum on Darwin, an
        // integer elsewhere), so it is taken from `Sigaction` rather than
        // spelled out.
        fn handleShutdownSignal(_: posix.SIG) callconv(.c) void {
            // Only async-signal-safe work here: an atomic store and a write
            // to the wake pipe, both of which `stop` is careful to keep safe.
            if (signal_target) |target| target.stop();
        }

        /// Installs `SIGTERM` and `SIGINT` handlers that stop this server.
        ///
        /// Without this a container runtime's `SIGTERM` kills the process
        /// outright, dropping in-flight responses; with it, `listen` returns
        /// and the caller's `deinit` runs. `SIGPIPE` is also ignored, so a
        /// client that disconnects mid-response surfaces as `EPIPE` on write
        /// instead of killing the process.
        pub fn installSignalHandlers(reverb: *Reverb) !void {
            if (signal_target != null and signal_target != reverb) {
                return error.SignalHandlersAlreadyInstalled;
            }
            signal_target = reverb;

            var action = posix.Sigaction{
                .handler = .{ .handler = handleShutdownSignal },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(posix.SIG.TERM, &action, null);
            posix.sigaction(posix.SIG.INT, &action, null);

            var ignore = posix.Sigaction{
                .handler = .{ .handler = posix.SIG.IGN },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(posix.SIG.PIPE, &ignore, null);
        }

        /// Asks the event loop to finish, so `listen` returns.
        ///
        /// Safe to call from another thread while the loop is blocked in
        /// the poller, and safe to call from a signal handler: it only
        /// stores an atomic flag and writes to the wake pipe. Also safe to
        /// call before the loop starts, and more than once.
        ///
        /// In-flight connections are torn down by `deinit`, not here.
        pub fn stop(reverb: *Reverb) void {
            reverb.loom.stop();
        }

        pub fn handle(
            reverb: *Reverb,
            client: *Client,
            recv_data: []const u8,
        ) !void {
            if (recv_data.len == 0) {
                // Browsers (or firefox?) attempt to optimize for speed
                // by opening a connection to the server once a user highlights
                // a link, but doesn't start sending the request until it's
                // clicked. The request eventually times out so we just
                // go agane.
                // try reverb.logger.warn("Got connection but no header!", .{}, @src());
                return;
            }

            if (client.client_type == .WebSocket) {
                return reverb.handleWebSocket(client, recv_data);
            }

            if (client.slot >= reverb.request_buffers.len) return error.ContextSlotOutOfRange;
            const request_buffer = &reverb.request_buffers[client.slot];

            // A single read can carry a fragment of one request, exactly
            // one, or several pipelined back to back. Buffer the bytes, then
            // serve every complete request they now contain; whatever is
            // left over stays for the next read.
            const max_request_size = Reverb.MAX_RECV_SIZE + helpers.MAX_HEADER_SIZE;
            request_buffer.append(reverb.arena, client, recv_data, max_request_size) catch |err| {
                request_buffer.reset(reverb.arena);
                const ctx = reverb.context_slots[client.slot];
                defer ctx.clear();
                ctx.client = client;
                try respondToFramingError(ctx, err);
                return err;
            };

            try reverb.serveBuffered(client);
        }

        fn handleWebSocket(reverb: *Reverb, client: *Client, recv_data: []const u8) !void {
            const recv_buf = reverb.recv_scratch;
            const ctx = reverb.context_slots[client.slot];
            defer ctx.clear();
            ctx.client = client;

            if (recv_data.len > recv_buf.len) return error.MalformedRequest;
            @memcpy(recv_buf[0..recv_data.len], recv_data[0..]);
            ctx.client.?.msg = recv_buf[0..recv_data.len];

            var ws = client.ws orelse {
                print("Parser not found\n", .{});
                return;
            };

            // Feed the received data into the parser
            ws.parser.feed(recv_buf[0..recv_data.len]) catch |err| {
                print("Parser feed error: {any}\n", .{err});
                return;
            };

            // Now try to parse the message
            const message = ws.receiveMessage(true) catch |err| {
                if (err == error.IncompleteFrame) {
                    // Need more data - this is normal, just wait for next recv
                    return;
                }
                print("Parser ReceiveMessage WebSocket: Error: {any}\n", .{err});
                return;
            };

            var wss: WSS = reverb.wss orelse {
                std.debug.print("No wss\n", .{});
                return;
            };

            try wss.onMessage(ws, message, ctx);
        }

        /// Serves every complete request in `client`'s request buffer, in
        /// order, stopping early at one whose reply was deferred.
        ///
        /// Called after each read, and again once a deferred reply has been
        /// sent, for whatever was pipelined behind it.
        fn serveBuffered(reverb: *Reverb, client: *Client) !void {
            const recv_buf = reverb.recv_scratch;
            const request_buffer = &reverb.request_buffers[client.slot];
            const ctx = reverb.context_slots[client.slot];

            defer ctx.clear();
            ctx.client = client;

            while (true) {
                const pending = request_buffer.bytes();
                if (pending.len == 0) break;

                if (!helpers.isSupportedHttpMethodPrefix(pending)) {
                    request_buffer.reset(reverb.arena);
                    try respondToFramingError(ctx, error.MalformedRequest);
                    return error.MalformedRequest;
                }

                const request_len = helpers.expectedHttpRequestLength(
                    pending,
                    Reverb.MAX_RECV_SIZE,
                ) catch |err| {
                    request_buffer.reset(reverb.arena);
                    try respondToFramingError(ctx, err);
                    return err;
                } orelse break; // Incomplete; wait for more bytes.

                // Copied out before serving: a handler may write a response,
                // and the write path can grow the same buffer underneath us.
                if (request_len > recv_buf.len) {
                    request_buffer.reset(reverb.arena);
                    try respondToFramingError(ctx, error.RequestTooLarge);
                    return error.RequestTooLarge;
                }
                @memcpy(recv_buf[0..request_len], pending[0..request_len]);
                request_buffer.consume(request_len);

                // A chunked body is decoded in place, so handlers always see
                // the real bytes rather than the chunk framing. The decoded
                // length replaces the absent Content-Length.
                var body_len: ?usize = null;
                const head_end = helpers.findCRLFCRLF(recv_buf[0..request_len]);
                if (head_end) |end| {
                    if (helpers.isChunked(recv_buf[0..end])) {
                        body_len = helpers.decodeChunkedBody(recv_buf[end + 4 .. request_len]) catch |err| {
                            try respondToFramingError(ctx, err);
                            return err;
                        };
                    }
                }

                // Each pipelined request gets a clean context.
                ctx.clear();
                ctx.client = client;
                try serveRequest(reverb, client, ctx, recv_buf[0..request_len], body_len);

                // The reply answers this one later. Whatever is pipelined
                // behind it stays buffered until then (and reads are paused,
                // so nothing more arrives): serving it now would answer
                // out of order.
                if (ctx.deferred) return;

                // A client that asked to close gets closed, and anything it
                // pipelined behind that request is discarded -- it told us it
                // was done.
                if (ctx.close_requested) {
                    reverb.closeWhenDrained(client);
                    request_buffer.reset(reverb.arena);
                    return;
                }
            }
        }

        /// `Context.deferReply`, with the server in hand.
        fn deferReplyHook(server: *anyopaque, ctx: *Context) anyerror!*Reply {
            const reverb: *Reverb = @ptrCast(@alignCast(server));
            const client = ctx.client orelse return error.NoClient;

            var cookie_buf: [2048]u8 = undefined;
            const reply = try Reply.create(reverb.reply_allocator, .{
                .server = reverb,
                .post = postReply,
                .run = runReply,
                .slot = client.slot,
                .generation = client.generation,
                .close_requested = ctx.close_requested,
                .allow_headers = ctx.http_header.accept_control_request_headers,
                .cookies = try Context.renderCookies(ctx.cookies, &cookie_buf),
            });

            // Nothing pipelined behind this request may be served before
            // it is answered, and the connection is now quiet by design.
            client.pauseReads() catch |err| {
                reply.destroy();
                // Reads are in an unknown state; the connection cannot be
                // served correctly any more.
                reverb.loom.closeClient(client);
                return err;
            };
            reverb.loom.awaitReply(client);
            return reply;
        }

        fn postReply(server: *anyopaque, task: *loompkg.Task) void {
            const reverb: *Reverb = @ptrCast(@alignCast(server));
            reverb.loom.post(task);
        }

        /// Runs on the loop thread, for each reply `send` posted.
        fn runReply(task: *loompkg.Task) void {
            const reply: *Reply = @fieldParentPtr("task", task);
            const reverb: *Reverb = @ptrCast(@alignCast(reply.server));
            defer reply.destroy();
            reverb.deliverReply(reply);
        }

        fn deliverReply(reverb: *Reverb, reply: *Reply) void {
            // Gone if it closed meanwhile -- hung up, timed out, or the
            // server shutting down -- even if a new connection has since
            // taken its slot.
            const client = reverb.loom.clientAt(reply.slot, reply.generation) orelse return;

            const response = reply.render() orelse {
                // `send` could not allocate a response. Closing tells the
                // client at once instead of after the reply timeout.
                reverb.loom.closeClient(client);
                return;
            };
            client.write(response) catch {
                reverb.loom.closeClient(client);
                return;
            };
            reverb.loom.finishReply(client);

            if (reply.close_requested) {
                reverb.closeWhenDrained(client);
                reverb.request_buffers[client.slot].reset(reverb.arena);
                return;
            }

            client.resumeReads() catch {
                reverb.loom.closeClient(client);
                return;
            };

            // Requests that arrived pipelined behind the deferred one are
            // already buffered, so no read will come along to serve them.
            reverb.serveBuffered(client) catch {
                reverb.loom.closeClient(client);
            };
        }

        /// Closes the connection once its response has finished sending.
        ///
        /// Closing while a write is still draining would truncate the
        /// response, so a connection with bytes still in flight is left to
        /// loom's idle timeout instead.
        fn closeWhenDrained(reverb: *Reverb, client: *Client) void {
            if (client.isWriting()) return;
            reverb.loom.closeClient(client);
        }

        /// Writes the status that corresponds to a framing failure.
        fn respondToFramingError(ctx: *Context, err: anyerror) !void {
            const resp = switch (err) {
                error.BodyTooLarge, error.RequestTooLarge => "HTTP/1.1 413 Request Entity Too Large\r\n" ++
                    "Content-Type: text/html\r\n" ++
                    "Content-Length: 0\r\n\r\n",
                error.HeaderTooLarge => "HTTP/1.1 431 Request Header Fields Too Large\r\n" ++
                    "Content-Type: text/html\r\n" ++
                    "Content-Length: 0\r\n\r\n",
                // `chunked` is supported; any other coding is not. 411 tells
                // the client to send a Content-Length instead of guessing.
                error.UnsupportedTransferEncoding => "HTTP/1.1 411 Length Required\r\n" ++
                    "Content-Type: text/html\r\n" ++
                    "Content-Length: 0\r\n" ++
                    "Connection: close\r\n\r\n",
                else => "HTTP/1.1 400 Bad Request\r\n" ++
                    "Content-Type: text/html\r\n" ++
                    "Content-Length: 0\r\n\r\n",
            };
            ctx.RAW(resp) catch |write_err| return write_err;
        }

        /// Parses and routes one complete request.
        ///
        /// `request_data` holds exactly one request, already framed by
        /// `handle`. `decoded_body_len`, when set, is the length of a
        /// chunked body that `handle` has already decoded in place, and
        /// stands in for the `Content-Length` such a request does not carry.
        fn serveRequest(
            reverb: *Reverb,
            client: *Client,
            ctx: *Context,
            request_data: []const u8,
            decoded_body_len: ?usize,
        ) !void {
            var ctx_pm = Ctx_pm{};
            ctx.client.?.msg = request_data;

            // switching to a http_header inside ctx reduces by 10k req/s
            helpers.parseHeaders(request_data, &ctx_pm, &ctx.http_header) catch |err| {
                print("Malformed Request: {any} {any}\n", .{ err, error.ParsingHeaders });
                print("recv_buf[0..recv_data.len] {s}\n", .{request_data});
                const resp = "HTTP/1.1 404 MALFORMED REQUEST\r\n" ++
                    "Content-Type: text/html\r\n" ++
                    "Content-Length: 0\r\n\r\n";
                ctx.RAW(resp) catch |write_err| {
                    print("Client Write Error: {any}\n", .{write_err});
                };
                return error.MalformedRequest;
            };

            // we need to consider this;
            ctx.method = ctx_pm.method;
            ctx.route = ctx_pm.path;
            ctx.http_header.path = ctx_pm.path;
            ctx.http_header.method = ctx_pm.method;
            const http_header = ctx.http_header;

            if (http_header.content_length > reverb.loom.config.max_body_size) {
                reverb.logger.err("Request body too large", .{}, null) catch |log_err| {
                    std.log.err("-----{any}", .{log_err});
                };
                const resp = "HTTP/1.1 413 Request body too large\r\n" ++
                    "Content-Type: text/html\r\n" ++
                    "Content-Length: 0\r\n";
                ctx.RAW(resp) catch |write_err| {
                    print("Client Write Error: {any}\n", .{write_err});
                };
                return;
            }

            ctx.close_requested = helpers.wantsConnectionClose(
                http_header.request_line,
                http_header.connection,
            );

            const body_len = decoded_body_len orelse http_header.content_length;
            if (body_len > 0) {
                ctx.content_length = body_len;
                if (http_header.body.len < body_len) return error.MalformedRequest;
                ctx.payload = http_header.body[0..body_len];
                ctx.http_payload = ctx.payload;
            }

            if (request_data[0] == 'O') {
                try ctx.OPTIONS();
                return;
            }

            if (helpers.findIndex(http_header.connection, 'U') != null) {
                const result = try WebSocket.handleUpgrade(http_header.ws_client_key, null);

                var response_buf: [512]u8 = undefined;
                const response = try WebSocket.buildUpgradeResponse(result, &response_buf);
                try client.write(response);

                const ws: *WebSocket = reverb.arena.create(WebSocket) catch unreachable;
                ws.* = WebSocket.init(
                    client,
                    reverb.arena,
                    reverb.loom.config.max_body_size,
                    .{},
                    // result.deflate_config, // <-- Pass the negotiated config here!
                ) catch |err| {
                    print("Error: {any}\n", .{err});
                    return;
                };

                client.state = .Idle;
                client.client_type = .WebSocket;
                client.ws = ws;

                var wss: WSS = reverb.wss orelse {
                    std.debug.print("No wss\n", .{});
                    return;
                };

                try wss.onConnection(client.ws.?, ctx);
                return;
            }

            if (http_header.cookie_str.len > 0) {
                helpers.parseCookies(ctx, http_header.cookie_str) catch {
                    // reverb.logger.err("Cookie parsing {any}\n", .{ err }) catch |log_err| {
                    //     std.log.err("Cookie {any}", .{log_err});
                    // };
                };
            }

            const lookup_route_op = blk: {
                break :blk helpers.parseParams(ctx, ctx_pm.path) catch |err| {
                    reverb.logger.err("Params parsing error: {any}", .{err}, null) catch |log_err| {
                        std.log.err("Lookup {any}", .{log_err});
                    };
                    break :blk null; // or some default ParamDetails value
                };
            };
            if (lookup_route_op) |lookup_route| {
                ctx_pm.path = lookup_route;
            }

            ctx.http_header = http_header;

            reverb.callRoute(ctx_pm, ctx) catch |err| {
                reverb.logger.err("{any} Method: {s} Path: {s}", .{ err, ctx_pm.method, ctx_pm.path }, null) catch |log_err| {
                    std.log.err("Logger Error: {any}", .{log_err});
                };
                // The reply owns the response. Answering here as well would
                // send two responses to one request.
                if (ctx.deferred) return;

                // A route that does not exist is the client's mistake; a
                // handler that failed is the server's.
                const status: u16 = switch (err) {
                    error.RouteNotSupported, error.MethodNotSupported, error.SearchRoute => 404,
                    else => 500,
                };
                ctx.ERROR(status, "") catch |write_err| {
                    return write_err;
                };
                // Deliberately not an error: loom closes the connection when
                // `process` fails, and a missing route is an ordinary
                // response to a well-formed request. Returning one here made
                // every 404 cost the client its connection.
                return;
            };
        }
    };
}
