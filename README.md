# Donet: local AI assistant for macOS

[Русский](Docs/README.ru.md) · English

Press **⌥ Space** to open Donet from the Mac menu bar. Chat offline with Qwen or another compatible MLX model on Apple Silicon, or drop in a screenshot and ask a vision model what it shows. Cloud chat with your own API key and web search are optional. The app’s interface is in Russian.

**[Download the Apple Silicon DMG](https://github.com/thkidy/donet/releases/download/v0.2.0-preview.9/Donet-0.2.0-preview.9-r1-arm64.dmg)** · [Release notes & checksums](https://github.com/thkidy/donet/releases/tag/v0.2.0-preview.9) · [Build from source](#build-from-source)

**Preview 0.2.0 (build 9) · macOS 26+ · Apple Silicon only.** The app is ad-hoc signed, not signed with Developer ID or notarized by Apple. If Gatekeeper blocks the download, build from source instead. Don’t disable macOS protections.

<img src="Docs/Images/welcome.png" alt="Donet’s Russian setup screen with choices for local Qwen, an existing model, or a cloud API key" width="620">

## Get started

1. Open the DMG, drag **Donet.app** to **Applications**, and launch it. If an older version of Donet is running, quit it first.
2. Click the menu bar icon or press **⌥ Space**. To try Donet without downloading a model, choose **Настроить позже** (“Set up later”) and type `который час` (“what time is it?”).
3. To start chatting, pick a setup below. You can change it later in **Модели** (“Models”). No model weights, Python runtime, or API key are bundled.

| First-run choice | What you need |
| --- | --- |
| **Qwen на Mac** · Recommended local model | The assistant can prepare a private Python/MLX environment and Qwen3.5-9B 6-bit. Allow **8.22 GB** for the model and **at least 4 GB extra** if you need the runtime. Download starts only when you confirm. Once installed, local generation works offline. |
| **У меня есть модель** · Bring a model | Select a complete compatible **MLX Safetensors folder**, including configuration and tokenizer, not an individual weights file. Use an existing compatible Python/MLX environment or let Donet set one up. Text, vision and reasoning support depend on the model. |
| **Подключить свой API-ключ** · Bring an API key | Choose OpenAI Responses or a compatible Chat Completions HTTPS endpoint and enter the provider's model ID. Keys are stored in macOS Keychain for that endpoint. Saving a key sends no request; the sample opens as an editable draft. Cloud use is billed by the provider and needs no MLX setup. |

## Try it

- **Talk about an image:** attach or paste a photo into a chat with a vision-capable local model. Ordinary saved chats retain a thumbnail, not the original file.
- **Find a current fact:** enable **Автопоиск** to let Donet look up an eligible public question or choose **Искать сейчас** for one search. Try `Сколько градусов в Омске?` for current weather. Weather uses the named city, not the Mac's location. Select **На Mac без сети** to turn search off again.
- **Keep work nearby:** reopen local conversations, accept a summary for one thread, or queue a supported action in a folder you select. System actions and permissions have their own controls. Dictation and wake by “Донет” are opt-in.

The recommended model was tested on an M4 with 16 GiB of unified memory; other models and context lengths have different memory needs. Cloud responses, search coverage, speech resources and provider availability depend on your setup. This is not a guarantee of factual accuracy.

## Build from source

Install Swift 6.2 or later and the macOS 26 SDK (Xcode or compatible Command Line Tools). In the checkout, next to `Package.swift`, run:

```sh
./Scripts/build.sh
open dist/Donet.app
```

Building the app does not download a model. [Run tests or contribute](CONTRIBUTING.md) · [Architecture](Docs/Architecture.md) · [Privacy](Docs/Privacy.md) · [Security](SECURITY.md) · [Distribution](Docs/Distribution.md) · [MIT License](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md).

## Help shape Donet

If Donet is useful to you, a star helps you find it again and follow future releases. Feedback on your first-run experience is especially welcome: [open an issue](https://github.com/thkidy/donet/issues/new/choose). Please don't include API keys or private chat content.
