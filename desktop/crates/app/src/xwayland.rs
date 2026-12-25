//! Linux in a Wayland session: the app runs on XWayland, and takes the size
//! GNOME gives X11 apps there.
//!
//! With a fractional size (125 %) GNOME has X11 apps draw at the whole number
//! above it (2) and shrinks the picture. GPUI reads that from `Xft.dpi` once,
//! as it connects. But GNOME starts XWayland for the first X11 app, often this
//! one, and lets it in while its settings daemon is still writing: for some
//! milliseconds `Xft.dpi` is missing, or is the 96 of the system's Xresources,
//! and everything is drawn half as large as it should be. So the size is
//! waited for here, and handed to GPUI.

use std::ffi::OsStr;
#[cfg(target_os = "linux")]
use std::time::{Duration, Instant};

/// Whether to leave Wayland for XWayland: the session has both (`DISPLAY`
/// and `WAYLAND_DISPLAY` set), and `CONDUIT_WAYLAND` isn't `1`.
fn prefers_xwayland(
    display: Option<&OsStr>,
    wayland: Option<&OsStr>,
    keep_wayland: Option<&OsStr>,
) -> bool {
    let set = |value: Option<&OsStr>| value.is_some_and(|v| !v.is_empty());
    set(display) && set(wayland) && keep_wayland != Some(OsStr::new("1"))
}

/// Whether GNOME gives X11 apps their size: any part of `XDG_CURRENT_DESKTOP`
/// (`ubuntu:GNOME`).
fn is_gnome(desktop: &str) -> bool {
    desktop.split(':').any(|d| d.eq_ignore_ascii_case("GNOME"))
}

/// The scale in an XSETTINGS property: `Xft/DPI`, in 1/1024 of a dot, which
/// GNOME also writes to `Xft.dpi`, where GPUI reads it.
fn scale_in(settings: &[u8]) -> Option<f32> {
    let big_endian = *settings.first()? != 0;
    let u32_at = |at: usize| {
        let b = settings.get(at..at + 4)?.try_into().ok()?;
        Some(if big_endian {
            u32::from_be_bytes(b)
        } else {
            u32::from_le_bytes(b)
        })
    };
    let padded = |len: u32| (len as usize).next_multiple_of(4);
    let mut at = 12;
    for _ in 0..u32_at(8)? {
        // The type, a byte unused, the name's length in two, the name.
        let head = u32_at(at)?;
        let (kind, name_len) = if big_endian {
            (head >> 24, head & 0xffff)
        } else {
            (head & 0xff, head >> 16)
        };
        let name = settings.get(at + 4..at + 4 + name_len as usize)?;
        // Past the name and the setting's serial.
        at += 4 + padded(name_len) + 4;
        match kind {
            0 if name == b"Xft/DPI" => {
                let dpi = u32_at(at)? as i32;
                return (dpi > 0).then(|| dpi as f32 / 1024. / 96.);
            }
            0 => at += 4,
            1 => at += 4 + padded(u32_at(at)?),
            2 => at += 8,
            _ => return None,
        }
    }
    None
}

/// Takes the app to XWayland where the session has it, at the size GNOME gives
/// X11 apps. `CONDUIT_WAYLAND=1` keeps Wayland, and a `GPUI_X11_SCALE_FACTOR`
/// set already is left as it is.
///
/// # Safety
///
/// Changes the environment: no other thread may read it meanwhile, except
/// through `std::env`, which takes turns.
#[cfg(target_os = "linux")]
pub unsafe fn enter() {
    use std::env::{remove_var, set_var, var_os};
    if !prefers_xwayland(
        var_os("DISPLAY").as_deref(),
        var_os("WAYLAND_DISPLAY").as_deref(),
        var_os("CONDUIT_WAYLAND").as_deref(),
    ) {
        return;
    }
    // SAFETY: the caller's.
    unsafe { remove_var("WAYLAND_DISPLAY") };
    const SCALE: &str = "GPUI_X11_SCALE_FACTOR";
    let gnome = std::env::var("XDG_CURRENT_DESKTOP").is_ok_and(|d| is_gnome(&d));
    if gnome
        && var_os(SCALE).is_none_or(|v| v.is_empty())
        && let Ok(display) = std::env::var("DISPLAY")
        && let Some(scale) = gnomes_scale(display, Duration::from_secs(2))
    {
        // SAFETY: the caller's.
        unsafe { set_var(SCALE, scale.to_string()) };
    }
}

/// The size GNOME's settings daemon gives X11 apps, once it has: a fraction of
/// a second after the first of them started XWayland, else at once. None if it
/// isn't known within `limit`; GPUI then takes what it finds.
///
/// Nothing ends a wait for an X server that takes the connection and says
/// nothing, so a thread of its own asks, and is left behind then. It reads the
/// environment (the key to the display) only through `std::env`.
#[cfg(target_os = "linux")]
fn gnomes_scale(display: String, limit: Duration) -> Option<f32> {
    let until = Instant::now() + limit;
    let (tell, told) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .spawn(move || tell.send(ask_for_scale(&display, until)))
        .ok()?;
    told.recv_timeout(limit).ok()?
}

