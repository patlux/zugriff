//! The bridge to Objective-C: messages, classes and strings through the
//! runtime's C functions, and work for the main thread through libdispatch
//! and the run loop.
//!
//! `msg` calls `objc_msgSend` with the C signature of the call, made from the
//! types of its arguments. The compiler cannot check that signature against
//! the method: every argument needs exactly the type the method declares
//! (`@as(objc.NSInteger, 2)`, never a bare `2`). Methods with variable
//! arguments (`stringWithFormat:`) cannot be called, they pass them
//! differently.
const std = @import("std");
const builtin = @import("builtin");

// Apple's names, as its headers and every AppKit example write them: the
// linter's casing rule is off for these lines only.
pub const Object = *opaque {};
pub const SEL = *opaque {}; // ziglint-ignore: Z032
pub const Class = *opaque {};
pub const Protocol = *opaque {};
pub const Ivar = *opaque {};
pub const Method = *opaque {};
/// A method's implementation: `fn (Object, SEL, …) callconv(.c) R`.
pub const Imp = *const anyopaque;

pub const BOOL = bool; // ziglint-ignore: Z032
pub const YES: BOOL = true; // ziglint-ignore: Z032
pub const NO: BOOL = false; // ziglint-ignore: Z032
pub const NSInteger = isize; // ziglint-ignore: Z032
pub const NSUInteger = usize; // ziglint-ignore: Z032
pub const CGFloat = f64; // ziglint-ignore: Z032

pub const CGPoint = extern struct { x: CGFloat = 0, y: CGFloat = 0 }; // ziglint-ignore: Z032
pub const CGSize = extern struct { width: CGFloat = 0, height: CGFloat = 0 }; // ziglint-ignore: Z032
pub const CGRect = extern struct { origin: CGPoint = .{}, size: CGSize = .{} }; // ziglint-ignore: Z032
/// Counted in UTF-16 units where it is a range of text; see `utf16Len`.
pub const NSRange = extern struct { // ziglint-ignore: Z032
    location: NSUInteger = 0,
    length: NSUInteger = 0,
};
pub const NSEdgeInsets = extern struct { // ziglint-ignore: Z032
    top: CGFloat = 0,
    left: CGFloat = 0,
    bottom: CGFloat = 0,
    right: CGFloat = 0,
};

// Looking up and replacing methods (`mac/intelligence.zig`).
pub extern "c" fn object_getClass(obj: Object) Class;
pub extern "c" fn class_getInstanceMethod(cls: Class, name: SEL) ?Method;
pub extern "c" fn class_addMethod(cls: Class, name: SEL, imp: Imp, types: [*:0]const u8) BOOL;
pub extern "c" fn method_getTypeEncoding(m: Method) ?[*:0]const u8;
pub extern "c" fn method_setImplementation(m: Method, imp: Imp) ?Imp;

extern "c" fn sel_registerName(name: [*:0]const u8) SEL;
extern "c" fn objc_getClass(name: [*:0]const u8) ?Class;
extern "c" fn objc_getProtocol(name: [*:0]const u8) ?Protocol;
extern "c" fn objc_allocateClassPair(superclass: Class, name: [*:0]const u8, extra_bytes: usize) ?Class;
extern "c" fn objc_registerClassPair(cls: Class) void;
extern "c" fn class_addProtocol(cls: Class, protocol: Protocol) BOOL;
extern "c" fn class_addIvar(cls: Class, name: [*:0]const u8, size: usize, log2_align: u8, types: [*:0]const u8) BOOL;
extern "c" fn class_getInstanceVariable(cls: Class, name: [*:0]const u8) ?Ivar;
extern "c" fn ivar_getOffset(ivar: Ivar) isize;
extern "c" fn objc_retain(obj: Object) Object;
extern "c" fn objc_release(obj: Object) void;
extern "c" fn objc_autorelease(obj: Object) Object;
extern "c" fn objc_autoreleasePoolPush() ?*anyopaque;
extern "c" fn objc_autoreleasePoolPop(token: ?*anyopaque) void;
// Called through a pointer of the call's own type (`send`), never as declared.
extern "c" fn objc_msgSend() void;
extern "c" fn objc_msgSendSuper() void;
extern "c" fn objc_msgSend_stret() void; // x86_64 only
extern "c" fn objc_msgSendSuper_stret() void; // x86_64 only

