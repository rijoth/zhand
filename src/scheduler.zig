//! Bounded concurrency helpers shared by the agent manager, race engine and SDK stdio server.
//! Zig 0.16 `Io` primitives are used for synchronization/tasks; callers own all allocations.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// Serializes access to an otherwise non-thread-safe allocator (for example an arena).
/// The wrapper itself is heap-stable: keep the `*LockedAllocator` alive for the allocator lifetime.
pub const LockedAllocator = struct {
    io: Io,
    backing: Allocator,
    mutex: Io.Mutex = .init,

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.backing.rawFree(memory, alignment, ret_addr);
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    pub fn allocator(self: *LockedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

/// Initialize a heap-stable locked allocator using `parent` for the small wrapper allocation.
/// Returns null only when `parent` cannot allocate the wrapper.
pub fn createLockedAllocator(io: Io, parent: Allocator, backing: Allocator) ?*LockedAllocator {
    const self = parent.create(LockedAllocator) catch return null;
    self.* = .{ .io = io, .backing = backing };
    return self;
}

/// Runs `func(ctx, item)` for every item with at most `max_concurrency` active at once.
/// Results are stored by caller index (`results[i]`), so deterministic call-order commit is
/// independent of completion order. `io.concurrent` may execute tasks on the shared thread pool;
/// there is never one OS thread per item.
pub fn concurrentMap(
    io: Io,
    allocator: Allocator,
    comptime Item: type,
    comptime Result: type,
    items: []const Item,
    results: []Result,
    max_concurrency: usize,
    ctx: anytype,
    comptime func: fn (@TypeOf(ctx), Item) Result,
) bool {
    if (results.len < items.len) return false;
    const limit = @max(1, @min(max_concurrency, items.len));
    if (items.len <= 1 or limit == 1) {
        for (items, 0..) |it, i| results[i] = func(ctx, it);
        return true;
    }
    const Future = Io.Future(Result);
    var futures = allocator.alloc(?Future, items.len) catch return false;
    defer allocator.free(futures);
    for (futures) |*f| f.* = null;
    var next: usize = 0;
    var first_unawaited: usize = 0;
    while (next < items.len or first_unawaited < items.len) {
        while (next < items.len) {
            var active: usize = 0;
            for (futures[first_unawaited..next]) |f| if (f != null) {
                active += 1;
            };
            if (active >= limit) break;
            const i = next;
            const fut = io.concurrent(struct {
                fn run(c: @TypeOf(ctx), item: Item) Result {
                    return func(c, item);
                }
            }.run, .{ ctx, items[i] }) catch break;
            futures[i] = fut;
            next += 1;
        }
        // Await the oldest in-flight task in call order. Completion order does not affect output.
        if (first_unawaited < next) {
            if (futures[first_unawaited]) |*fut| {
                results[first_unawaited] = fut.await(io);
                futures[first_unawaited] = null;
            }
            first_unawaited += 1;
        } else if (next < items.len) {
            // `io.concurrent` refused a unit of concurrency: run the next item inline.
            results[next] = func(ctx, items[next]);
            next += 1;
            first_unawaited = next;
        } else break;
    }
    return true;
}

test "locked allocator serializes access and concurrentMap preserves call-order results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    const locked = createLockedAllocator(io, std.testing.allocator, arena.allocator()) orelse return error.OutOfMemory;
    defer std.testing.allocator.destroy(locked);
    const a = locked.allocator();
    const s = try a.dupe(u8, "locked");
    try std.testing.expectEqualStrings("locked", s);

    const Ctx = struct {
        fn work(ctx: *@This(), n: usize) usize {
            ctx.io.sleep(.fromMilliseconds(2), .awake) catch {};
            return n * n;
        }
        io: Io,
    };
    const items = [_]usize{ 4, 1, 3, 2 };
    var results: [4]usize = undefined;
    var ctx = Ctx{ .io = io };
    try std.testing.expect(concurrentMap(io, std.testing.allocator, usize, usize, &items, &results, 2, &ctx, Ctx.work));
    try std.testing.expectEqualSlices(usize, &.{ 16, 1, 9, 4 }, &results);
}
