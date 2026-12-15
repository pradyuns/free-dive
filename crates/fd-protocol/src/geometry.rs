use serde::{Deserialize, Serialize};
use thiserror::Error;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum GeometryError {
    #[error("non-finite coordinate or dimension")]
    NonFinite,
    #[error("normalized coordinate ({x_mille}, {y_mille}) outside 0..=1000")]
    NormalizedOutOfRange { x_mille: u16, y_mille: u16 },
    #[error("empty or negative capture bounds")]
    InvalidBounds,
}

/// Canonical wire coordinate in top-left logical desktop points.
///
/// On macOS, `CGEvent` and `AXUIElement` use top-left global logical points,
/// whereas `AppKit` (`NSScreen` / `NSPanel`) uses bottom-left points anchored at the
/// **primary display's** height (`H_primary`).
#[derive(schemars::JsonSchema, Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct LogicalPoint {
    pub x: f64,
    pub y: f64,
}

impl LogicalPoint {
    pub const fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }

    pub fn is_finite(self) -> bool {
        self.x.is_finite() && self.y.is_finite()
    }

    pub fn distance_to(self, other: Self) -> f64 {
        let dx = self.x - other.x;
        let dy = self.y - other.y;
        (dx * dx + dy * dy).sqrt()
    }
}

#[derive(schemars::JsonSchema, Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct LogicalRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl LogicalRect {
    pub const fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x,
            y,
            width,
            height,
        }
    }

    pub fn is_valid(self) -> bool {
        self.x.is_finite()
            && self.y.is_finite()
            && self.width.is_finite()
            && self.height.is_finite()
            && self.width > 0.0
            && self.height > 0.0
    }

    /// Half-open containment `[x, x + width) x [y, y + height)` matching `CGDisplayBounds`
    /// so boundary points do not spill onto an adjacent monitor.
    pub fn contains_half_open(self, pt: LogicalPoint) -> bool {
        self.is_valid()
            && pt.is_finite()
            && pt.x >= self.x
            && pt.x < self.x + self.width
            && pt.y >= self.y
            && pt.y < self.y + self.height
    }
}

/// Model-facing normalized coordinate in `[0, 1000]` relative to active capture bounds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct NormalizedPoint {
    pub x_mille: u16,
    pub y_mille: u16,
}

impl NormalizedPoint {
    pub fn try_new(x_mille: u16, y_mille: u16) -> Result<Self, GeometryError> {
        if x_mille > 1000 || y_mille > 1000 {
            return Err(GeometryError::NormalizedOutOfRange { x_mille, y_mille });
        }
        Ok(Self { x_mille, y_mille })
    }

    /// Maps `[0, 1000]` strictly inside half-open `capture_bounds` (`[x, x + width)`),
    /// preventing `1000` from landing on pixel `0` of an adjacent display to the right/bottom.
    pub fn to_logical_checked(
        self,
        capture_bounds: LogicalRect,
    ) -> Result<LogicalPoint, GeometryError> {
        if self.x_mille > 1000 || self.y_mille > 1000 {
            return Err(GeometryError::NormalizedOutOfRange {
                x_mille: self.x_mille,
                y_mille: self.y_mille,
            });
        }
        if !capture_bounds.is_valid() {
            return Err(GeometryError::InvalidBounds);
        }
        let max_x = (capture_bounds.x + capture_bounds.width - 0.001).max(capture_bounds.x);
        let max_y = (capture_bounds.y + capture_bounds.height - 0.001).max(capture_bounds.y);
        let nx = (self.x_mille as f64) / 1000.0;
        let ny = (self.y_mille as f64) / 1000.0;
        Ok(LogicalPoint {
            x: (capture_bounds.x + nx * capture_bounds.width).min(max_x),
            y: (capture_bounds.y + ny * capture_bounds.height).min(max_y),
        })
    }

    pub fn from_logical_checked(
        pt: LogicalPoint,
        capture_bounds: LogicalRect,
    ) -> Result<Self, GeometryError> {
        if !pt.is_finite() {
            return Err(GeometryError::NonFinite);
        }
        if !capture_bounds.is_valid() {
            return Err(GeometryError::InvalidBounds);
        }
        let rx = ((pt.x - capture_bounds.x) / capture_bounds.width).clamp(0.0, 1.0);
        let ry = ((pt.y - capture_bounds.y) / capture_bounds.height).clamp(0.0, 1.0);
        Ok(Self {
            x_mille: (rx * 1000.0).round() as u16,
            y_mille: (ry * 1000.0).round() as u16,
        })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct DisplayMetrics {
    pub display_id: u32,
    pub bounds: LogicalRect,
    pub backing_scale_x: f64,
    pub backing_scale_y: f64,
    pub primary_display_height: f64,
}

impl DisplayMetrics {
    /// Converts a top-left AX/CGEvent Y coordinate to macOS AppKit bottom-left Y.
    /// Invariant: ONLY `primary_display_height` is used, even on negative-origin external monitors.
    pub fn appkit_y_from_top_left_point(&self, top_left_y: f64) -> f64 {
        self.primary_display_height - top_left_y
    }

    /// Converts a top-left AX/CGEvent rectangle to macOS AppKit bottom-left origin Y.
    pub fn appkit_y_from_top_left_rect(&self, rect: LogicalRect) -> f64 {
        self.primary_display_height - rect.y - rect.height
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn appkit_flip_preserves_negative_origin_secondary_monitors() {
        let secondary = DisplayMetrics {
            display_id: 2,
            bounds: LogicalRect::new(0.0, -1080.0, 1920.0, 1080.0),
            backing_scale_x: 2.0,
            backing_scale_y: 2.0,
            primary_display_height: 982.0,
        };
        assert_eq!(secondary.appkit_y_from_top_left_point(-200.0), 1182.0);
        let rect = LogicalRect::new(100.0, -500.0, 300.0, 100.0);
        assert_eq!(secondary.appkit_y_from_top_left_rect(rect), 1382.0);
    }

    #[test]
    fn normalized_1000_stays_within_half_open_display_bounds_and_rejects_out_of_range() {
        let bounds = LogicalRect::new(-1920.0, 0.0, 1920.0, 1080.0);
        let edge = NormalizedPoint::try_new(1000, 1000).unwrap();
        let pt = edge.to_logical_checked(bounds).unwrap();
        assert!(bounds.contains_half_open(pt));
        assert!(NormalizedPoint::try_new(1001, 500).is_err());
    }
}
