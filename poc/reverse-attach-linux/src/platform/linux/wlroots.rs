//! `Desktop` for wlroots compositors (labwc, sway, wayfire): `grim` (wlr-screencopy) for
//! frames (JPEG encoded in-process, `frame.rs`), a persistent virtual pointer (`seat.rs`,
//! wlr virtual-pointer) for the mouse, and `wtype` (virtual-keyboard) behind a persistent keyboard anchor for keys. Transient
//! `wlrctl`/`wtype` devices alone are dropped on a seat with no physical input — see seat.rs.
//!
//! Every helper is run with `WAYLAND_DISPLAY` / `XDG_RUNTIME_DIR` defaulted to the seat's
//! usual values, because a systemd unit or an ssh-started daemon has neither.

use std::process::Command;

use super::{frame, seat};
use crate::platform::desktop::{
    Button, Capture, Combo, Desktop, DesktopError, DisplayProbe, Format, Rect,
};

pub struct Wlroots;

extern "C" {
    fn getuid() -> u32;
}

pub(crate) fn seat_command(bin: &str) -> Command {
    let mut cmd = Command::new(bin);
    if std::env::var_os("WAYLAND_DISPLAY").is_none() {
        cmd.env("WAYLAND_DISPLAY", "wayland-0");
    }
    if std::env::var_os("XDG_RUNTIME_DIR").is_none() {
        // SAFETY: getuid has no preconditions and cannot fail.
        cmd.env(
            "XDG_RUNTIME_DIR",
            format!("/run/user/{}", unsafe { getuid() }),
        );
    }
    cmd
}

fn run_seat(bin: &str, args: &[String]) -> Result<(), DesktopError> {
    let out = seat_command(bin)
        .args(args)
        .output()
        .map_err(|e| format!("{bin}: {e}"))?;
    if out.status.success() {
        Ok(())
    } else {
        Err(format!(
            "{bin} {} failed ({}): {}",
            args.join(" "),
            out.status,
            String::from_utf8_lossy(&out.stderr).trim()
        ))
    }
}

fn sv(parts: &[&str]) -> Vec<String> {
    parts.iter().map(|s| s.to_string()).collect()
}

fn release_modifier_args(modifiers: &[String]) -> Vec<String> {
    let mut args = Vec::with_capacity(modifiers.len() * 2);
    for m in modifiers.iter().rev() {
        args.push("-m".into());
        args.push(m.clone());
    }
    args
}

fn key_press_with(
    combo: &Combo,
    mut run_wtype: impl FnMut(&[String]) -> Result<(), DesktopError>,
) -> Result<(), DesktopError> {
    let mut args: Vec<String> = Vec::new();
    for m in &combo.modifiers {
        args.push("-M".into());
        args.push(m.clone());
    }
    if !combo.modifiers.is_empty() {
        // wtype's own keyboard arrives with a fresh keymap; give the client a moment to
        // apply it and the modifier state before the key, or shortcuts land as plain keys.
        args.push("-s".into());
        args.push("40".into());
    }
    args.push("-k".into());
    args.push(combo.key.clone());
    args.extend(release_modifier_args(&combo.modifiers));

    if let Err(err) = run_wtype(&args) {
        if !combo.modifiers.is_empty() {
            // Best-effort release so a failed wtype after -M doesn't leave modifiers stuck.
            let release_args = release_modifier_args(&combo.modifiers);
            let _ = run_wtype(&release_args);
        }
        return Err(err);
    }
    Ok(())
}

fn grim_command(scale: f64, region: Option<Rect>, filetype: &str) -> Command {
    let mut cmd = seat_command("grim");
    cmd.arg("-s").arg(format!("{scale}"));
    if let Some(r) = region {
        cmd.arg("-g").arg(grim_geometry(r));
    }
    cmd.arg("-t").arg(filetype);
    cmd.arg("-"); // stdout
    cmd
}

/// grim's `-g` syntax: `x,y wxh` in layout coordinates.
fn grim_geometry(r: Rect) -> String {
    format!("{},{} {}x{}", r.x, r.y, r.width, r.height)
}

