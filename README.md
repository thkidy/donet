# Donet

[Русское руководство](Docs/README.ru.md) · [Privacy](Docs/Privacy.md) · [Build 9 release notes](Docs/Release-0.2.0-preview.9.md)

Donet is a Russian-language assistant for the Mac menu bar. Press **⌥ Space** to ask a quick question, describe a picture you attach, or run a local command. For chat, use a model on your Mac or connect your own cloud API account. Web search is optional and off by default.

**Preview 0.2.0, build 9 · Apple Silicon · macOS 26 or newer.** The source is available under the [MIT License](LICENSE). The preview app is ad-hoc signed, **not Apple-notarized**. A downloaded DMG may be rejected by Gatekeeper. Build from source or wait for a Developer ID–signed, notarized release; do not disable macOS protections.

## Start on your Mac

On an Apple Silicon Mac with Swift 6.2 or later and the macOS 26 SDK (Xcode or compatible Command Line Tools), download or clone the source. In the directory containing `Package.swift`, run:

```sh
./Scripts/build.sh
open dist/Donet.app
```

Building the app does not download a model. Donet lives in the menu bar: if no window is visible, click its menu icon or press **⌥ Space**. Quit any older Donet or AURA before starting the new build.

## Choose how to chat

| First-run choice | What you need |
| --- | --- |
| **Qwen на Mac** · Recommended local model | The assistant can prepare a private Python/MLX environment and Qwen3.5-9B 6-bit. Allow **8.22 GB** for the model and **at least 4 GB extra** if you need the runtime. Download starts only when you confirm. Once installed, local generation works offline. |
| **У меня есть модель** · Bring a model | Select a complete compatible **MLX Safetensors folder**, including configuration and tokenizer, not an individual weights file. Use an existing compatible Python/MLX environment or let Donet set one up. Text, vision and reasoning support depend on the model. |
| **Подключить свой API-ключ** · Bring an API key | Choose OpenAI Responses or a compatible Chat Completions HTTPS endpoint and enter the provider's model ID. Keys are stored in macOS Keychain for that endpoint. Saving a key sends no request; the sample opens as an editable draft. Cloud use is billed by the provider and needs no MLX setup. |

Or choose **Настроить позже** (“Set up later”) and ask `который час` (“what time is it?”) to try a local tool without a model or key. Revisit **Модели** (“Models”) whenever you want.

<details>
<summary>See the first-run screen</summary>

![Donet’s Russian welcome screen, showing the three setup choices and the option to skip](Docs/Images/welcome.png)

</details>

## What else can it do?

- **Talk about an image:** attach or paste a photo into a chat with a vision-capable local model. Ordinary saved chats retain a thumbnail, not the original file.
- **Find a current fact:** enable **Автопоиск** to let Donet look up an eligible public question or choose **Искать сейчас** for one search. Try `Сколько градусов в Омске?` for current weather. Weather uses the named city, not the Mac's location. Select **На Mac без сети** to turn search off again.
- **Keep work nearby:** reopen local conversations, accept a summary for one thread, or queue a supported action in a folder you select. System actions and permissions have their own controls. Dictation and wake by “Донет” are opt-in.

The UI is in Russian. The recommended model was tested on an M4 with 16 GiB of unified memory; other models and context lengths have different memory needs. Cloud responses, search coverage, speech resources and provider availability depend on your setup. This is not a guarantee of factual accuracy.

**Developers:** [Architecture](Docs/Architecture.md) · [Run tests & contribute](CONTRIBUTING.md) · [Report a security concern](SECURITY.md) · [Distribution](Docs/Distribution.md) · [Third-party notices](THIRD_PARTY_NOTICES.md).
