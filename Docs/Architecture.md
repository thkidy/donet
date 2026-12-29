# Architecture

Donet is a native SwiftPM application for macOS. The window, menu-bar item and quick panel use SwiftUI and AppKit. The source target names still start with `Aura` for historical reasons; the product and executable are **Donet**. Existing installations retain the historical bundle identity for preferences and credential lookup.

## Follow a request

The composer captures the text, current processing mode and any explicitly chosen attachment. The app checks for a supported local command or an eligible web lookup, then routes model requests according to the selected mode. In strict offline mode it does not substitute an online provider for a missing model. Text typed by the user, a proposed model action and an external web snippet are distinct inputs: model output and search results do not get authority to run commands.

- **Local chat:** The recommended route starts a Python/MLX worker with the selected model on Apple Silicon. Input and output stream over process pipes; an HTTP model server is not required. The worker exits after the generation. Where available there are alternative system/local routes; capabilities depend on the chosen backend.
- **Web lookup:** Opt-in search uses fixed providers and limited page reads. A local model may propose a short query, which must pass validation before use. Current weather has its own path: city geocoding → modeled weather → attributed result, without loading the language model.
- **Cloud chat:** A provider-specific adapter uses the configured HTTPS endpoint and model. Credentials are looked up via Keychain; the app previews the proposed request and checks the user's budget/consent before sending. Compatible chat endpoints and OpenAI Responses use different request formats.
- **History:** Ordinary completed turns and eligible thumbnail previews are archived locally. User-selected branch summaries are drafts until explicitly accepted. Private-mode and selected-region inputs have different persistence rules. See [data handling](Privacy.md).

## Code map

| Directory | Responsibility |
| --- | --- |
| [Sources/AuraApp](../Sources/AuraApp) | App entry point, shared session, selection/routing, welcome and settings UI, packaged UI smoke scenarios |
| [Sources/AuraAI](../Sources/AuraAI) | Text and vision inference, streaming, model inspection and network-provider adapters |
| [Sources/AuraPublicHTTP](../Sources/AuraPublicHTTP) | Small C adapter for bounded public-page reads using the OS's libcurl |
| [Sources/AuraAgent](../Sources/AuraAgent) and [Sources/AuraTools](../Sources/AuraTools) | Bounded project workflows, queue, typed operations and permission checks |
| [Sources/AuraMemory](../Sources/AuraMemory) | SQLite history, local memory and export |
| [Sources/AuraVoice](../Sources/AuraVoice) | On-device speech, dictation and wake-word lifecycle |
| [Resources](../Resources), [Scripts](../Scripts), [Tests](../Tests) | App metadata, pinned model manifest, build/setup helpers and regression suites |

Normal test runs use mock services and synthetic data. Build, test and release instructions are in [Contributing](../CONTRIBUTING.md) and [Distribution](Distribution.md).
