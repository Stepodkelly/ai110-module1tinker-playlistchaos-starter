# Runtime assets

These files are **placeholders** (0 bytes) so the project builds with the asset
declarations in `pubspec.yaml`. Replace each one with a real binary before
running on a device — an empty `.riv` will fail to load in `RiveAnimation`, and
empty `.mp3` files will fail to play (the player errors are caught, so the app
won't crash, but no sound will play).

## images/

- `dog_face.png` — static dog face shown as the app UI. Replace the
  placeholder with the real image. (A Rive animation can be swapped back in
  later via `RiveAnimation.asset` in `build()`.)

## audio/

Mapped from the mood string reported by central:

- `happiness.wav` — Happiness (mirror the user's joy) — *Happy Dog sounds.wav*
- `sadness.wav` — Sadness (empathise/mirror to validate the feeling) — *Sad dog sounds.wav*
- `fear.mp3` — Fear (calm, protective concerned face) — *Concerned dog sounds.mp3*
- `anger.mp3` — Anger (calming, stable concerned face) — *Concerned dog sounds 2.mp3*

These are real audio (no longer placeholders). The dog face image
(`images/dog_face.png`) is still a placeholder and must be supplied.
