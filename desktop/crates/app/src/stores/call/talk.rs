//! A call held to talk (`calls.beginTalking`, `calls.endTalking`).

use conduit_protocol::{CallEndTalking, CallHoldEnd};

use super::*;

impl CallStore {
    pub fn begin_talking(&mut self, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::CallsBeginTalking>(&NoParams {});
        self.adopt(call, None, cx);
    }

    pub fn end_talking(&mut self, end: CallHoldEnd, cx: &mut Context<Self>) {
        let call = self
            .rpc
            .call::<methods::CallsEndTalking>(&CallEndTalking { end });
        self.adopt(call, None, cx);
    }
}
