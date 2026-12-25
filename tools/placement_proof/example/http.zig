//! Stands in for the package `example-http`, so that the names in
//! `placement.zon` have something to resolve to.

pub const client = struct {
    pub fn request() void {}
    pub fn requestTls() void {}
};

pub const ChunkedDecoder = struct {};

pub fn serve() void {}