pub(crate) fn probe_wayland_display(
    wayland_display: &str,
    xdg_runtime_dir: &str,
    run_grim: impl FnOnce() -> std::io::Result<std::process::Output>,
) -> DisplayProbe {
    let socket_path = if std::path::Path::new(wayland_display).is_absolute() {
        std::path::PathBuf::from(wayland_display)
    } else {
        std::path::Path::new(xdg_runtime_dir).join(wayland_display)
    };
    if !socket_path.exists() {
        return DisplayProbe::Unknown("wayland_socket_missing");
    }

    match run_grim() {
        Ok(out) if out.status.success() => DisplayProbe::Ok("grim_capture_ok"),
        Ok(out) => {
            let stderr = String::from_utf8_lossy(&out.stderr).to_lowercase();
            if stderr.contains("screencopy")
                || stderr.contains("no output")
                || stderr.contains("denied")
                || stderr.contains("not authorized")
                || stderr.contains("failed to connect")
            {
                DisplayProbe::No("grim_capture_denied")
            } else {
                DisplayProbe::Unknown("grim_probe_inconclusive")
            }
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            DisplayProbe::Unknown("grim_not_found")
        }
        Err(_) => DisplayProbe::Unknown("grim_spawn_failed"),
    }
}

impl Desktop for Wlroots {
    fn display_probe(&self) -> DisplayProbe {
        let wayland_display =
            std::env::var("WAYLAND_DISPLAY").unwrap_or_else(|_| "wayland-0".to_string());
        let xdg_runtime_dir = std::env::var("XDG_RUNTIME_DIR")
            .unwrap_or_else(|_| format!("/run/user/{}", unsafe { getuid() }));
        probe_wayland_display(&wayland_display, &xdg_runtime_dir, || {
            grim_command(0.05, None, "png").output()
        })
    }

    fn layout(&self) -> Result<Rect, DesktopError> {
        let (x, y, width, height) = seat::layout()?;
        Ok(Rect {
            x,
            y,
            width,
            height,
        })
    }

