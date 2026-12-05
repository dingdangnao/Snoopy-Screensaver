# Continuous desktop-to-screen-saver playback (experimental)

This opt-in prototype keeps the live wallpaper renderer running while the screen saver displays its current output. Dismissing the screen saver leaves the desktop on the same running playback session. It does not freeze the desktop or resume from a saved resting pose.

## Implementation

- The setting is disabled by default and requires Live Wallpaper.
- Only the renderer's own layers and AVPlayer video outputs are sampled. The implementation does not capture the screen, other windows, the microphone, or the camera.
- A saver sends display-ID requests through a distributed notification. The companion publishes JPEG frames to a per-user runtime directory while those requests remain active.
- Requests expire after two seconds. A saver with no fresh frame for four seconds falls back to independent playback.
- Capture outputs are released when requests expire. Each display overwrites one frame file rather than accumulating a recording.
- Continuous mode keeps animation active and overrides the still-on-battery wallpaper option.

## Limitations and security considerations

This is a discussion prototype, not a production-ready transport.

- Maximum mirror size is 1920×1080 at a target of 24 fps, with JPEG compression and some latency.
- Encoding and file replacement add CPU/GPU work and filesystem writes. Avoiding per-frame disk I/O is a prerequisite for an efficient release.
- The mirror carries no audio.
- Distributed notifications do not authenticate their sender. Requests accept only numeric display IDs already owned by the wallpaper controller, but another process running as the same user could still request work.
- The frame directory is created with mode 0700. Processes with the same user identity can access it. The latest Snoopy animation image remains after capture ends; it is not a screenshot of the user's desktop.
- No new network endpoint, credential access, shell command execution, or permission grant is added by this feature.
- Pixel-perfect cross-process synchronization, different display layouts, sleep/wake, fast user switching, and long-running resource use need further validation.

## Validation performed

- Local ad-hoc-signed Xcode Release build for arm64 passed.
- All 138 Swift package tests passed, including pause-clock callback and timer coverage.
- `Tools/LiveMirrorSmoke.swift` exercises actual media with two views and an isolated preference suite/runtime. It checks changing video frames, an authored transition, continued frame production after mirror dismissal, and fallback after transport loss.
- An extended application-environment run produced 1,167 frames and 793 distinct JPEG hashes and passed those checks. Identical images during a resting pose are valid and do not mean playback stopped.
- A real system screen-saver start/stop was also exercised: it triggered frame output from the companion, and the desktop playback session continued after unlock. This was not a pixel-by-pixel end-to-end verification of the system host.
- The restricted command-line execution environment could not decode AVPlayer media; the successful media smoke runs were launched in an ordinary application environment.

No media pack, generated screenshots, runtime files, private preferences, credentials, or machine-specific logs are part of this change.

## Build

```sh
SNOOPY_COMPANION_ARCHS=arm64 xcodebuild \
  -project SnoopyTVScreenSaver.xcodeproj -scheme SnoopyTVScreenSaver \
  -configuration Release -derivedDataPath /tmp/snoopy-live-build \
  -destination 'generic/platform=macOS' ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
```

The resulting development build is ad-hoc signed, not signed with the upstream maintainer's Developer ID.

## Related installed-build fix

Settings version lookup now reads the source-tree fallback lazily. When a bundled version is present, opening settings no longer reads the build machine's source plist, which can block if that file resides in an unavailable cloud-backed location.

## Quiet desktop and night appearance

Both additions are opt-in and disabled by default.

- Quiet desktop pauses the renderer and its virtual playback clock while ordinary application windows are visible. When all windows are minimized, it resumes the existing timeline without requiring a desktop click, then requests a natural resting pose. Screen-saver activity resumes the same timeline; sleep requests a pause.
- Desktop detection uses window geometry and alpha only; it reads no window titles or screenshots and requests no Accessibility permission. Cursor-feedback windows owned by the computer-use helper are ignored. Window visibility is checked once per second. Third-party overlays and unusual window managers still need wider coverage.
- Startup ignores pause requests until video playback has advanced or a decoded image exists, preventing the initial render callbacks from being suspended over a black background.
- Night appearance offers automatic local time (18:00–06:00), always dark, system appearance, and off. Existing evening/night palettes are preferred, and a dimming layer is added. Baked-in movie content is dimmed rather than recolored into a true night scene.
- The media smoke test covers immediate startup pause, later pause, frozen playback time, resume, scene transitions, mirror dismissal, and stale-stream fallback.
- Installed single-display checks confirmed a visible Finder window pauses playback with unchanged player time; minimizing it resumes the same asset with increasing player time without a desktop click. This does not establish full multi-display or long-term lifecycle reliability.
