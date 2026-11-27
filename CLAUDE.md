# Screenshare

Streams Mac windows to a phone (foldable-aware). See README.md for how it works and how to build.

- `Shared/` is the `ScreenshareKit` package used by both apps. Anything that doesn't need Apple
  frameworks goes there with tests; Network.framework code is wrapped in `#if canImport(Network)`.
- The Xcode project is generated from `project.yml` with XcodeGen. Don't commit `*.xcodeproj` or
  the generated `Info.plist` files; change `project.yml` instead.
- Swift 5 language mode. Main-actor models (`SenderModel`, `ReceiverModel`) own the UI state; video
  goes straight from the capture/network queues without hopping to the main thread.
- The wire format is in `Framing.swift`. Bump `protocolVersion` in `Messages.swift` when it changes,
  because a future Windows sender must speak it too.
