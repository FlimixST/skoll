const std = @import("std");
const types = @import("types.zig");
const Box = types.Box;
const ViewRef = types.ViewRef;

const tiles_max = 32;
const nodes_max = 2 * tiles_max - 1;
const Index = u8;

const Node = struct {
    parent: ?Index,
    assigned_box: Box = .{},
    value: union(enum) {
        tile: ViewRef,
        split: struct {
            children: [2]Index,
            along_x: bool,
            // Fraction of the span given to children[0], in percent. Kept
            // fractional so a 1px cursor delta still moves the divider.
            percent: f64 = 50,
        },
    },
};

pub const Tree = struct {
    root: ?Index = null,
    nodes: [nodes_max]?Node = @splat(null),
    gap_px: i32 = 8,
    lifted: ?Index = null,

    pub fn lift(tree: *Tree, view: ViewRef, area: Box) bool {
        std.debug.assert(tree.lifted == null);
        tree.lifted = tree.indexOf(view) orelse return false;
        tree.layout(area);
        return true;
    }

    pub fn lower(tree: *Tree, area: Box) void {
        std.debug.assert(tree.lifted != null);
        tree.lifted = null;
        tree.layout(area);
    }

    pub fn insert(tree: *Tree, view: ViewRef, hint: ?ViewRef, area: Box) bool {
        std.debug.assert(tree.indexOf(view) == null);
        const leaf = tree.allocate(.{
            .parent = null,
            .value = .{ .tile = view },
        }) orelse return false;
        if (tree.root) |root| {
            const target = if (hint) |focused| tree.indexOf(focused) else null;
            const sibling = target orelse tree.lastLeaf(root);
            const node = &tree.nodes[sibling].?;
            const split = tree.allocate(.{
                .parent = node.parent,
                .value = .{ .split = .{
                    .children = .{ sibling, leaf },
                    .along_x = node.assigned_box.width >= node.assigned_box.height,
                } },
            }) orelse {
                tree.nodes[leaf] = null;
                return false;
            };
            tree.replaceChild(node.parent, sibling, split);
            node.parent = split;
            tree.nodes[leaf].?.parent = split;
        } else {
            tree.root = leaf;
        }
        tree.layout(area);
        return true;
    }

    pub fn remove(tree: *Tree, view: ViewRef, area: Box) bool {
        const leaf = tree.indexOf(view) orelse return false;
        if (tree.lifted == leaf) tree.lifted = null;
        if (tree.nodes[leaf].?.parent) |parent| {
            const split = tree.nodes[parent].?;
            const children = split.value.split.children;
            const sibling = if (children[0] == leaf) children[1] else children[0];
            tree.replaceChild(split.parent, parent, sibling);
            tree.nodes[sibling].?.parent = split.parent;
            tree.nodes[parent] = null;
        } else {
            tree.root = null;
        }
        tree.nodes[leaf] = null;
        tree.layout(area);
        return true;
    }

    // Split the target's tile and place `view` on the cursor's side.
    pub fn insertBeside(tree: *Tree, view: ViewRef, target: ViewRef, x: f64, y: f64, area: Box) bool {
        std.debug.assert(tree.indexOf(view) == null);
        const target_index = tree.indexOf(target) orelse return tree.insert(view, null, area);
        const target_box = tree.nodes[target_index].?.assigned_box;
        const side_by_side = target_box.width >= target_box.height;
        const before = if (side_by_side)
            x < @as(f64, @floatFromInt(target_box.x + @divTrunc(target_box.width, 2)))
        else
            y < @as(f64, @floatFromInt(target_box.y + @divTrunc(target_box.height, 2)));
        const leaf = tree.allocate(.{
            .parent = null,
            .value = .{ .tile = view },
        }) orelse return false;
        const parent = tree.nodes[target_index].?.parent;
        const split = tree.allocate(.{
            .parent = parent,
            .value = .{ .split = .{
                .children = if (before) .{ leaf, target_index } else .{ target_index, leaf },
                .along_x = side_by_side,
            } },
        }) orelse {
            tree.nodes[leaf] = null;
            return false;
        };
        tree.replaceChild(parent, target_index, split);
        tree.nodes[target_index].?.parent = split;
        tree.nodes[leaf].?.parent = split;
        tree.layout(area);
        return true;
    }

    // Drag the splits around `view` by a cursor delta in px; only the nearest
    // split of each orientation moves.
    pub fn resizeSplits(tree: *Tree, view: ViewRef, dx: f64, dy: f64, area: Box) bool {
        const leaf = tree.indexOf(view) orelse return false;
        var ancestor = tree.nodes[leaf].?.parent;
        var moved_x = false;
        var moved_y = false;
        while (ancestor) |index| {
            const node = &tree.nodes[index].?;
            if (node.value != .split) break;
            const split = &node.value.split;
            if (split.along_x and !moved_x) {
                if (node.assigned_box.width > 0) {
                    moved_x = true;
                    split.percent = std.math.clamp(
                        split.percent + dx * 100.0 /
                            @as(f64, @floatFromInt(node.assigned_box.width)),
                        10,
                        90,
                    );
                }
            } else if (!split.along_x and !moved_y) {
                if (node.assigned_box.height > 0) {
                    moved_y = true;
                    split.percent = std.math.clamp(
                        split.percent + dy * 100.0 /
                            @as(f64, @floatFromInt(node.assigned_box.height)),
                        10,
                        90,
                    );
                }
            }
            ancestor = node.parent;
        }
        tree.layout(area);
        return true;
    }

    pub fn boxFor(tree: *const Tree, view: ViewRef) ?Box {
        const index = tree.indexOf(view) orelse return null;
        return tree.nodes[index].?.assigned_box;
    }

    pub fn isEmpty(tree: *const Tree) bool {
        return tree.root == null;
    }

    pub fn tileAt(tree: *const Tree, x: f64, y: f64) ?ViewRef {
        for (tree.nodes, 0..) |entry, index| {
            if (tree.lifted == @as(Index, @intCast(index))) continue;
            const node = entry orelse continue;
            if (node.value != .tile) continue;
            if (node.assigned_box.contains(x, y)) return node.value.tile;
        }
        return null;
    }

    /// Copy the tile views in slot order, returning how many were written.
    pub fn tiles(tree: *const Tree, out: []ViewRef) usize {
        var count: usize = 0;
        for (tree.nodes) |entry| {
            const node = entry orelse continue;
            if (node.value != .tile or count == out.len) continue;
            out[count] = node.value.tile;
            count += 1;
        }
        return count;
    }

    pub fn layout(tree: *Tree, area: Box) void {
        if (tree.root) |root| {
            // Outer gap: inset the usable area before placing tiles.
            const gap = @min(tree.gap_px, @divTrunc(@min(area.width, area.height), 4));
            const inset: Box = .{
                .x = area.x + gap,
                .y = area.y + gap,
                .width = area.width - 2 * gap,
                .height = area.height - 2 * gap,
            };
            tree.place(root, inset, 0);
        }
    }

    fn place(tree: *Tree, index: Index, box: Box, depth: u8) void {
        std.debug.assert(depth < tiles_max);
        const node = &tree.nodes[index].?;
        node.assigned_box = box;
        if (node.value != .split) return;
        const split = node.value.split;
        // Keep the lifted slot reserved so cancellation preserves the split and its ratio.
        if (split.children[0] == tree.lifted) {
            tree.place(split.children[1], box, depth + 1);
            return;
        }
        if (split.children[1] == tree.lifted) {
            tree.place(split.children[0], box, depth + 1);
            return;
        }
        const size = if (split.along_x) box.width else box.height;
        const gap = @min(tree.gap_px, @max(0, size - 2));
        const span = size - gap;
        const scaled: i32 = @intFromFloat(
            @floor(@as(f64, @floatFromInt(span)) * split.percent / 100.0),
        );
        const first = if (span >= 2)
            @max(1, @min(span - 1, scaled))
        else
            span;
        var left = box;
        var right = box;
        if (split.along_x) {
            left.width = first;
            right.x += left.width + gap;
            right.width = span - left.width;
        } else {
            left.height = first;
            right.y += left.height + gap;
            right.height = span - left.height;
        }
        tree.place(split.children[0], left, depth + 1);
        tree.place(split.children[1], right, depth + 1);
    }

    fn allocate(tree: *Tree, node: Node) ?Index {
        for (&tree.nodes, 0..) |*slot, index| {
            if (slot.* != null) continue;
            slot.* = node;
            return @intCast(index);
        }
        return null;
    }

    fn indexOf(tree: *const Tree, view: ViewRef) ?Index {
        for (tree.nodes, 0..) |entry, index| {
            const node = entry orelse continue;
            if (node.value == .tile and node.value.tile.eql(view)) return @intCast(index);
        }
        return null;
    }

    fn lastLeaf(tree: *const Tree, root: Index) Index {
        var index = root;
        for (0..tiles_max) |_| {
            const node = tree.nodes[index].?;
            if (node.value == .tile) return index;
            index = node.value.split.children[1];
        }
        unreachable;
    }

    fn replaceChild(tree: *Tree, parent: ?Index, old: Index, new: Index) void {
        if (parent) |index| {
            const children = &tree.nodes[index].?.value.split.children;
            const side: usize = if (children[0] == old) 0 else 1;
            std.debug.assert(children[side] == old);
            children[side] = new;
        } else {
            std.debug.assert(tree.root == old);
            tree.root = new;
        }
    }
};

