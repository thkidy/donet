# Contributing to Donet

Issues and pull requests are welcome in Russian or English. The app's UI is currently in Russian. To report a bug, include the Donet build, macOS version, chip, route shown at **Send** and what happened. A short invented example is more useful than an entire log. Do not post API keys, personal conversations, database exports or unredacted screenshots. For security issues, read [SECURITY.md](SECURITY.md) first.

## Reproduce locally

Use an Apple Silicon Mac with macOS 26+, Swift 6.2+ and the macOS 26 SDK. From the root of the checkout:

```sh
swift test --jobs 2
python3 -B Scripts/test-gui-setup.py
python3 -B Scripts/test-profile-selection.py
python3 -B Scripts/test-source-export.py
./Scripts/build.sh
./Scripts/check-release-ui.sh
```

The last command needs a logged-in graphical macOS session. It exercises the packaged app with synthetic profiles; the ordinary suite requires neither MLX weights nor a paid key. Some live tests are opt-in. Do not enable them or download models merely to submit a change; state what you did and didn't run. Running `open dist/Donet.app` normally uses your own app data, unlike the synthetic test harness.

## Scope your change

- Keep UI changes keyboard-accessible; check dark/light appearance, cancellation and both the main window and quick panel when relevant.
- Keep offline mode offline. Use mock providers for ordinary tests. Do not add analytics, automatic model downloads, unconditional cloud calls or secrets to logs.
- Preserve the boundary between the direct user's command and model output or fetched content. Keep permission checks next to the operation they protect.
- Keep credentials in Keychain, model weights outside Git and generated builds outside the source tree. Use synthetic fixtures and diagrams or screenshots of a test-only window.
- For a bug fix, add the smallest regression test that reproduces the original behavior. For a performance change, document the scenario, hardware and before/after metric.

See [Architecture](Docs/Architecture.md) to find the relevant module and [Distribution](Docs/Distribution.md) for the release path. The project is [MIT-licensed](LICENSE); submit only material you have permission to contribute and identify third-party components separately.
