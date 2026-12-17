// Export both C interfaces from one static library, with one Rust runtime.
// Keep DeviceHub's unwind mode: its C boundary catches and sanitizes panics.
pub use device_hub_engine::*;
pub use musedive_loopback::*;