#[cfg(target_os = "linux")]
fn ask_for_scale(display: &str, until: Instant) -> Option<f32> {
    use x11rb::protocol::xproto::{AtomEnum, ConnectionExt as _};

    let (x, screen) = x11rb::connect(Some(display)).ok()?;
    let atom = |name: &str| {
        Some(
            x.intern_atom(false, name.as_bytes())
                .ok()?
                .reply()
                .ok()?
                .atom,
        )
    };
    let manager = atom(&format!("_XSETTINGS_S{screen}"))?;
    let settings = atom("_XSETTINGS_SETTINGS")?;
    let read = || {
        let owner = x.get_selection_owner(manager).ok()?.reply().ok()?.owner;
        let all = u32::MAX / 4;
        let found = x.get_property(false, owner, settings, AtomEnum::ANY, 0, all);
        scale_in(&found.ok()?.reply().ok()?.value)
    };
    loop {
        let scale = read();
        if scale.is_some() || Instant::now() >= until {
            return scale;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linux_prefers_xwayland_unless_asked_not_to() {
        let os = |v: &'static str| Some(OsStr::new(v));
        assert!(prefers_xwayland(os(":0"), os("wayland-0"), None));
        assert!(prefers_xwayland(os(":0"), os("wayland-0"), os("0")));
        assert!(!prefers_xwayland(os(":0"), os("wayland-0"), os("1")));
        assert!(
            !prefers_xwayland(None, os("wayland-0"), None),
            "no X server"
        );
        assert!(!prefers_xwayland(os(""), os("wayland-0"), None));
        assert!(!prefers_xwayland(os(":0"), None, None), "X11 already");
    }

    #[test]
    fn gnome_is_known_under_a_distributions_name_too() {
        assert!(is_gnome("GNOME") && is_gnome("ubuntu:GNOME"));
        assert!(!is_gnome("KDE") && !is_gnome("sway") && !is_gnome(""));
    }

    /// An XSETTINGS property as GNOME writes it: a string, a colour, a number
    /// and `Xft/DPI`, each name and string filled up to four bytes.
    fn settings(dpi: Option<i32>, big_endian: bool) -> Vec<u8> {
        let int = |v: u32| {
            if big_endian {
                v.to_be_bytes()
            } else {
                v.to_le_bytes()
            }
        };
        let mut out = vec![big_endian as u8, 0, 0, 0];
        out.extend(int(7));
        out.extend(int(3 + dpi.is_some() as u32));
        let mut add = |kind: u8, name: &str, value: &[u8]| {
            let len = name.len() as u16;
            out.extend([kind, 0]);
            out.extend(if big_endian {
                len.to_be_bytes()
            } else {
                len.to_le_bytes()
            });
            out.extend(name.as_bytes());
            out.resize(out.len().next_multiple_of(4), 0);
            out.extend(int(7));
            out.extend(value);
            out.resize(out.len().next_multiple_of(4), 0);
        };
        add(1, "Net/ThemeName", &[&int(7)[..], b"Adwaita"].concat());
        add(2, "Net/Accent", &[0; 8]);
        add(0, "Gdk/UnscaledDPI", &int(96 * 1024));
        if let Some(dpi) = dpi {
            add(0, "Xft/DPI", &int(dpi as u32));
        }
        out
    }

    #[test]
    fn the_scale_is_read_from_gnomes_settings() {
        for big_endian in [false, true] {
            let at = |dpi| scale_in(&settings(dpi, big_endian));
            assert_eq!(at(Some(192 * 1024)), Some(2.));
            assert_eq!(at(Some(96 * 1024)), Some(1.));
            assert_eq!(at(Some(120 * 1024)), Some(1.25), "larger text");
            assert_eq!(at(Some(-1)), None, "not set");
            assert_eq!(at(None), None);
        }
        let whole = settings(Some(192 * 1024), false);
        for end in 0..whole.len() {
            assert_eq!(scale_in(&whole[..end]), None, "cut at {end}");
        }
        // One string that claims to be as long as a length can say.
        let endless = [&[0; 8][..], &[1, 0, 0, 0, 1, 0, 0, 0], &[0; 4], &[255; 4]].concat();
        assert_eq!(scale_in(&endless), None);
    }

    /// An X server that takes the connection and says nothing doesn't hold up
    /// the start.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_silent_x_server_is_given_up() {
        let server = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        server.set_nonblocking(true).unwrap();
        let port = server.local_addr().unwrap().port();
        let display = format!("127.0.0.1:{}", port - 6000);
        assert_eq!(gnomes_scale(display, Duration::from_millis(200)), None);
        assert!(server.accept().is_ok(), "it was asked");
    }
}
