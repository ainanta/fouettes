//! Stateless MCP protocol translation over the shared 9P client.
//! 基于共享 9P 客户端的无状态 MCP 协议翻译。

mod cbor_json;
mod json;
mod server;
mod task;

pub use json::parse_strict;
pub use server::{serve_stdio, Bridge};
