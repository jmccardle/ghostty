const std = @import("std");
const testing = std.testing;
const lib = @import("../lib.zig");
const Screen = @import("../Screen.zig");
const ScreenSet = @import("../ScreenSet.zig");
const hyperlink = @import("../hyperlink.zig");
const terminal_c = @import("terminal.zig");
const Result = @import("result.zig").Result;

/// C: GhosttyTerminalCursorState
///
/// An owned copy of a terminal's cursor state, taken out of band: saving
/// and restoring it never touches the DECSC/DECRC slot, which is itself part
/// of what is saved.
pub const CCursorState = ?*CursorState;

pub const CursorState = struct {
    alloc: std.mem.Allocator,

    /// The terminal it was saved from. Only compared, never dereferenced,
    /// so the state may outlive the terminal.
    terminal: *const anyopaque,
    screen_key: ScreenSet.Key,
    screen_generation: usize,

    /// The live cursor, with the same fields DECSC saves.
    cursor: Screen.SavedCursor,

    /// The DECSC/DECRC slot of the screen.
    saved_cursor: ?Screen.SavedCursor,

    /// The open OSC 8 hyperlink, owned (duplicated with `alloc`).
    hyperlink: ?hyperlink.Hyperlink,

    /// The character REP repeats.
    previous_char: ?u21,
};

pub fn save(
    terminal_: terminal_c.Terminal,
    out_: ?*CCursorState,
) callconv(lib.calling_conv) Result {
    const out = out_ orelse return .invalid_value;
    out.* = null;
    const wrapper = terminal_ orelse return .invalid_value;
    const t = wrapper.terminal;
    const screen = t.screens.active;
    const alloc = t.gpa();

    const link: ?hyperlink.Hyperlink = if (screen.cursor.hyperlink) |l|
        l.dupe(alloc) catch return .out_of_memory
    else
        null;
    const state = alloc.create(CursorState) catch {
        if (link) |l| l.deinit(alloc);
        return .out_of_memory;
    };
    state.* = .{
        .alloc = alloc,
        .terminal = wrapper,
        .screen_key = t.screens.active_key,
        .screen_generation = t.screens.generation(t.screens.active_key),
        .cursor = .{
            .x = screen.cursor.x,
            .y = screen.cursor.y,
            .style = screen.cursor.style,
            .protected = screen.cursor.protected,
            .pending_wrap = screen.cursor.pending_wrap,
            .origin = t.modes.get(.origin),
            .charset = screen.charset,
        },
        .saved_cursor = screen.saved_cursor,
        .hyperlink = link,
        .previous_char = t.previous_char,
    };
    out.* = state;
    return .success;
}

pub fn restore(
    terminal_: terminal_c.Terminal,
    state_: CCursorState,
) callconv(lib.calling_conv) Result {
    const wrapper = terminal_ orelse return .invalid_value;
    const state = state_ orelse return .invalid_value;
    if (state.terminal != @as(*const anyopaque, wrapper)) return .invalid_value;
    const t = wrapper.terminal;
    if (t.screens.active_key != state.screen_key or
        t.screens.generation(state.screen_key) != state.screen_generation)
        return .invalid_value;
    const screen = t.screens.active;
    const c = state.cursor;

    // The parts that cannot fail, as DECRC restores them.
    screen.charset = c.charset;
    t.modes.set(.origin, c.origin);
    screen.cursor.protected = c.protected;
    screen.cursorAbsolute(@min(c.x, t.cols - 1), @min(c.y, t.rows - 1));
    screen.cursor.pending_wrap = c.pending_wrap;
    screen.saved_cursor = state.saved_cursor;
    t.previous_char = state.previous_char;

    // The pen and the hyperlink live in page memory at the cursor's
    // (restored) position and can fail to fit. A pen that fails falls back
    // to the default style, as DECRC does; a hyperlink that fails is closed.
    var result: Result = .success;
    screen.cursor.style = c.style;
    screen.manualStyleUpdate() catch {
        screen.cursor.style = .{};
        screen.manualStyleUpdate() catch unreachable;
        result = .out_of_memory;
    };
    if (state.hyperlink) |l| {
        screen.startHyperlinkResolved(l) catch {
            screen.endHyperlink();
            result = .out_of_memory;
        };
    } else screen.endHyperlink();

    screen.assertIntegrity();
    return result;
}

pub fn free(state_: CCursorState) callconv(lib.calling_conv) void {
    const state = state_ orelse return;
    if (state.hyperlink) |l| l.deinit(state.alloc);
    state.alloc.destroy(state);
}