/// What the runtime returned for one name known at compile time. The lookup
/// takes a lock and hashes the name; it happens once per name, after that
/// the value is one load. Threads that meet here store the same value.
fn Cache(comptime T: type, comptime name: [:0]const u8, comptime lookUp: fn ([:0]const u8) T) type {
    return struct {
        // Every name has its own variable because `get` uses `name`: Zig
        // makes one type of instances that differ in nothing they use.
        var value: std.atomic.Value(?T) = .init(null);

        fn get() T {
            if (value.load(.acquire)) |found| return found;
            const found = lookUp(name);
            value.store(found, .release);
            return found;
        }
    };
}

/// The selector `name`, looked up once per process.
pub fn sel(comptime name: [:0]const u8) SEL {
    return Cache(SEL, name, selDynamic).get();
}

/// The selector for a name known only at run time, looked up every time.
pub fn selDynamic(name: [:0]const u8) SEL {
    return sel_registerName(name);
}

/// The class `name`, looked up once per process. It has to exist; use
/// `optionalClass` for one that may not.
pub fn class(comptime name: [:0]const u8) Class {
    return Cache(Class, name, requiredClass).get();
}

/// The class `name` if the process has it, looked up every time.
pub fn optionalClass(name: [:0]const u8) ?Class {
    return objc_getClass(name);
}

fn requiredClass(name: [:0]const u8) Class {
    return optionalClass(name) orelse std.debug.panic("Objective-C class {s} does not exist", .{name});
}

/// Sends `selector` to `target`, an `Object` or a `Class`, and returns the
/// answer as an `R`. `R` is an optional where the method may return nil.
pub fn msg(comptime R: type, target: anytype, comptime selector: [:0]const u8, args: anytype) R {
    const receiver: Object = switch (@TypeOf(target)) {
        Object => target,
        Class => @ptrCast(target),
        else => |T| @compileError("'" ++ selector ++ "' goes to an Object or a Class, not to " ++ @typeName(T)),
    };
    const f = if (comptime returnsInMemory(R)) &objc_msgSend_stret else &objc_msgSend;
    return send(R, f, receiver, selector, args);
}

/// Sends `selector` to `target` as `[super …]` does: the search for the
/// method starts at `superclass`, the superclass of the class whose method
/// makes the call (not of `target`'s class, which may be a subclass).
pub fn msgSuper(
    comptime R: type,
    target: Object,
    superclass: Class,
    comptime selector: [:0]const u8,
    args: anytype,
) R {
    const to: Super = .{ .receiver = target, .super_class = superclass };
    const f = if (comptime returnsInMemory(R)) &objc_msgSendSuper_stret else &objc_msgSendSuper;
    return send(R, f, &to, selector, args);
}

/// `struct objc_super`.
const Super = extern struct { receiver: Object, super_class: Class };

/// On x86_64, a struct of more than 16 bytes comes back in memory the caller
/// provides, and that call has a messenger of its own. arm64 has one for all.
fn returnsInMemory(comptime R: type) bool {
    return builtin.cpu.arch == .x86_64 and @sizeOf(R) > 16;
}

fn send(
    comptime R: type,
    messenger: *const fn () callconv(.c) void,
    receiver: anytype,
    comptime selector: [:0]const u8,
    args: anytype,
) R {
    const Signature = MessageFn(R, @TypeOf(receiver), @TypeOf(args), selector);
    const f: *const Signature = @ptrCast(messenger);
    return @call(.auto, f, .{ receiver, sel(selector) } ++ args);
}

