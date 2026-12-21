//! Build Xray GeoSiteList and GeoIPList in a new, private staging directory.
const std = @import("std");
const Text = []const u8;
const Buf = std.ArrayList(u8);
const Allocator = std.mem.Allocator;
const Row = struct { id: Text, domains: []const Text = &.{}, ips: []const Text = &.{} };

fn number(a: Allocator, buf: *Buf, value: usize) !void {
    var v = value;
    while (v >= 128) : (v >>= 7) try buf.append(a, @as(u8, @truncate(v)) | 0x80);
    try buf.append(a, @intCast(v));
}
fn field(a: Allocator, buf: *Buf, key: u8, value: Text) !void {
    try buf.append(a, key);
    try number(a, buf, value.len);
    try buf.appendSlice(a, value);
}

fn domain(a: Allocator, out: *Buf, raw: Text) !void {
    const prefixes = [_]Text{ "keyword:", "regexp:", "domain:", "full:" };
    var value = raw;
    var kind: u8 = 2;
    for (prefixes, 0..) |prefix, i| {
        if (std.mem.startsWith(u8, raw, prefix)) {
            value = raw[prefix.len..];
            kind = @intCast(i);
            break;
        }
    }
    if (value.len == 0 or value.len > 4096 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidDomain;
    for (value) |ch| if (ch < 32 or ch == 127) return error.InvalidDomain;
    if (kind >= 2) {
        if (value.len > 253) return error.InvalidDomain;
        var labels = std.mem.splitScalar(u8, value, '.');
        while (labels.next()) |part| {
            if (part.len == 0 or part.len > 63 or part[0] == '-' or part[part.len - 1] == '-') return error.InvalidDomain;
            for (part) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return error.InvalidDomain;
        }
    }
    try out.appendSlice(a, &.{ 8, kind });
    try field(a, out, 18, if (kind >= 2) try std.ascii.allocLowerString(a, value) else value);
}

fn network(a: Allocator, out: *Buf, raw: Text) !void {
    const sep = std.mem.indexOfScalar(u8, raw, '/') orelse raw.len;
    const host = raw[0..sep];
    if (host.len == 0 or std.mem.indexOfScalar(u8, host, '%') != null) return error.InvalidAddress;
    const six = std.mem.indexOfScalar(u8, host, ':') != null;
    const width: u8 = if (six) 128 else 32;
    var bits = width;
    if (sep != raw.len) {
        const n = raw[sep + 1 ..];
        if (n.len == 0 or n.len > 3) return error.InvalidMask;
        for (n) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidMask;
        bits = try std.fmt.parseInt(u8, n, 10);
        if (bits > width) return error.InvalidMask;
    }
    var bytes: [16]u8 = undefined;
    if (six) {
        bytes = (try std.net.Ip6Address.parse(host, 0)).sa.addr;
    } else {
        const ip = try std.net.Ip4Address.parse(host, 0);
        @memcpy(bytes[0..4], std.mem.asBytes(&ip.sa.addr));
    }
    for (bits..width) |bit| bytes[bit / 8] &= ~(@as(u8, 128) >> @intCast(bit % 8));
    try field(a, out, 10, bytes[0 .. width / 8]);
    try out.append(a, 16);
    try number(a, out, bits);
}

fn save(dir: std.fs.Dir, name: Text, bytes: Text) !void {
    const file = try dir.createFile(name, .{ .exclusive = true, .mode = 0o600 });
    defer file.close();
    try file.writeAll(bytes);
}

pub fn run(parent: Allocator, input: Text, path: Text) !void {
    var arena = std.heap.ArenaAllocator.init(parent);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try std.json.parseFromSliceLeaky([]const Row, a, input, .{});
    var tags = std.StringHashMap(void).init(a);
    var site: Buf = .empty;
    var ip: Buf = .empty;
    var group: Buf = .empty;
    var item: Buf = .empty;
    for (rows) |row| {
        if (row.id.len == 0 or row.id.len > 96) return error.InvalidCategory;
        for (row.id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return error.InvalidCategory;
        const code = try std.ascii.allocUpperString(a, row.id);
        if ((try tags.getOrPut(code)).found_existing) return error.DuplicateCategory;
        if (row.domains.len + row.ips.len == 0) return error.EmptyCategory;
        for ([_]bool{ false, true }) |is_ip| {
            const lines = if (is_ip) row.ips else row.domains;
            if (lines.len == 0) continue;
            group.clearRetainingCapacity();
            try field(a, &group, 10, code);
            var seen = std.StringHashMap(void).init(a);
            for (lines) |raw| {
                item.clearRetainingCapacity();
                if (is_ip) try network(a, &item, raw) else try domain(a, &item, raw);
                if (seen.contains(item.items)) continue;
                try seen.put(try a.dupe(u8, item.items), {});
                try field(a, &group, 18, item.items);
            }
            try field(a, if (is_ip) &ip else &site, 10, group.items);
        }
    }
    const base = std.fs.cwd();
    try base.makeDir(path);
    errdefer base.deleteTree(path) catch {};
    var dir = try base.openDir(path, .{ .no_follow = true });
    defer dir.close();
    try save(dir, "geosite_extra.dat", site.items);
    try save(dir, "geoip_extra.dat", ip.items);
}
