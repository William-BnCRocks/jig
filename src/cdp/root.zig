//! cdp: tests pages in a headless Chromium, over the Chrome DevTools Protocol.
//!
//! `Browser.launch` starts Chromium with a profile of its own, `Browser.openPage`
//! gives a `Page` to navigate, click and look at, and `static_server` serves the
//! files under test on a loopback port. Everything waits with a time limit.

pub const browser = @import("browser.zig");
pub const connection = @import("connection.zig");
pub const frame = @import("frame.zig");
pub const page = @import("page.zig");
pub const static_server = @import("static_server.zig");
pub const websocket = @import("websocket.zig");

pub const Browser = browser.Browser;
pub const Page = page.Page;
pub const Server = static_server.Server;
pub const serveDir = static_server.serveDir;
pub const serveFiles = static_server.serveFiles;

test {
    _ = browser;
    _ = connection;
    _ = frame;
    _ = page;
    _ = static_server;
    _ = websocket;
}