/// The C function type of one message: `R (*)(Receiver, SEL, Args…)`.
fn MessageFn(comptime R: type, comptime Receiver: type, comptime Args: type, comptime selector: []const u8) type {
    const args = @typeInfo(Args).@"struct".field_types;
    var params: [args.len + 2]type = undefined;
    params[0] = Receiver;
    params[1] = SEL;
    for (args, params[2..]) |Arg, *param| {
        switch (@typeInfo(Arg)) {
            .comptime_int, .comptime_float, .null, .enum_literal => @compileError(
                "an argument of '" ++ selector ++ "' has no C type; write @as(T, …)",
            ),
            else => param.* = Arg,
        }
    }
    return @Fn(&params, &@splat(.{}), R, .{ .@"callconv" = .c });
}

/// `[Name alloc]`: the caller owns what the init message returns.
pub fn alloc(comptime class_name: [:0]const u8) Object {
    return msg(Object, class(class_name), "alloc", .{});
}

/// `[Name new]`: the caller owns it.
pub fn new(comptime class_name: [:0]const u8) Object {
    return msg(Object, class(class_name), "new", .{});
}

pub fn retain(obj: Object) void {
    _ = objc_retain(obj);
}

pub fn release(obj: Object) void {
    objc_release(obj);
}

/// Released when the innermost `Pool` goes.
pub fn autorelease(obj: Object) void {
    _ = objc_autorelease(obj);
}

/// An autorelease pool: `const pool = objc.Pool.push(); defer pool.pop();`
pub const Pool = struct {
    token: ?*anyopaque,

    pub fn push() Pool {
        return .{ .token = objc_autoreleasePoolPush() };
    }

    pub fn pop(p: Pool) void {
        objc_autoreleasePoolPop(p.token);
    }
};

const cf_encoding_utf8: u32 = 0x0800_0100;
const cf_encoding_latin1: u32 = 0x0201;
const byte_order_mark = "\u{feff}";

extern "c" fn CFStringCreateWithBytes(
    allocator: ?*anyopaque,
    bytes: [*]const u8,
    len: isize,
    encoding: u32,
    is_external: u8,
) ?Object;

/// `s` as an autoreleased `NSString`. Bytes that are not UTF-8 (a broken
/// file name) become one character each, as in Latin-1, instead of no string.
pub fn nsString(s: []const u8) Object {
    if (!std.unicode.utf8ValidateSlice(s)) return stringOf(s, cf_encoding_latin1);
    if (!std.mem.startsWith(u8, s, byte_order_mark)) return stringOf(s, cf_encoding_utf8);
    // CoreFoundation takes one byte order mark off the front. The string
    // would be shorter than the text and every range in it off by one, so
    // it gets one more to take.
    const marked = std.mem.concat(std.heap.c_allocator, u8, &.{ byte_order_mark, s }) catch
        @panic("out of memory for an NSString");
    defer std.heap.c_allocator.free(marked);
    return stringOf(marked, cf_encoding_utf8);
}

/// A CFString, which is an NSString, autoreleased.
fn stringOf(bytes: []const u8, encoding: u32) Object {
    const str = CFStringCreateWithBytes(null, bytes.ptr, @intCast(bytes.len), encoding, 0) orelse
        @panic("out of memory for an NSString");
    autorelease(str);
    return str;
}

/// The UTF-8 of `str`, up to its first NUL: empty for nil and for text that
/// has no UTF-8 (half a surrogate pair). It lives as long as `str` or the
/// innermost `Pool`, whichever goes first; copy it to keep it.
pub fn fromNSString(str: ?Object) []const u8 { // ziglint-ignore: Z032
    const utf8 = msg(?[*:0]const u8, str orelse return "", "UTF8String", .{}) orelse return "";
    return std.mem.span(utf8);
}

/// The length of `nsString(utf8)`, without making it: AppKit counts text
/// (`NSRange`) in UTF-16 units, where an emoji takes two or more.
pub fn utf16Len(utf8: []const u8) NSUInteger {
    if (!std.unicode.utf8ValidateSlice(utf8)) return utf8.len;
    var units: NSUInteger = 0;
    for (utf8) |b| {
        // One for the first byte of each character, one more where four
        // bytes start: those characters are a surrogate pair.
        units += @intFromBool(b & 0xc0 != 0x80);
        units += @intFromBool(b >= 0xf0);
    }
    return units;
}

