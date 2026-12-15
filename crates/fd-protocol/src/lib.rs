//! Zero-IO contract crate shared across the portable Rust engine, OS drivers
//! (`macos/` Swift host today, `windows-rs` host later), model adapters, and UI overlay.

pub mod actions;
pub mod driver;
pub mod geometry;
pub mod models;
pub mod overlay;
pub mod safety;
pub mod window;
