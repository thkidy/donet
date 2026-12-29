# Where data goes in Donet

Donet has no required Donet account. Local chat, web lookup and cloud inference are separate choices. A model running locally does **not** mean an explicitly enabled web lookup is offline.

| Action | Recipient or storage |
| --- | --- |
| Choose **На Mac без сети** (“On Mac, offline”) | The local model or tool handles the request. Choosing this route turns off one-shot/automatic web search and cancels an outstanding lookup. Without an installed model, a chat request can fail; offline mode does not send it to a cloud fallback. |
| Opt into **web search** | The configured search services (Mwmbl and, when relevant, Russian Wikipedia) receive the eligible search phrase and connection data, including IP. Donet may read up to two supported public result pages. Page hosts see the connection too. Donet does not send the whole chat, saved memory or attachments as the search query. Results and model answers can be wrong. |
| Ask about **current weather with search enabled** | Open-Meteo receives the named city for geocoding, then city coordinates for forecast data. Donet does not request device geolocation for this. The figure is a model estimate with a timestamp, not a reading from your own sensor. |
| Add **your cloud API key** | The exact provider address is part of the credential's identity in macOS Keychain. Saving or replacing a key is local. The provider receives the authenticated request only when you submit and confirm the proposed cloud request. Examine the preview, endpoint, model and budget before proceeding. Provider charges and retention policies apply. Removing the key here does not revoke it at the provider. |
| Install a **model or runtime** | Only after you choose setup: the recommended model is fetched from Hugging Face; managed runtime setup downloads tools and dependencies from GitHub and PyPI. Download hosts see requests and connection details. No MLX runtime, model weights or cloud account are bundled in the DMG. |
| Use a **permission-dependent tool** | Dictation, selected screen regions, Calendar and other tools use the corresponding macOS permissions. Permission to use one feature does not grant access to all of them. Wake-word listening is opt-in; it is not enabled by installing the app. |

**History:** Ordinary conversations, accepted memory and image previews can be stored in a local SQLite database. It is **not an encrypted vault**. A saved ordinary image attachment has a recompressed thumbnail; its original file and location are not archived as the attachment. A thumbnail can still show sensitive content. JSON export is readable and can contain messages, memory and thumbnails; review before sharing. Provider credentials are not included in that export.

**Private mode:** New activity runs locally without chat history or memory writes. Web search and cloud requests are disabled. Turning it on does not erase previously saved conversations, notes, files or backups. Use the data controls to remove saved records. Deletion in the app cannot erase separate exports or guarantee removal from system backups and snapshots.

**Sending a bug report:** Use invented prompts and mock data. Never attach an exported conversation, private photo, API header, Keychain dump or full system log. See [Security](../SECURITY.md) if the problem exposes private data. For external service terms and attribution, see [Third-party notices](../THIRD_PARTY_NOTICES.md).