pub const MethodSpec = struct {
    /// The selector, `"mouseDown:"`.
    name: [:0]const u8,
    imp: Imp,
    /// The type encoding: the return type, `@:` for the object and the
    /// selector, then the arguments. `v` void, `B` BOOL, `q` NSInteger, `Q`
    /// NSUInteger, `d` CGFloat, `@` object, `:` selector, `^v` pointer,
    /// `{CGRect={CGPoint=dd}{CGSize=dd}}`, `{_NSRange=QQ}`.
    types: [:0]const u8,
};

pub const ClassSpec = struct {
    name: [:0]const u8,
    superclass: [:0]const u8 = "NSObject",
    /// A protocol the process does not know is left out: AppKit asks its
    /// delegates for their methods, and one that nothing in the process
    /// refers to is not there to be named.
    protocols: []const [:0]const u8 = &.{},
    methods: []const MethodSpec = &.{},
};

/// Where an object of a `defineClass` class keeps its Zig pointer.
const zig_ivar = "zugriff_zig";

/// The class `spec` describes, made on the first call; later calls return
/// that one. Its objects hold one Zig pointer (`setZig`, `getZig`).
pub fn defineClass(spec: ClassSpec) Class {
    if (optionalClass(spec.name)) |existing| return existing;
    const superclass = requiredClass(spec.superclass);
    const cls = objc_allocateClassPair(superclass, spec.name, 0) orelse
        std.debug.panic("Objective-C class {s} cannot be made", .{spec.name});
    // A subclass of such a class shares the pointer with it.
    if (class_getInstanceVariable(superclass, zig_ivar) == null) {
        const log2_align = std.math.log2_int(usize, @alignOf(?*anyopaque));
        if (!class_addIvar(cls, zig_ivar, @sizeOf(?*anyopaque), log2_align, "^v"))
            std.debug.panic("{s} takes no Zig pointer", .{spec.name});
    }
    for (spec.protocols) |name| {
        if (objc_getProtocol(name)) |protocol| _ = class_addProtocol(cls, protocol);
    }
    for (spec.methods) |m| {
        if (!class_addMethod(cls, selDynamic(m.name), m.imp, m.types))
            std.debug.panic("{s} has {s} twice", .{ spec.name, m.name });
    }
    objc_registerClassPair(cls);
    return cls;
}

/// Gives an object of a `defineClass` class the Zig value its methods work
/// on; null takes it away. The object does not own it.
pub fn setZig(obj: Object, ptr: ?*anyopaque) void {
    const slot = zigSlot(obj) orelse @panic("setZig: the object's class is not from defineClass");
    slot.* = ptr;
}

/// What `setZig` gave `obj`: null before that, after `setZig(obj, null)` and
/// for an object of another class.
pub fn getZig(comptime T: type, obj: Object) ?*T {
    const slot = zigSlot(obj) orelse return null;
    return @ptrCast(@alignCast(slot.*));
}

fn zigSlot(obj: Object) ?*?*anyopaque {
    const ivar = class_getInstanceVariable(object_getClass(obj), zig_ivar) orelse return null;
    const offset: usize = @intCast(ivar_getOffset(ivar));
    return @ptrFromInt(@intFromPtr(obj) + offset);
}

/// Work for the main thread, called with the `ctx` it was handed over with.
pub const Work = *const fn (ctx: ?*anyopaque) callconv(.c) void;

const DispatchQueue = opaque {};
/// `dispatch_get_main_queue()`.
const main_queue = @extern(*DispatchQueue, .{ .name = "_dispatch_main_q" });
extern "c" fn dispatch_async_f(queue: *DispatchQueue, ctx: ?*anyopaque, work: Work) void;
extern "c" fn dispatch_after_f(when: u64, queue: *DispatchQueue, ctx: ?*anyopaque, work: Work) void;
extern "c" fn dispatch_time(base: u64, delta_ns: i64) u64;
extern "c" fn pthread_main_np() c_int;