fn testWrite(t: terminal_c.Terminal, s: []const u8) void {
    terminal_c.vt_write(t, s.ptr, s.len);
}

fn testCellChar(t: terminal_c.Terminal, x: u16, y: u32) u21 {
    const zt = terminal_c.zigTerminal(t).?;
    const pin = zt.screens.active.pages.pin(.{ .active = .{ .x = x, .y = y } }).?;
    return pin.rowAndCell().cell.codepoint();
}

test "cursor_state restores the cursor and leaves the DECSC slot alone" {
    var t: terminal_c.Terminal = null;
    try testing.expectEqual(Result.success, terminal_c.new(&lib.alloc.test_allocator, &t, 20, 6));
    defer terminal_c.free(t);

    // The program saves (4,1) with DECSC, moves away and sets a pen.
    testWrite(t, "\x1b[2;5H\x1b7\x1b[5;15H\x1b[1m");

    var state: CCursorState = null;
    try testing.expectEqual(Result.success, save(t, &state));
    defer free(state);

    // Out-of-band drawing that uses DECSC itself and changes the pen.
    testWrite(t, "\x1b7\x1b[1;1H\x1b[0;4m@\x1b8");
    testWrite(t, "\x1b[3;3H\x1b7");
    try testing.expectEqual(Result.success, restore(t, state));

    const zt = terminal_c.zigTerminal(t).?;
    const cur = zt.screens.active.cursor;
    try testing.expectEqual(@as(u16, 14), cur.x);
    try testing.expectEqual(@as(u16, 4), cur.y);
    try testing.expect(cur.style.flags.bold);
    try testing.expect(cur.style.flags.underline == .none);

    // The program's DECRC lands where it saved.
    testWrite(t, "\x1b8S");
    try testing.expectEqual(@as(u21, 'S'), testCellChar(t, 4, 1));
}

test "cursor_state restores REP's character and the open hyperlink" {
    var t: terminal_c.Terminal = null;
    try testing.expectEqual(Result.success, terminal_c.new(&lib.alloc.test_allocator, &t, 20, 6));
    defer terminal_c.free(t);

    testWrite(t, "\x1b]8;;http://example.com\x1b\\A");
    var state: CCursorState = null;
    try testing.expectEqual(Result.success, save(t, &state));
    defer free(state);

    testWrite(t, "\x1b]8;;\x1b\\\x1b[4;1HZ");
    try testing.expectEqual(Result.success, restore(t, state));

    // REP repeats the program's 'A', and the repeated cells carry its link.
    testWrite(t, "\x1b[2b");
    try testing.expectEqual(@as(u21, 'A'), testCellChar(t, 1, 0));
    try testing.expectEqual(@as(u21, 'A'), testCellChar(t, 2, 0));
    const zt = terminal_c.zigTerminal(t).?;
    try testing.expect(zt.screens.active.cursor.hyperlink != null);
    const pin = zt.screens.active.pages.pin(.{ .active = .{ .x = 2, .y = 0 } }).?;
    try testing.expect(pin.rowAndCell().cell.hyperlink);
    // The placed cell is not linked.
    const zpin = zt.screens.active.pages.pin(.{ .active = .{ .x = 0, .y = 3 } }).?;
    try testing.expect(!zpin.rowAndCell().cell.hyperlink);
}

test "cursor_state rejects another screen or terminal" {
    var t: terminal_c.Terminal = null;
    try testing.expectEqual(Result.success, terminal_c.new(&lib.alloc.test_allocator, &t, 10, 4));
    defer terminal_c.free(t);
    var t2: terminal_c.Terminal = null;
    try testing.expectEqual(Result.success, terminal_c.new(&lib.alloc.test_allocator, &t2, 10, 4));
    defer terminal_c.free(t2);

    var state: CCursorState = null;
    try testing.expectEqual(Result.invalid_value, save(null, &state));
    try testing.expectEqual(Result.invalid_value, save(t, null));
    try testing.expectEqual(Result.success, save(t, &state));
    defer free(state);

    try testing.expectEqual(Result.invalid_value, restore(t2, state));
    try testing.expectEqual(Result.invalid_value, restore(t, null));
    testWrite(t, "\x1b[?1049h");
    try testing.expectEqual(Result.invalid_value, restore(t, state));
    testWrite(t, "\x1b[?1049l");
    try testing.expectEqual(Result.success, restore(t, state));
    free(null);
}
