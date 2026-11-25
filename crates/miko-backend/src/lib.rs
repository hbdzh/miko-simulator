//! Host integration for the Avo virtual machine.

pub mod avo;
mod frames;
mod guest;
pub use avo::{Instance, LaunchSpec};
pub use guest::{GuestClient, GuestEvent};