pub fn isMainThread() bool {
    return pthread_main_np() != 0;
}

/// From any thread: calls `work(ctx)` on the main thread, in the order of
/// the calls and one at a time. While one of them holds the main thread, as
/// it does when it opens a modal dialog or a menu, the others wait; `soon`
/// does not.
pub fn dispatchMain(ctx: ?*anyopaque, work: Work) void {
    dispatch_async_f(main_queue, ctx, work);
}

/// From any thread: calls `work(ctx)` on the main thread after `ns`
/// nanoseconds. It waits where `dispatchMain` does.
pub fn dispatchAfter(ns: u64, ctx: ?*anyopaque, work: Work) void {
    const delta = std.math.cast(i64, ns) orelse std.math.maxInt(i64);
    dispatch_after_f(dispatch_time(0, delta), main_queue, ctx, work);
}

const RunLoop = *opaque {};
const Timer = *opaque {};
/// `CFRunLoopTimerContext`.
const TimerContext = extern struct {
    version: isize = 0,
    info: ?*anyopaque,
    retain: ?*const anyopaque = null,
    release: ?*const anyopaque = null,
    copy_description: ?*const anyopaque = null,
};
const common_modes = @extern(*const Object, .{ .name = "kCFRunLoopCommonModes" });
extern "c" fn CFRunLoopGetMain() RunLoop;
extern "c" fn CFAbsoluteTimeGetCurrent() f64;
extern "c" fn CFRunLoopTimerCreate(
    allocator: ?*anyopaque,
    fire_date: f64,
    interval: f64,
    flags: usize,
    order: isize,
    callout: *const fn (timer: Timer, info: ?*anyopaque) callconv(.c) void,
    context: *const TimerContext,
) ?Timer;
extern "c" fn CFRunLoopAddTimer(run_loop: RunLoop, timer: Timer, mode: Object) void;
extern "c" fn CFRelease(object: *anyopaque) void;

/// What a timer of `soon` calls.
const Call = struct {
    ctx: ?*anyopaque,
    work: Work,

    fn timerFired(_: Timer, info: ?*anyopaque) callconv(.c) void {
        const held: *Call = @ptrCast(@alignCast(info));
        // Freed first: `work` may run a loop of its own or end the app.
        const call = held.*;
        std.heap.c_allocator.destroy(held);
        call.work(call.ctx);
    }
};

/// Main thread: calls `work(ctx)` once the current event is done. A timer of
/// the run loop, in all its common modes: it also runs under a modal dialog
/// or a menu that work of `dispatchMain` opened.
pub fn soon(ctx: ?*anyopaque, work: Work) void {
    const call = std.heap.c_allocator.create(Call) catch return dispatchMain(ctx, work);
    call.* = .{ .ctx = ctx, .work = work };
    // Due at once and without an interval: it fires in the loop's next turn
    // and is gone.
    const now = CFAbsoluteTimeGetCurrent();
    const timer = CFRunLoopTimerCreate(null, now, 0, 0, 0, &Call.timerFired, &.{ .info = call }) orelse {
        std.heap.c_allocator.destroy(call);
        return dispatchMain(ctx, work);
    };
    defer CFRelease(timer); // the run loop holds it
    CFRunLoopAddTimer(CFRunLoopGetMain(), timer, common_modes.*);
}

extern "c" fn NSBeep() void;
extern "c" fn NSAccessibilityPostNotificationWithUserInfo(
    element: Object,
    notification: Object,
    user_info: ?Object,
) void;

/// The system's alert sound.
pub fn beep() void {
    NSBeep();
}

/// Tells VoiceOver and other assistive apps about `element`: the
/// notification's name is an `NSString`, `user_info` an `NSDictionary`.
pub fn postAccessibilityNotification(element: Object, notification: Object, user_info: ?Object) void {
    NSAccessibilityPostNotificationWithUserInfo(element, notification, user_info);
}

const testing = std.testing;