test "dwindle splits the focused tile by its aspect and promotes the sibling on removal" {
    const area: Box = .{ .width = 1280, .height = 720 };
    const first: ViewRef = .{ .id = 1 };
    const second: ViewRef = .{ .id = 2 };
    const third: ViewRef = .{ .id = 3 };
    var tree: Tree = .{};
    try std.testing.expect(tree.insert(first, null, area));
    try std.testing.expect(tree.insert(second, first, area));
    try std.testing.expect(tree.insert(third, second, area));
    try std.testing.expectEqual(Box{ .x = 8, .y = 8, .width = 628, .height = 704 }, tree.boxFor(first).?);
    try std.testing.expectEqual(
        Box{ .x = 644, .y = 8, .width = 628, .height = 348 },
        tree.boxFor(second).?,
    );
    try std.testing.expectEqual(third, tree.tileAt(800, 500).?);
    try std.testing.expect(tree.remove(second, area));
    try std.testing.expectEqual(Box{ .x = 644, .y = 8, .width = 628, .height = 704 }, tree.boxFor(third).?);
    try std.testing.expect(!tree.remove(.{ .id = 3, .generation = 2 }, area));
}

test "full tree rejects another leaf without changing the existing slots" {
    const area: Box = .{ .width = 1280, .height = 720 };
    var tree: Tree = .{};
    for (1..tiles_max + 1) |id| try std.testing.expect(tree.insert(.{ .id = id }, null, area));
    const before = tree.boxFor(.{ .id = 1 });
    try std.testing.expect(!tree.insert(.{ .id = tiles_max + 1 }, null, area));
    try std.testing.expectEqual(before, tree.boxFor(.{ .id = 1 }));
}

