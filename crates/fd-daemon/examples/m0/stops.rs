//! Optional local evidence alongside the strict CHA-4 event stream.
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Reason {
    UnknownCost,
    BudgetReached,
    InvalidPng,
    InvalidScale,
    InvalidAudio,
    MissingInstruction,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Stop {
    pub run_id: String,
    pub frame_id: u64,
    pub t_ns: u64,
    pub reason: Reason,
}

pub fn path(trace: &str) -> String {
    format!("{trace}.stops.jsonl")
}
