//! Selected-window overviews in global top-left logical points.

use crate::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
use crate::safety::MaskRect;
use serde::{Deserialize, Serialize};

/// Separate wire shape: a legacy CaptureFramePacket reader requires a top-level
/// display and must never interpret these pixels as the entire display.
/// The host must verify window identity, policy and encoded dimensions at handoff.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SelectedWindowFrame {
    pub frame_id: u64,
    pub monotonic_ns: u64,
    pub policy_generation: u64,
    pub region: WindowOverview,
    pub overview_jpeg: Vec<u8>,
    pub applied_opaque_masks: Vec<MaskRect>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Geometry {
    display: DisplayMetrics,
    bounds: LogicalRect,
    width_px: u32,
    height_px: u32,
}

/// One overview pixel per logical point, wholly on one actual display.
/// Backing scales describe the display only. This establishes no action authority.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(try_from = "Geometry")]
pub struct WindowOverview(Geometry);

impl TryFrom<Geometry> for WindowOverview {
    type Error = &'static str;

    fn try_from(value: Geometry) -> Result<Self, Self::Error> {
        Self::try_new(value.display, value.bounds, value.width_px, value.height_px)
    }
}

impl WindowOverview {
    pub fn try_new(
        display: DisplayMetrics,
        bounds: LogicalRect,
        width_px: u32,
        height_px: u32,
    ) -> Result<Self, &'static str> {
        let screen = display.bounds;
        let right = screen.x + screen.width;
        let bottom = screen.y + screen.height;
        if !screen.is_valid()
            || !right.is_finite()
            || !bottom.is_finite()
            || ![
                display.backing_scale_x,
                display.backing_scale_y,
                display.primary_display_height,
            ]
            .into_iter()
            .all(|v| v.is_finite() && v > 0.0)
        {
            return Err("invalid display metrics");
        }
        if !bounds.is_valid()
            || ![bounds.x, bounds.y, bounds.width, bounds.height]
                .into_iter()
                .all(|v| f64::from(v as i32) == v)
            || bounds.width != f64::from(width_px)
            || bounds.height != f64::from(height_px)
        {
            return Err("expected integral window bounds and one pixel per point");
        }
        if !screen.contains_half_open(LogicalPoint::new(bounds.x, bounds.y))
            || bounds.x + bounds.width > right
            || bounds.y + bounds.height > bottom
        {
            return Err("window must fit entirely on the supplied display");
        }
        Ok(Self(Geometry {
            display,
            bounds,
            width_px,
            height_px,
        }))
    }

    pub fn display(self) -> DisplayMetrics {
        self.0.display
    }

    pub fn bounds(self) -> LogicalRect {
        self.0.bounds
    }

    pub fn contains(self, global: LogicalPoint) -> bool {
        self.bounds().contains_half_open(global)
    }

    pub fn pixel_to_global(self, u: u32, v: u32) -> Option<LogicalPoint> {
        (u < self.0.width_px && v < self.0.height_px).then(|| {
            LogicalPoint::new(
                self.bounds().x + f64::from(u),
                self.bounds().y + f64::from(v),
            )
        })
    }

    /// Return the pixel containing the point. Floor before subtracting the integral
    /// origin so a point just inside the far edge cannot round up to the next pixel.
    pub fn global_to_pixel(self, global: LogicalPoint) -> Option<(u32, u32)> {
        self.contains(global).then(|| {
            (
                (global.x.floor() - self.bounds().x) as u32,
                (global.y.floor() - self.bounds().y) as u32,
            )
        })
    }
}
