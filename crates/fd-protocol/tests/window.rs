use fd_protocol::driver::CaptureFramePacket;
use fd_protocol::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
use fd_protocol::window::{SelectedWindowFrame, WindowOverview};
use serde_json::{from_value, json, to_value};

const WINDOW: LogicalRect = LogicalRect::new(-864., -566., 864., 566.);
const DISPLAY: DisplayMetrics = DisplayMetrics {
    display_id: 2,
    bounds: LogicalRect::new(-1920., -1080., 1920., 1080.),
    backing_scale_x: 2.,
    backing_scale_y: 2.,
    primary_display_height: 982.,
};

#[test]
fn window_edges_are_half_open_at_either_scale() {
    for scale in [1., 2.] {
        let display = DisplayMetrics {
            backing_scale_x: scale,
            backing_scale_y: scale,
            ..DISPLAY
        };
        let region = WindowOverview::try_new(display, WINDOW, 864, 566).unwrap();
        assert_eq!(region.display(), display);
        assert_eq!(region.bounds(), WINDOW);
        for (u, v, x, y) in [
            (0, 0, -864., -566.),
            (31, 42, -833., -524.),
            (863, 565, -1., -1.),
        ] {
            let point = LogicalPoint::new(x, y);
            assert_eq!(region.pixel_to_global(u, v), Some(point));
            assert_eq!(region.global_to_pixel(point), Some((u, v)));
        }
        assert_eq!(
            region.global_to_pixel(LogicalPoint::new(-f64::EPSILON, -0.5)),
            Some((863, 565))
        );
        assert_eq!(region.pixel_to_global(864, 0), None);
        assert_eq!(region.pixel_to_global(0, 566), None);
        for (x, y) in [
            (-865., -1.),
            (-1., -567.),
            (0., -1.),
            (-1., 0.),
            (f64::NAN, -1.),
            (-1., f64::INFINITY),
        ] {
            assert_eq!(region.global_to_pixel(LogicalPoint::new(x, y)), None);
        }
    }
}

#[test]
fn rejects_mismatches_invalid_metrics_and_partial_windows() {
    for (w, h) in [(0, 566), (864, 565), (1728, 1132), (1024, 670)] {
        assert!(WindowOverview::try_new(DISPLAY, WINDOW, w, h).is_err());
    }
    for bounds in [
        LogicalRect {
            x: -1921.,
            ..WINDOW
        },
        LogicalRect {
            y: -1081.,
            ..WINDOW
        },
        LogicalRect { x: -863., ..WINDOW },
        LogicalRect { y: -565., ..WINDOW },
        LogicalRect { x: 1., ..WINDOW },
        LogicalRect {
            x: -900.5,
            ..WINDOW
        },
        LogicalRect {
            width: 0.,
            ..WINDOW
        },
        LogicalRect {
            height: -1.,
            ..WINDOW
        },
        LogicalRect {
            x: f64::NAN,
            ..WINDOW
        },
        LogicalRect {
            width: f64::INFINITY,
            ..WINDOW
        },
    ] {
        assert!(WindowOverview::try_new(DISPLAY, bounds, 864, 566).is_err());
    }
    for display in [
        DisplayMetrics {
            backing_scale_x: 0.,
            ..DISPLAY
        },
        DisplayMetrics {
            backing_scale_y: f64::NAN,
            ..DISPLAY
        },
        DisplayMetrics {
            primary_display_height: f64::INFINITY,
            ..DISPLAY
        },
        DisplayMetrics {
            bounds: LogicalRect::new(-1920., -1080., 0., 1080.),
            ..DISPLAY
        },
    ] {
        assert!(WindowOverview::try_new(display, WINDOW, 864, 566).is_err());
    }
}

#[test]
fn wire_formats_are_distinct_and_geometry_is_rechecked() {
    let legacy = json!({
        "frame_id": 1, "monotonic_ns": 2, "policy_generation": 3, "display": DISPLAY,
        "overview_jpeg": [1], "fovea_crop_jpeg": null, "fovea_bounds": null, "applied_opaque_masks": []
    });
    let frame: CaptureFramePacket = from_value(legacy.clone()).unwrap();
    assert_eq!(to_value(frame).unwrap(), legacy);
    assert!(from_value::<SelectedWindowFrame>(legacy).is_err());

    let mut wire = to_value(SelectedWindowFrame {
        frame_id: 1,
        monotonic_ns: 2,
        policy_generation: 3,
        region: WindowOverview::try_new(DISPLAY, WINDOW, 864, 566).unwrap(),
        overview_jpeg: vec![1],
        applied_opaque_masks: vec![],
    })
    .unwrap();
    assert!(from_value::<CaptureFramePacket>(wire.clone()).is_err());
    let decoded: SelectedWindowFrame = from_value(wire.clone()).unwrap();
    assert_eq!(decoded.region.bounds(), WINDOW);
    wire["region"]["width_px"] = json!(1728);
    assert!(from_value::<SelectedWindowFrame>(wire).is_err());
}
