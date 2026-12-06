pub const Counter = struct {
    count: u32 = 0,

    pub fn bump(self: *Counter) void {
        self.count += 1;
    }
};

pub const start = 1;
