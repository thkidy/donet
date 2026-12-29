# Third-party components and data

Donet's original source is licensed under the [MIT License](LICENSE). This does not change the terms for models, dependencies, services, operating-system frameworks, search results or content retrieved from other sites.

## Included or linked

- Donet's native code uses Apple Swift/SwiftUI/AppKit, Foundation, Speech, AVFoundation, Vision, ScreenCaptureKit, Foundation Models, Security, EventKit and related macOS frameworks under the applicable Apple/macOS SDK terms. Frameworks supplied by the OS are not copied into the DMG.
- macOS system SQLite and libcurl are dynamically linked, not vendored. Consult [SQLite copyright](https://www.sqlite.org/copyright.html) and [curl licence](https://curl.se/docs/copyright.html). The bundled app does not include a copy of their system libraries.

## Optional local models / inference runtime (not bundled)

- The optional setup downloads the [uv package manager (MIT or Apache-2.0)](https://github.com/astral-sh/uv#license), an [Astral-managed Python distribution](https://docs.astral.sh/uv/concepts/python-versions/#managed-python-distributions) and packages from PyPI after the user opts in. See the [CPython 3.12 license and notices](https://docs.python.org/3.12/license.html) and the notices in the installed distribution. The installer scripts and lockfile are bundled, not the downloaded tools.
- MLX by Apple Inc. — [MIT](https://github.com/ml-explore/mlx/blob/main/LICENSE).
- MLX-VLM — [MIT](https://github.com/Blaizzy/mlx-vlm/blob/main/LICENSE).
- The pinned Python dependencies are listed in `Scripts/requirements-mlx.lock` and installed by a user's separate explicit action. Their original licences and notices accompany the upstream packages. They are **not** redistributed in the DMG. If any later release bundles them, do a full transitive-licence review and include the required notices.
- Optional tested example [mlx-community/Qwen3.5-9B-6bit](https://huggingface.co/mlx-community/Qwen3.5-9B-6bit) is a converted [Qwen/Qwen3.5-9B](https://huggingface.co/Qwen/Qwen3.5-9B) model, identified as Apache-2.0 by its model card. Neither the model nor a dataset/tokenizer/weights copy ships with Donet. Other supported model families may use different licences and terms; choose only models you are entitled to use.
- Optional [llama.cpp](https://github.com/ggml-org/llama.cpp) is MIT-licensed; a user's own executable/model is not bundled. Apple Foundation Models are system-provided where available.

## Network services and search content

- [Mwmbl](https://mwmbl.org/) is an independent web index. Its [API terms](https://developer.mwmbl.org/terms/) allow commercial applications to access the API. They separately identify returned search data as [CC BY-NC-SA 4.0](https://creativecommons.org/licenses/by-nc-sa/4.0/), subject also to rights in the original material. Permission to use the API is not permission to redistribute its results commercially. Donet identifies the source of its results.
- Wikipedia / MediaWiki: [search API](https://www.mediawiki.org/wiki/API:Search) and [Wikipedia reuse/licensing](https://en.wikipedia.org/wiki/Wikipedia:Copyrights) (CC BY-SA 4.0 for article text where applicable). Sources are linked and identified, not a bundled copy of Wikipedia. Independent third-party site copyright/robots/terms remain applicable.
- Optional user-supplied cloud providers (OpenAI Responses API or compatible HTTPS endpoint) have their own terms, regions, pricing and data practices; Donet does not supply provider API credentials or an account. The OpenAI name identifies an optional integration, not endorsement.

- Current model-based weather data from [Open-Meteo](https://open-meteo.com/), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Donet reformats the values, local timestamp and WMO weather code; geocoding is based on [GeoNames](https://www.geonames.org/) via [Open-Meteo Geocoding](https://open-meteo.com/en/docs/geocoding-api). The free, keyless **hosted API is for noncommercial use** and rate-limited; data licensing is distinct from [service terms](https://open-meteo.com/en/terms). Commercial distributors/operators must review these terms and arrange their own eligible service. No weather data or credentials are shipped in the app.

No model weights, third-party service credentials, personal dialogues or installed Python libraries are included in the preview DMG.