test "each selector and class has its own cache entry" {
    const length = sel("length");
    const count = sel("count");
    try testing.expect(length != count);
    try testing.expectEqual(selDynamic("length"), length);
    try testing.expectEqual(selDynamic("count"), count);
    try testing.expectEqual(length, sel("length"));

    const string = class("NSString");
    const array = class("NSArray");
    try testing.expect(string != array);
    try testing.expectEqual(optionalClass("NSString").?, string);
    try testing.expectEqual(optionalClass("NSArray").?, array);
    try testing.expectEqual(string, class("NSString"));
    try testing.expect(optionalClass("ZugriffNoSuchClass") == null);
}

/// Umlauts, a character of three bytes, emoji of one, two and more code
/// points, a byte order mark and the edges of what UTF-16 writes in one unit.
const samples = [_][]const u8{
    "",
    "Zugriff",
    "Größe über Äpfel",
    "e\u{301}",
    "12 €",
    "😀",
    "a😀b",
    "👩‍👩‍👧‍👦 🇩🇪 👍🏽",
    "\u{feff}BOM",
    "\u{feff}\u{feff}",
    "\u{ffff}\u{10000}\u{10ffff}",
};

test "a string comes back from NSString as it went in" {
    const pool = Pool.push();
    defer pool.pop();
    for (samples) |s| try testing.expectEqualStrings(s, fromNSString(nsString(s)));
    try testing.expectEqualStrings("", fromNSString(null));
}

test "utf16Len counts as NSString does" {
    const pool = Pool.push();
    defer pool.pop();
    for (samples) |s| try testing.expectEqual(msg(NSUInteger, nsString(s), "length", .{}), utf16Len(s));
    try testing.expectEqual(@as(NSUInteger, 5), utf16Len("Größe"));
    try testing.expectEqual(@as(NSUInteger, 2), utf16Len("😀"));
    try testing.expectEqual(@as(NSUInteger, 4), utf16Len("a😀b"));
}

test "bytes that are not UTF-8 still make a string" {
    const pool = Pool.push();
    defer pool.pop();
    // A stray byte, a character cut off, half a surrogate pair, one too long.
    for ([_][]const u8{ "a\xffb", "Gr\xc3", "\xf0\x9f\x98", "\xed\xa0\x80", "\xc0\xaf", "\u{feff}\xff" }) |s| {
        try testing.expectEqual(s.len, msg(NSUInteger, nsString(s), "length", .{}));
        try testing.expectEqual(s.len, utf16Len(s));
    }
    try testing.expectEqualStrings("aÿb", fromNSString(nsString("a\xffb")));
}

test "messages pass and return numbers and structs" {
    const pool = Pool.push();
    defer pool.pop();
    const number = msg(Object, class("NSNumber"), "numberWithDouble:", .{@as(CGFloat, 2.5)});
    try testing.expectEqual(@as(CGFloat, 2.5), msg(CGFloat, number, "doubleValue", .{}));
    try testing.expect(msg(BOOL, number, "isKindOfClass:", .{class("NSNumber")}));
    try testing.expect(!msg(BOOL, number, "isEqual:", .{@as(?Object, null)}));
    const range = msg(NSRange, nsString("Größe 😀!"), "rangeOfString:", .{nsString("😀")});
    try testing.expectEqual(NSRange{ .location = 6, .length = 2 }, range);
    const rect: CGRect = .{ .origin = .{ .x = 1, .y = 2 }, .size = .{ .width = 3, .height = 4 } };
    const value = msg(Object, class("NSValue"), "valueWithRect:", .{rect});
    try testing.expectEqual(rect, msg(CGRect, value, "rectValue", .{}));
}

