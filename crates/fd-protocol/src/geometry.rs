use serde::{Deserialize, Serialize};

/// Canonical wire coordinate in top-left logical desktop points.
///
/// On macOS, `CGEvent` and `AXUIElement` naturally use top-left global logical points,
/// whereas `AppKit` (`NSScreen` / `NSPanel`) uses bottom-left points anchored at the
/// **primary display's** height (`H_primary`). Always use `DisplayMetrics` helpers
/// so secondary monitors with negative origins never invert coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct LogicalPoint {
    pub x: f64,
    pub y: f64,
}

impl LogicalPoint {
    pub const fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }

    pub fn distance_to(self, other: Self) -> f64 {
        let dx = self.x - other.x;
        let dy = self.y - other.y;
        (dx * dx + dy * dy).sqrt()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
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

    pub fn contains(self, pt: LogicalPoint) -> bool {
        pt.x >= self.x
            && pt.x <= self.x + self.width
            && pt.y >= self.y
            && pt.y <= self.y + self.height
    }
}

/// Model-facing normalized coordinate in `[0, 1000]` relative to the active capture bounds.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct NormalizedPoint {
    pub x_mille: u16,
    pub y_mille: u16,
}

impl NormalizedPoint {
    pub fn to_logical(self, capture_bounds: LogicalRect) -> LogicalPoint {
        let nx = (self.x_mille.min(1000) as f64) / 1000.0;
        let ny = (self.y_mille.min(1000) as f64) / 1000.0;
        LogicalPoint {
            x: capture_bounds.x + nx * capture_bounds.width,
            y: capture_bounds.y + ny * capture_bounds.height,
        }
    }

    pub fn from_logical(pt: LogicalPoint, capture_bounds: LogicalRect) -> Self {
        let rx = if capture_bounds.width > 0.0 {
            ((pt.x - capture_bounds.x) / capture_bounds.width).clamp(0.0, 1.0)
        } else {
            0.0
        };
        let ry = if capture_bounds.height > 0.0 {
            ((pt.y - capture_bounds.y) / capture_bounds.height).clamp(0.0, 1.0)
        } else {
            0.0
        };
        Self {
            x_mille: (rx * 1000.0).round() as u16,
            y_mille: (ry * 1000.0).round() as u16,
        }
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
        // Primary MacBook display: 1512x982; external display mounted above has negative top-left Y (-1080).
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
    fn normalized_roundtrip_is_accurate() {
        let bounds = LogicalRect::new(-1920.0, 0.0, 1920.0, 1080.0);
        let norm = NormalizedPoint {
            x_mille: 500,
            y_mille: 250,
        };
        let logical = norm.to_logical(bounds);
        assert_eq!(logical, LogicalPoint::new(-960.0, 270.0));
        assert_eq!(NormalizedPoint::from_logical(logical, bounds), norm);
    }
}
