# Offline selected-window compatibility check

Run `macos/Integration/WindowOverview/run.sh` on macOS with Swift 6 and Rust
and the locked fd-protocol dependencies cached. Only the gate, raster and
protocol crate with its dependencies are built. The synthetic frame travels
through a pipe. No desktop access, permissions or network are needed.

Swift feeds a white 256×160 bitmap into the logical-point gate at 2×.
ImageIO checks the JPEG metadata and decodes the 128×80 result. The test
checks every pixel against an asymmetric black mask with tolerance for
resampling and JPEG loss. Rust reads the Swift JSON, checks global coordinates
and rejects invalid geometry and legacy interpretation.

The last case deliberately declares a 127-point window and 127-pixel width
with the same 128-pixel JPEG. Rust accepts those consistent declarations.
A real handoff still needs independent image, identity and policy checks.