/// The Zig side of the test classes' objects.
const Probe = struct {
    offset: CGFloat,

    const rect_types = "{CGRect={CGPoint=dd}{CGSize=dd}}@:d";

    fn doubled(_: Object, _: SEL, n: NSInteger) callconv(.c) NSInteger {
        return 2 * n;
    }

    fn square(self: Object, _: SEL, side: CGFloat) callconv(.c) CGRect {
        const at = if (getZig(Probe, self)) |p| p.offset else 0;
        return .{ .origin = .{ .x = at, .y = at }, .size = .{ .width = side, .height = side } };
    }

    /// Overrides `doubled` with one more than the inherited answer.
    fn doubledPlusOne(self: Object, _: SEL, n: NSInteger) callconv(.c) NSInteger {
        return msgSuper(NSInteger, self, class("ZugriffObjcProbe"), "doubled:", .{n}) + 1;
    }

    /// Overrides `square` with the inherited one, twice as wide.
    fn wide(self: Object, _: SEL, side: CGFloat) callconv(.c) CGRect {
        var rect = msgSuper(CGRect, self, class("ZugriffObjcProbe"), "square:", .{side});
        rect.size.width *= 2;
        return rect;
    }

    fn define() struct { Class, Class } {
        const base = defineClass(.{
            .name = "ZugriffObjcProbe",
            .protocols = &.{ "NSCopying", "ZugriffNoSuchProtocol" },
            .methods = &.{
                .{ .name = "doubled:", .imp = &doubled, .types = "q@:q" },
                .{ .name = "square:", .imp = &square, .types = rect_types },
            },
        });
        const sub = defineClass(.{
            .name = "ZugriffObjcSubProbe",
            .superclass = "ZugriffObjcProbe",
            .methods = &.{
                .{ .name = "doubled:", .imp = &doubledPlusOne, .types = "q@:q" },
                .{ .name = "square:", .imp = &wide, .types = rect_types },
            },
        });
        return .{ base, sub };
    }
};

test "a class is defined once, with its protocols" {
    const base, const sub = Probe.define();
    const again, _ = Probe.define();
    try testing.expectEqual(base, again);
    try testing.expectEqual(base, class("ZugriffObjcProbe"));
    try testing.expectEqual(base, msg(Class, sub, "superclass", .{}));
    try testing.expect(msg(BOOL, base, "conformsToProtocol:", .{objc_getProtocol("NSCopying").?}));
}

test "an object finds its Zig value, and super its superclass" {
    _ = Probe.define();
    const plain = new("ZugriffObjcProbe");
    defer release(plain);
    const obj = new("ZugriffObjcSubProbe");
    defer release(obj);

    try testing.expect(getZig(Probe, obj) == null);
    var probe: Probe = .{ .offset = 7 };
    setZig(obj, &probe);
    try testing.expectEqual(&probe, getZig(Probe, obj).?);
    try testing.expect(getZig(Probe, plain) == null);

    try testing.expectEqual(@as(NSInteger, 42), msg(NSInteger, plain, "doubled:", .{@as(NSInteger, 21)}));
    try testing.expectEqual(@as(NSInteger, 43), msg(NSInteger, obj, "doubled:", .{@as(NSInteger, 21)}));
    const expected: CGRect = .{ .origin = .{ .x = 7, .y = 7 }, .size = .{ .width = 6, .height = 3 } };
    try testing.expectEqual(expected, msg(CGRect, obj, "square:", .{@as(CGFloat, 3)}));

    setZig(obj, null);
    try testing.expect(getZig(Probe, obj) == null);
    // An object of a class that is not ours has none.
    const other = new("NSObject");
    defer release(other);
    try testing.expect(getZig(Probe, other) == null);
}

test "retain and release balance" {
    const obj = new("NSObject");
    defer release(obj);
    retain(obj);
    try testing.expectEqual(@as(NSUInteger, 2), msg(NSUInteger, obj, "retainCount", .{}));
    {
        const pool = Pool.push();
        defer pool.pop();
        autorelease(obj);
        try testing.expectEqual(@as(NSUInteger, 2), msg(NSUInteger, obj, "retainCount", .{}));
    }
    try testing.expectEqual(@as(NSUInteger, 1), msg(NSUInteger, obj, "retainCount", .{}));
}

test "what makes a sound or speaks is only compiled" {
    _ = &beep;
    _ = &postAccessibilityNotification;
}
