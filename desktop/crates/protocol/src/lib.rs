//! The wire contract between the Dart daemon `conduitd` and the desktop app:
//! JSON-RPC 2.0 over a loopback WebSocket.
//!
//! Most of this crate is generated from `packages/conduit_protocol` by
//! `tool/generate_rust.dart` (into `generated.rs`): one serde struct per DTO,
//! one enum per Dart enum, a zero-sized type per method in [`methods`], the
//! [`Event`] enum, [`ErrorCode`] and the [`METHODS`] and [`EVENTS`] tables.
//! The rest is written here: the [`RpcMethod`] trait, the JSON-RPC frames,
//! [`RpcError`] and the transport's constants.
//!
//! The crate is plain data. It knows nothing of sockets, threads or GPUI;
//! the client that drives a connection lives elsewhere.
//!
//! `tests/usage.rs` shows how to call a method and how to handle an event.

mod error;
mod generated;
mod rpc;
mod transport;
mod version;

pub use error::RpcError;
pub use generated::*;
pub use rpc::{
    ErrorObject, EventSpec, JSONRPC_VERSION, Message, MethodSpec, NoParams, NoResult, Request,
    Response, RpcMethod,
};
pub use transport::{
    APP_ORIGIN, EVENT_NOTIFICATION, SUBPROTOCOL, WAIT_NOTIFICATION, WAIT_TOKEN, routes,
    subprotocols,
};
pub use version::PROTOCOL_VERSION;

impl TryFrom<EventEnvelope> for Event {
    type Error = serde_json::Error;

    /// Decodes the envelope's payload as the event it names.
    fn try_from(envelope: EventEnvelope) -> serde_json::Result<Self> {
        Self::decode(&envelope.event, envelope.payload)
    }
}

impl Event {
    /// Decodes `envelope` without taking it.
    pub fn from_envelope(envelope: &EventEnvelope) -> serde_json::Result<Self> {
        Self::decode(&envelope.event, envelope.payload.clone())
    }

    /// Wraps the event in an envelope, as the daemon sends it.
    pub fn into_envelope(
        self,
        seq: i64,
        scope: Option<String>,
    ) -> serde_json::Result<EventEnvelope> {
        Ok(EventEnvelope {
            payload: self.payload()?,
            event: self.name().to_owned(),
            seq,
            scope,
        })
    }
}