test "a drop inserts on the cursor's side and a resize moves the split" {
    const area: Box = .{ .width = 1280, .height = 720 };
    const left: ViewRef = .{ .id = 1 };
    const right: ViewRef = .{ .id = 2 };
    var tree: Tree = .{};
    try std.testing.expect(tree.insert(left, null, area));
    try std.testing.expect(tree.insert(right, left, area));
    try std.testing.expect(tree.remove(left, area));
    try std.testing.expect(tree.insertBeside(left, right, 1000, 360, area));
    const dropped = tree.boxFor(left).?;
    const target = tree.boxFor(right).?;
    try std.testing.expect(dropped.x > target.x);
    const before = dropped.width;
    try std.testing.expect(tree.resizeSplits(left, 200, 0, area));
    try std.testing.expect(tree.boxFor(left).?.width < before);
}

test "1px resize deltas accumulate instead of truncating to zero" {
    const area: Box = .{ .width = 1280, .height = 720 };
    const left: ViewRef = .{ .id = 1 };
    const right: ViewRef = .{ .id = 2 };
    var tree: Tree = .{};
    try std.testing.expect(tree.insert(left, null, area));
    try std.testing.expect(tree.insert(right, left, area));
    const root = tree.root.?;
    const before = tree.nodes[root].?.value.split.percent;
    try std.testing.expect(tree.resizeSplits(right, 1, 0, area));
    try std.testing.expect(tree.nodes[root].?.value.split.percent > before);
    const width = tree.boxFor(left).?.width;
    for (0..10) |_| try std.testing.expect(tree.resizeSplits(right, 1, 0, area));
    try std.testing.expect(tree.boxFor(left).?.width > width);
}
