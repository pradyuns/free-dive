use fd_protocol::driver::CaptureFramePacket;
use fd_protocol::geometry::{DisplayMetrics, LogicalPoint, LogicalRect};
use fd_protocol::window::SelectedWindowFrame;
use serde_json::{Value, from_value, json};

fn main() {
    let wire: Value = serde_json::from_reader(std::io::stdin().lock()).unwrap();
    let frame: SelectedWindowFrame = from_value(wire.clone()).unwrap();
    assert_eq!(frame.policy_generation, 3);
    assert_eq!(json!(frame.overview_jpeg), wire["overview_jpeg"]);
    let region = frame.region;
    assert_eq!(region.bounds(), LogicalRect::new(-160., -96., 128., 80.));
    assert_eq!(
        region.display(),
        DisplayMetrics {
            display_id: 2,
            bounds: LogicalRect::new(-1920., -1080., 1920., 1080.),
            backing_scale_x: 2.,
            backing_scale_y: 2.,
            primary_display_height: 982.,
        }
    );
    let [mask] = frame.applied_opaque_masks.as_slice() else {
        panic!("expected one mask");
    };
    assert_eq!(mask.bounds, LogicalRect::new(-144., -88., 32., 16.));
    let corner = LogicalPoint::new(mask.bounds.x, mask.bounds.y);
    assert_eq!(region.global_to_pixel(corner), Some((16, 8)));
    assert_eq!(region.pixel_to_global(16, 8), Some(corner));
    for v in 0..80 {
        for u in 0..128 {
            let point = region.pixel_to_global(u, v).unwrap();
            assert_eq!(region.global_to_pixel(point), Some((u, v)));
        }
    }

    assert!(from_value::<CaptureFramePacket>(wire.clone()).is_err());
    let mut straddling = wire.clone();
    straddling["region"]["bounds"]["x"] = json!(-127);
    assert!(from_value::<SelectedWindowFrame>(straddling).is_err());

    let mut mismatch = wire;
    mismatch["region"]["width_px"] = json!(127);
    assert!(from_value::<SelectedWindowFrame>(mismatch.clone()).is_err());
    // Matching declarations pass even though Swift decoded a 128-wide JPEG.
    mismatch["region"]["bounds"]["width"] = json!(127);
    let declared: SelectedWindowFrame = from_value(mismatch).unwrap();
    assert_eq!(declared.overview_jpeg, frame.overview_jpeg);
    println!("Window overview passed. Swift checked JPEG pixels and Rust checked declarations.");
}
