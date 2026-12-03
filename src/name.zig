//! The package's name, in the one place a rename changes it: the server tells the editor this
//! name (`serverInfo`), and the program is built under it.

/// The server's name, as `initialize` reports it and as the program is installed.
pub const name = "comlink";
