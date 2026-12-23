const ViewRef = @import("types.zig").ViewRef;

pub const Focus = struct {
    current: ?ViewRef = null,
    focus_counter: u64 = 0,

    pub fn set(focus: *Focus, target: ?ViewRef) ?u64 {
        if (eql(focus.current, target)) return null;
        focus.current = target;
        if (target == null) return null;
        focus.focus_counter += 1;
        return focus.focus_counter;
    }
};

pub fn eql(left: ?ViewRef, right: ?ViewRef) bool {
    if (left) |ref| return if (right) |target| ref.eql(target) else false;
    return right == null;
}