    fn capture(
        &self,
        region: Option<Rect>,
        scale: f64,
        format: Format,
    ) -> Result<Capture, DesktopError> {
        // JPEG: grim writes raw PPM and we encode it, because Debian's grim has no libjpeg.
        let filetype = match format {
            Format::Png => "png",
            Format::Jpeg { .. } => "ppm",
        };
        let out = grim_command(scale, region, filetype)
            .output()
            .map_err(|e| format!("grim: {e}"))?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return Err(format!("grim failed ({}): {err}", out.status));
        }
        match format {
            Format::Png => {
                let (width, height) = frame::png_dimensions(&out.stdout)?;
                Ok(Capture {
                    bytes: out.stdout,
                    format: "png",
                    width,
                    height,
                })
            }
            Format::Jpeg { quality } => {
                let img = frame::parse_ppm(&out.stdout)?;
                Ok(Capture {
                    bytes: frame::encode_jpeg(&img, quality)?,
                    format: "jpeg",
                    width: img.width,
                    height: img.height,
                })
            }
        }
    }

    /// Absolute motion over the whole output layout (screenshot pixels at scale 1).
    fn pointer_goto(&self, x: f64, y: f64) -> Result<(), DesktopError> {
        seat::pointer_goto(x, y)
    }

    fn pointer_move_rel(&self, dx: f64, dy: f64) -> Result<(), DesktopError> {
        seat::pointer_move_rel(dx, dy)
    }

    fn pointer_click(&self, button: Button) -> Result<(), DesktopError> {
        seat::pointer_click(button)
    }

    fn pointer_press(&self, button: Button) -> Result<(), DesktopError> {
        seat::pointer_press(button)
    }

    fn pointer_release(&self, button: Button) -> Result<(), DesktopError> {
        seat::pointer_release(button)
    }

    fn pointer_scroll(&self, dx: f64, dy: f64) -> Result<(), DesktopError> {
        seat::pointer_scroll(dx, dy)
    }

    fn key_type(&self, text: &str) -> Result<(), DesktopError> {
        seat::ensure_keyboard(seat_command)?;
        // `--` so text starting with '-' is not parsed as a flag.
        run_seat("wtype", &sv(&["--", text]))
    }

    fn key_press(&self, combo: &Combo) -> Result<(), DesktopError> {
        seat::ensure_keyboard(seat_command)?;
        key_press_with(combo, |args| run_seat("wtype", args))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn grim_gets_scale_region_and_filetype() {
        let r = Rect {
            x: -10,
            y: 20,
            width: 300,
            height: 40,
        };
        let cmd = grim_command(0.5, Some(r), "ppm");
        let args: Vec<_> = cmd.get_args().map(|a| a.to_str().unwrap()).collect();
        assert_eq!(args, ["-s", "0.5", "-g", "-10,20 300x40", "-t", "ppm", "-"]);
        let cmd = grim_command(1.0, None, "png");
        let args: Vec<_> = cmd.get_args().map(|a| a.to_str().unwrap()).collect();
        assert_eq!(args, ["-s", "1", "-t", "png", "-"]);
    }

    #[test]
    fn key_press_success_runs_single_wtype_with_press_and_release() {
        let combo = Combo {
            modifiers: vec!["ctrl".into(), "shift".into()],
            key: "a".into(),
        };
        let mut calls: Vec<Vec<String>> = Vec::new();
        let res = key_press_with(&combo, |args| {
            calls.push(args.to_vec());
            Ok(())
        });
        assert_eq!(res, Ok(()));
        assert_eq!(
            calls,
            vec![sv(&[
                "-M", "ctrl", "-M", "shift", "-s", "40", "-k", "a", "-m", "shift", "-m", "ctrl"
            ])]
        );
    }

    #[test]
    fn key_press_error_with_modifiers_runs_best_effort_release() {
        let combo = Combo {
            modifiers: vec!["ctrl".into(), "shift".into()],
            key: "a".into(),
        };
        let mut calls: Vec<Vec<String>> = Vec::new();
        let res = key_press_with(&combo, |args| {
            calls.push(args.to_vec());
            if calls.len() == 1 {
                Err("wtype failed".into())
            } else {
                Ok(())
            }
        });
        assert_eq!(res, Err("wtype failed".to_string()));
        assert_eq!(
            calls,
            vec![
                sv(&[
                    "-M", "ctrl", "-M", "shift", "-s", "40", "-k", "a", "-m", "shift", "-m", "ctrl"
                ]),
                sv(&["-m", "shift", "-m", "ctrl"]),
            ]
        );
    }

    #[test]
    fn key_press_error_preserves_original_error_when_release_also_fails() {
        let combo = Combo {
            modifiers: vec!["alt".into()],
            key: "Tab".into(),
        };
        let mut calls: Vec<Vec<String>> = Vec::new();
        let res = key_press_with(&combo, |args| {
            calls.push(args.to_vec());
            if calls.len() == 1 {
                Err("primary wtype failure".into())
            } else {
                Err("release wtype failure".into())
            }
        });
        assert_eq!(res, Err("primary wtype failure".to_string()));
        assert_eq!(calls.len(), 2);
        assert_eq!(calls[1], sv(&["-m", "alt"]));
    }

    #[test]
    fn key_press_error_without_modifiers_skips_release() {
        let combo = Combo {
            modifiers: Vec::new(),
            key: "Return".into(),
        };
        let mut calls: Vec<Vec<String>> = Vec::new();
        let res = key_press_with(&combo, |args| {
            calls.push(args.to_vec());
            Err("wtype failed".into())
        });
        assert_eq!(res, Err("wtype failed".to_string()));
        assert_eq!(calls, vec![sv(&["-k", "Return"])]);
    }

    #[test]
    fn run_seat_with_fake_wtype_binary_releases_modifiers_on_error() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!(
            "oab-fake-wtype-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let log_path = dir.join("calls.log");
        let script_path = dir.join("wtype");
        let script = format!(
            r#"#!/bin/sh
printf "%s\n" "$*" >> "{}"
for arg in "$@"; do
  if [ "$arg" = "-M" ]; then
    echo "compositor error" >&2
    exit 1
  fi
done
exit 0
"#,
            log_path.display()
        );
        std::fs::write(&script_path, script).unwrap();
        let mut perms = std::fs::metadata(&script_path).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&script_path, perms).unwrap();

        let combo = Combo {
            modifiers: vec!["ctrl".into(), "alt".into()],
            key: "Delete".into(),
        };
        let script_str = script_path.to_str().unwrap();
        let res = key_press_with(&combo, |args| run_seat(script_str, args));
        let err = res.expect_err("expected primary fake wtype call to fail");
        assert!(err.contains("compositor error"), "unexpected err: {err}");

        let logged = std::fs::read_to_string(&log_path).unwrap();
        let lines: Vec<_> = logged.lines().collect();
        assert_eq!(
            lines,
            vec![
                "-M ctrl -M alt -s 40 -k Delete -m alt -m ctrl",
                "-m alt -m ctrl",
            ]
        );

        let _ = std::fs::remove_dir_all(&dir);
    }
}
