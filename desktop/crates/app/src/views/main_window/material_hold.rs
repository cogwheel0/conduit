//! When the Mac sidebar's material may leave the window.

/// The sidebar's material leaves only after [`MaterialHold::FRAMES`] frames
/// drawn without the sidebar. AppKit shows a view's removal at once, while
/// GPUI's frames reach the screen a frame or more later: taken off in the
/// frame the sidebar went, the material left the sidebar GPUI still showed
/// over bare wallpaper for a frame (seen with Reduce Motion's instant hide).
/// Behind the content's opaque fill, a material kept a little longer shows
/// nothing; one asked for again meanwhile simply stays.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MaterialHold(u8);

/// What to do with the material this frame.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum MaterialStep {
    /// Show it this wide, or take it off.
    Sync(Option<f64>),
    /// Keep it up, and draw again next frame.
    Hold,
}

impl MaterialHold {
    pub const FRAMES: u8 = 3;

    /// `want`: the material's width this frame (`None`: no sidebar);
    /// `shown`: whether it is up.
    pub fn step(&mut self, want: Option<f64>, shown: bool) -> MaterialStep {
        if want.is_some() || !shown || self.0 >= Self::FRAMES {
            self.0 = 0;
            return MaterialStep::Sync(want);
        }
        self.0 += 1;
        MaterialStep::Hold
    }
}

#[cfg(test)]
mod tests {
    use super::{MaterialHold, MaterialStep};

    #[test]
    fn the_material_leaves_only_after_frames_without_the_sidebar() {
        let mut hold = MaterialHold::default();
        assert_eq!(hold.step(Some(260.), false), MaterialStep::Sync(Some(260.)));
        assert_eq!(hold.step(Some(260.), true), MaterialStep::Sync(Some(260.)));
        // The sidebar went (Reduce Motion's instant hide): kept up while the
        // frames without it reach the screen, then taken off.
        for _ in 0..MaterialHold::FRAMES {
            assert_eq!(hold.step(None, true), MaterialStep::Hold);
        }
        assert_eq!(hold.step(None, true), MaterialStep::Sync(None));
        assert_eq!(hold.step(None, false), MaterialStep::Sync(None));
        // Back before it left: it stays, and the next hide waits again.
        assert_eq!(hold.step(None, true), MaterialStep::Hold);
        assert_eq!(hold.step(Some(260.), true), MaterialStep::Sync(Some(260.)));
        assert_eq!(hold.step(None, true), MaterialStep::Hold);
    }
}
