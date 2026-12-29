# Donet 0.2.0 preview · build 9

**Apple Silicon only · macOS 26+ · Russian interface**

Packaging revision **r1** adds the project license and third-party notices to the preview package. It is still application build 9, not a new model or a notarized binary.

Donet is a menu-bar assistant that can answer on your Mac or through a cloud provider you choose. No model, Python runtime, API key or user history ships in the app.

### What's in this preview

- Choose the recommended Qwen3.5-9B 6-bit, import a compatible local MLX model, connect your own cloud key, or skip all three. The welcome screen shows the model size before downloading.
- Save, replace or remove a key for a specific HTTPS API endpoint in macOS Keychain. Opening the example creates a draft, not a chargeable request. A failed explicit cloud request is not silently presented as a local answer.
- The composer distinguishes an offline reply from a local reply using web sources. Switching back to offline disables search. Opt-in search understands common Russian phrasings; the direct weather route does not require a downloaded model.
- Reopen saved conversations with ordinary image thumbnails, work from the main window or quick panel, and use the menu-bar icon if a hotkey is already in use.

### Get started

[Build from source](../README.md) on a supported Mac. If upgrading, quit the previous app fully first. Existing settings are retained on recognized AURA profiles. Local Qwen requires about **8.22 GB** of model files, plus at least **4 GB** free for a new runtime. Cloud setup needs neither.

### Verification and limits

Build 9 was tested on an M4 Mac with 16 GiB of unified memory: **265 Swift tests passed, 6 optional tests skipped**, plus packaged GUI scenarios in both themes. A real installed model answered a synthetic text question and described a synthetic image. Cloud credential flows and provider errors were tested with fake keys and mock providers. The usability walkthrough used real windows with a synthetic profile, not recruited participants.

A full new model-and-runtime download on a second Mac, real microphone input, paid cloud requests and a quarantined installation on a fresh system were **not** validated. Search and weather depend on external services; source links and provider terms still apply. The local preview DMG uses an **ad-hoc signature and is not notarized**. It is not a verified public installer. Do not disable Gatekeeper; a notarized binary distribution is a separate release step.

[Setup guide in Russian](README.ru.md) · [Privacy](Privacy.md) · [License](../LICENSE) · [Third-party terms](../THIRD_PARTY_NOTICES.md)
