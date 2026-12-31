# Changelog

## [0.5.38](https://github.com/wippyai/framework/compare/llm-v0.5.37...llm-v0.5.38) (2026-12-31)


### Bug Fixes

* **llm:** drop sampling values Claude rejects while it thinks ([#401](https://github.com/wippyai/framework/issues/401)) ([d8bc278](https://github.com/wippyai/framework/commit/d8bc2783d9edbbff29a8e4157fb0c533a5720ade))

## [0.5.37](https://github.com/wippyai/framework/compare/llm-v0.5.36...llm-v0.5.37) (2026-12-28)


### Bug Fixes

* **llm:** fix streaming tool-call truncation, invalid arg replay, and O(N^2) stream parsers ([#398](https://github.com/wippyai/framework/issues/398)) ([ea3d184](https://github.com/wippyai/framework/commit/ea3d184386b9842de94d5c9d32bc87e6bfd8baeb))

## [0.5.36](https://github.com/wippyai/framework/compare/llm-v0.5.35...llm-v0.5.36) (2026-12-22)


### Bug Fixes

* **llm:** a missing model carries the message and the kind of the resolver's error ([7803bb2](https://github.com/wippyai/framework/commit/7803bb2fe1cf92f7169bc0715e892f5fbc48d6f1))

## [0.5.35](https://github.com/wippyai/framework/compare/llm-v0.5.34...llm-v0.5.35) (2026-12-22)


### Bug Fixes

* **llm:** fail Claude streams that close before message_stop ([59ed5bf](https://github.com/wippyai/framework/commit/59ed5bf41b8ae50ef923dc09ebd06e0c0971d34a))
* **llm:** fail OpenAI Responses streams that close before a terminal event ([2b88f9c](https://github.com/wippyai/framework/commit/2b88f9c3cee63434c46a51a805c31081b14b9900))
* **llm:** frame OpenAI-compatible streams with CRLF line endings ([cff221c](https://github.com/wippyai/framework/commit/cff221ce78de7fb7607126af8cc0fb95ee67f1aa))
* **llm:** read response headers in any case the transport delivers them ([3231b2a](https://github.com/wippyai/framework/commit/3231b2a1c23a575f84e30fe9ae9e1e79f83c4b2e))
* **llm:** read the whole error body of a refused stream ([141906e](https://github.com/wippyai/framework/commit/141906e31528702c8564e38b355c905d2d73c915))
* **llm:** send the Bedrock model id as one URL path segment ([592927f](https://github.com/wippyai/framework/commit/592927fcc9d9917ccccb13e60dbccfccdd908ead))
* **llm:** send the Google token exchange form encoded ([88652e9](https://github.com/wippyai/framework/commit/88652e9b7b60c4bd9566e7843de3f7c8d9403773))
* **llm:** use the configured project on Vertex AI ([b743e2b](https://github.com/wippyai/framework/commit/b743e2ba1de62e376610129d2aab7656855bafc3))

## [0.5.34](https://github.com/wippyai/framework/compare/llm-v0.5.33...llm-v0.5.34) (2026-12-19)


### Bug Fixes

* **llm:** a bound resolver's typed not-found refusal supplies the not-found message ([#355](https://github.com/wippyai/framework/issues/355)) ([3e6aa3a](https://github.com/wippyai/framework/commit/3e6aa3a48fd11c2a313be4a16b3dca8ef89cda6b))

## [0.5.33](https://github.com/wippyai/framework/compare/llm-v0.5.32...llm-v0.5.33) (2026-12-11)


### Bug Fixes

* **llm:** configure system placement and reasoning replay per route ([#339](https://github.com/wippyai/framework/issues/339)) ([f509c2e](https://github.com/wippyai/framework/commit/f509c2eed476631df98bfc1cd168a3129353da5a))

## [0.5.32](https://github.com/wippyai/framework/compare/llm-v0.5.31...llm-v0.5.32) (2026-12-10)


### Bug Fixes

* **agent:** require wippy/llm 0.5.31 ([#331](https://github.com/wippyai/framework/issues/331)) ([cb48c5f](https://github.com/wippyai/framework/commit/cb48c5f4db7665c38e88f03b2018b315beffbca9))
* **llm:** return refused model resolver and usage tracker contract errors ([#317](https://github.com/wippyai/framework/issues/317)) ([11679da](https://github.com/wippyai/framework/commit/11679dac27704c03bd54b51098ffb8a58f9f5af7))

## [0.5.31](https://github.com/wippyai/framework/compare/llm-v0.5.30...llm-v0.5.31) (2026-12-10)


### Features

* **llm,agent:** thinking display option and normalized thinking kinds ([#326](https://github.com/wippyai/framework/issues/326)) ([db521a0](https://github.com/wippyai/framework/commit/db521a063286b7a59f507f21a61c7b1601d1fd8f))
* Add optional thinking chunk kinds from provider streams for live thinking labels.
* Add optional `thinking_display` mappings for Claude, Bedrock, OpenAI Responses, and Gemini. Generic OpenAI-compatible providers ignore the option and log a WARN on each request.
* Normalize captured thinking kinds across providers. Successful responses always set `metadata.thinking` and `metadata.thinking_kind`, using `""` and `"none"` when no thinking is captured. Code that tested `metadata.thinking` for presence must now test for an empty string. OpenAI-compatible stream and non-stream responses label selected detail summaries as `summary`.
* Support OpenAI `response.reasoning_text.delta` streaming alongside summary deltas.


### Bug Fixes

* Keep Gemini thought summaries out of answers and retain them in stream and non-stream thinking metadata.
* Keep Google's default thinking capability as `none`. Send `includeThoughts` only for routes with a declared thinking capability.

## [0.5.30](https://github.com/wippyai/framework/compare/llm-v0.5.29...llm-v0.5.30) (2026-11-26)


### Bug Fixes

* **llm:** return Bedrock attachment mapping errors from structured output ([#315](https://github.com/wippyai/framework/issues/315)) ([6bdb1e2](https://github.com/wippyai/framework/commit/6bdb1e2e9713e3e12abb6452ca66b59b1a176bbd))

## [0.5.29](https://github.com/wippyai/framework/compare/llm-v0.5.28...llm-v0.5.29) (2026-11-26)


### Features

* **llm:** Bedrock guardrails on the end user's marked message ([#312](https://github.com/wippyai/framework/issues/312)) ([be59559](https://github.com/wippyai/framework/commit/be5955996f1ffb41f244e4937487b51dc14cf3c8))


### Bug Fixes

* **llm:** send no reasoning_effort for zero thinking effort on OpenAI-compatible endpoints ([#306](https://github.com/wippyai/framework/issues/306)) ([db290ef](https://github.com/wippyai/framework/commit/db290efe2998d3be868d85d771dc825cce6653b3))
* **llm:** stream tool call arguments as JSON text ([#311](https://github.com/wippyai/framework/issues/311)) ([e22a836](https://github.com/wippyai/framework/commit/e22a836f1bc26ab9b5f7a50d46d57f920a80b38f))

## [0.5.28](https://github.com/wippyai/framework/compare/llm-v0.5.27...llm-v0.5.28) (2026-11-25)


### Bug Fixes

* **llm:** name the unresolved variable of an env reference ([#305](https://github.com/wippyai/framework/issues/305)) ([6e363f7](https://github.com/wippyai/framework/commit/6e363f7929cca87f231c1f6746ac51aa46b1d014))
* **llm:** validate Bedrock Converse attachment formats ([#309](https://github.com/wippyai/framework/issues/309)) ([4fc42de](https://github.com/wippyai/framework/commit/4fc42de3decfc9f27ed62183c9ffae4c0b46e409))

## [0.5.27](https://github.com/wippyai/framework/compare/llm-v0.5.26...llm-v0.5.27) (2026-11-22)


### Bug Fixes

* **llm:** preserve the default wire format when context clears text_content ([#299](https://github.com/wippyai/framework/issues/299)) ([b487252](https://github.com/wippyai/framework/commit/b487252c3f680b6e1a5703ccc24f50fdd9af8fe0))

## [0.5.26](https://github.com/wippyai/framework/compare/llm-v0.5.25...llm-v0.5.26) (2026-11-22)


### Features

* **llm:** text_content driver option for string message content on OpenAI-compatible endpoints ([#296](https://github.com/wippyai/framework/issues/296)) ([ea94279](https://github.com/wippyai/framework/commit/ea942799117922929f72c8dc2db115c442daf288))

## [0.5.25](https://github.com/wippyai/framework/compare/llm-v0.5.24...llm-v0.5.25) (2026-11-22)


### Bug Fixes

* **llm:** map OpenAI-compatible reasoning and reasoning_content to thinking ([#295](https://github.com/wippyai/framework/issues/295)) ([19660cb](https://github.com/wippyai/framework/commit/19660cbccb29ab2f230ec52595df45833f4897b7))

## [0.5.24](https://github.com/wippyai/framework/compare/llm-v0.5.23...llm-v0.5.24) (2026-11-22)


### Bug Fixes

* **llm:** keep null tool call arguments and send json.raw tool schemas as written ([#272](https://github.com/wippyai/framework/issues/272)) ([ab403d1](https://github.com/wippyai/framework/commit/ab403d144c4a1b1977fce087d835327ec70440fd))

## [0.5.23](https://github.com/wippyai/framework/compare/llm-v0.5.22...llm-v0.5.23) (2026-11-21)


### Bug Fixes

* **llm:** handle scalar OpenAI-compatible responses before decoding metadata ([#290](https://github.com/wippyai/framework/issues/290)) ([b953d08](https://github.com/wippyai/framework/commit/b953d08168e434b67950164293d837f8842465df))

## [0.5.22](https://github.com/wippyai/framework/compare/llm-v0.5.21...llm-v0.5.22) (2026-11-19)


### Features

* **llm:** keep the prompt cache when tools are added mid-conversation ([#283](https://github.com/wippyai/framework/issues/283)) ([a9708ca](https://github.com/wippyai/framework/commit/a9708ca789a5a7458a4c08a2e7d7af7767b49e89))


### Bug Fixes

* **llm:** preserve large Responses SSE terminal events ([#282](https://github.com/wippyai/framework/issues/282)) ([f4be4a9](https://github.com/wippyai/framework/commit/f4be4a9d74a85af79d4b70872b95057ec39b4487))

## [0.5.21](https://github.com/wippyai/framework/compare/llm-v0.5.20...llm-v0.5.21) (2026-11-17)


### Bug Fixes

* **llm:** carry registry model card metadata ([#265](https://github.com/wippyai/framework/issues/265)) ([a8a4527](https://github.com/wippyai/framework/commit/a8a45276347ffeec4ae071b19463ed77545c9264))
* **llm:** keep malformed streamed tool arguments from Claude and Bedrock ([#269](https://github.com/wippyai/framework/issues/269)) ([9853ecc](https://github.com/wippyai/framework/commit/9853ecc1311fb8a736bd81df26829f907d7a986e))
* **llm:** redact request credentials from provider diagnostics ([#271](https://github.com/wippyai/framework/issues/271)) ([5066213](https://github.com/wippyai/framework/commit/506621327999b56a8736daa72fd2d84e8fe53141))
* **llm:** send tools declared without a description ([#270](https://github.com/wippyai/framework/issues/270)) ([1073dca](https://github.com/wippyai/framework/commit/1073dca3aa4ddf0cae222cb05e32c20b7d2105b7))

## [0.5.20](https://github.com/wippyai/framework/compare/llm-v0.5.19...llm-v0.5.20) (2026-11-14)


### Features

* **llm:** prepare generation requests for each model candidate ([#264](https://github.com/wippyai/framework/issues/264)) ([16551d8](https://github.com/wippyai/framework/commit/16551d8461215641b7f474cd3b3314a29d4e9179))

## [0.5.19](https://github.com/wippyai/framework/compare/llm-v0.5.18...llm-v0.5.19) (2026-11-11)


### Bug Fixes

* **llm:** map openai_compat structured output messages like generate ([#258](https://github.com/wippyai/framework/issues/258)) ([f238308](https://github.com/wippyai/framework/commit/f2383082ea76fdcd36339f459c4c04ddc6601eca))

## [0.5.18](https://github.com/wippyai/framework/compare/llm-v0.5.17...llm-v0.5.18) (2026-11-10)


### Bug Fixes

* **llm:** carry usage and finish_reason on structured output failures ([#256](https://github.com/wippyai/framework/issues/256)) ([91957e2](https://github.com/wippyai/framework/commit/91957e2e75d5f260df550a36c16c7118809f27fb))

## [0.5.17](https://github.com/wippyai/framework/compare/llm-v0.5.16...llm-v0.5.17) (2026-11-10)


### Bug Fixes

* **llm:** send Gemini structured output as JSON Schema ([#254](https://github.com/wippyai/framework/issues/254)) ([74138a2](https://github.com/wippyai/framework/commit/74138a2246bebc6b1a2c97a2c1f69ecc57041ed0))

## [0.5.16](https://github.com/wippyai/framework/compare/llm-v0.5.15...llm-v0.5.16) (2026-11-09)


### Bug Fixes

* **llm:** preserve resolver candidates and reject incomplete streams ([#252](https://github.com/wippyai/framework/issues/252)) ([5f9cb5e](https://github.com/wippyai/framework/commit/5f9cb5e89e057b07857382b7ae39e77e43ea17f7))
* preserve empty tool arguments during discovery and replay ([#251](https://github.com/wippyai/framework/issues/251)) ([18dc3ab](https://github.com/wippyai/framework/commit/18dc3abab9a87793c7844547f4e8c650d3591132))

## [0.5.15](https://github.com/wippyai/framework/compare/llm-v0.5.14...llm-v0.5.15) (2026-11-09)


### Features

* **llm,agent,usage:** add cache_ttl and track cache writes by lifetime ([#243](https://github.com/wippyai/framework/issues/243)) ([06d9f5f](https://github.com/wippyai/framework/commit/06d9f5f1e99a20a03c31e1eda7139cb7cd0f18e7))

## [0.5.14](https://github.com/wippyai/framework/compare/llm-v0.5.13...llm-v0.5.14) (2026-11-04)


### Bug Fixes

* **llm:** honour the configured request timeout on generate ([#240](https://github.com/wippyai/framework/issues/240)) ([14977b7](https://github.com/wippyai/framework/commit/14977b7db5dbd87488d8ac8f3a7886339efc3a3f))

## [0.5.13](https://github.com/wippyai/framework/compare/llm-v0.5.12...llm-v0.5.13) (2026-11-04)


### Features

* **agent:** keep the request prefix stable across steps ([#237](https://github.com/wippyai/framework/issues/237)) ([7d3eae8](https://github.com/wippyai/framework/commit/7d3eae8838a86e7e432c2a203ee1681afd8dfc69))
* **llm:** route options.request wire passthrough ([#233](https://github.com/wippyai/framework/issues/233)) ([e2ced01](https://github.com/wippyai/framework/commit/e2ced01f60685b91e0fac19d6c52d24c57273456))


### Bug Fixes

* **llm,agent:** make thinking replay and request shaping safe ([#239](https://github.com/wippyai/framework/issues/239)) ([89b479d](https://github.com/wippyai/framework/commit/89b479d1975ca9434965dddb5644e80e1002cb24))
* **llm:** let the API drop thinking blocks bound to another conversation ([#235](https://github.com/wippyai/framework/issues/235)) ([cbc20be](https://github.com/wippyai/framework/commit/cbc20bed93d1256559d294cbc364ee98e5fb6c56))

## [0.5.12](https://github.com/wippyai/framework/compare/llm-v0.5.11...llm-v0.5.12) (2026-10-26)


### Bug Fixes

* **llm:** isolate Google OAuth tokens by credential profile ([c22fe13](https://github.com/wippyai/framework/commit/c22fe1359bfafbb6a21a221881a259afe1f51f2e))
* **llm:** isolate Google OAuth tokens by credential profile ([fa928d2](https://github.com/wippyai/framework/commit/fa928d2553df95c04a49f323d5e5ec2e860024ab))

## [0.5.11](https://github.com/wippyai/framework/compare/llm-v0.5.10...llm-v0.5.11) (2026-10-22)


### Bug Fixes

* admit model prompts before provider dispatch ([#203](https://github.com/wippyai/framework/issues/203)) ([2ad866a](https://github.com/wippyai/framework/commit/2ad866a665248947d82b9e1f3eee341ad58c8bf3))

## [0.5.10](https://github.com/wippyai/framework/compare/llm-v0.5.9...llm-v0.5.10) (2026-10-22)


### Bug Fixes

* **llm:** preserve native errors and message text ([#207](https://github.com/wippyai/framework/issues/207)) ([ae16e07](https://github.com/wippyai/framework/commit/ae16e076ac9c4e2eac91a755600014b5f529b661))
* **llm:** retain model lookup error details ([#213](https://github.com/wippyai/framework/issues/213)) ([07125c1](https://github.com/wippyai/framework/commit/07125c1c012a328695389e10ff7bb67b370f509b))

## [0.5.9](https://github.com/wippyai/framework/compare/llm-v0.5.8...llm-v0.5.9) (2026-10-21)


### Bug Fixes

* classify payment and quota errors without stopping fallback ([#197](https://github.com/wippyai/framework/issues/197)) ([0faadc6](https://github.com/wippyai/framework/commit/0faadc666afe477de8c412af322ef1147bd8b0cd))
* preserve malformed tool argument diagnostics ([#196](https://github.com/wippyai/framework/issues/196)) ([5e10c11](https://github.com/wippyai/framework/commit/5e10c11575abc17d23840f0af73f4c6f5445db3e))
* propagate usage context through agent and llm ([#199](https://github.com/wippyai/framework/issues/199)) ([bcee7a5](https://github.com/wippyai/framework/commit/bcee7a5afd57a94dd58656d9a5ed96282c94f21f))

## [0.5.8](https://github.com/wippyai/framework/compare/llm-v0.5.7...llm-v0.5.8) (2026-10-19)


### Features

* **agent:** cancel in-flight model and tool calls ([c89e9e3](https://github.com/wippyai/framework/commit/c89e9e33719cec85707c62f04977d08e13e0ca49))
* **llm:** cancel in-flight generation through a caller channel ([a6029e0](https://github.com/wippyai/framework/commit/a6029e046532a98df15d7a0da52ec5a70e8fa567))
* **llm:** fail over provider routes and ranked model classes ([b520d29](https://github.com/wippyai/framework/commit/b520d297323648637389a14ecffd9effd53efa4b))
* **llm:** fall back through requested model classes by priority ([1f3760a](https://github.com/wippyai/framework/commit/1f3760a5b4cbd28b6297936bc46ae2c79c449746))


### Bug Fixes

* **llm:** cap every provider request by remaining call budget ([d93d588](https://github.com/wippyai/framework/commit/d93d58888eea05bdebbb2c19db3c2f518da48832))
* **llm:** give the first usable class route its initial call budget ([ee9c23d](https://github.com/wippyai/framework/commit/ee9c23da16476407f5db826608cde85de3811c2f))
* preserve completed calls and avoid dispatch after cancellation ([d348802](https://github.com/wippyai/framework/commit/d348802fe34d7e96b725286bfad0ea2de9fc30ca))

## [0.5.7](https://github.com/wippyai/framework/compare/llm-v0.5.6...llm-v0.5.7) (2026-10-14)


### Features

* **llm:** support OpenAI Decisions evaluation ([#166](https://github.com/wippyai/framework/issues/166)) ([a7baba6](https://github.com/wippyai/framework/commit/a7baba6b5f7e718aec42c1a66783791868d477c6))


### Bug Fixes

* harden Lua actor, relay, tool-round and runner behavior ([#165](https://github.com/wippyai/framework/issues/165)) ([d4607bb](https://github.com/wippyai/framework/commit/d4607bb274e09a1d0cc6bef533f45546846fb79b))
* **llm:** preserve positional messages through prompt mapping ([#177](https://github.com/wippyai/framework/issues/177)) ([199516b](https://github.com/wippyai/framework/commit/199516b9fe963541c1cad46ae5db728b948a7b0b))

## [0.5.6](https://github.com/wippyai/framework/compare/llm-v0.5.5...llm-v0.5.6) (2026-10-09)


### Bug Fixes

* **llm:** stream Bedrock ConverseStream events as they arrive ([#167](https://github.com/wippyai/framework/issues/167)) ([d623e6e](https://github.com/wippyai/framework/commit/d623e6eb7e68e9f4f4c90dc7a338270983963944))

## [0.5.5] (2026-10-07)

### Features

* Render validated Attention context as bounded, untrusted model input. Support kind/version dispatch and authorized visual attachments.
* Render bounded context without adding technical data to visible conversation text.

### Bug fixes

* Pass only the first search result to the context renderer test assertion, preserving compatibility with the current runtime's type checker.

## [0.5.4](https://github.com/wippyai/framework/compare/llm-v0.5.3...llm-v0.5.4) (2026-10-02)


### Bug Fixes

* preserve tool identity and canonical model feedback ([#158](https://github.com/wippyai/framework/issues/158)) ([0eaf9ab](https://github.com/wippyai/framework/commit/0eaf9ab516aa6436c3c2f3042793cbd8f7876b4b))

## [0.5.3](https://github.com/wippyai/framework/compare/llm-v0.5.2...llm-v0.5.3) (2026-10-01)


### Features

* **llm:** declare route facts on model providers ([#148](https://github.com/wippyai/framework/issues/148)) ([391e892](https://github.com/wippyai/framework/commit/391e892eb660570427eaed053f0b22960f0ff23f))


### Bug Fixes

* **llm:** keep caller options unchanged in public API calls ([#149](https://github.com/wippyai/framework/issues/149)) ([6bde772](https://github.com/wippyai/framework/commit/6bde772c62b0ae9ae61ceba9d06ed6752d07a7dd))
* prepare framework checks for runtime v0.3.44a ([c81aaa6](https://github.com/wippyai/framework/commit/c81aaa61985e699909f9793de598a1e409f425f3))

## [0.5.2](https://github.com/wippyai/framework/compare/llm-v0.5.1...llm-v0.5.2) (2026-09-26)


### Bug Fixes

* **llm:** preserve rolling history cache boundaries across providers ([#143](https://github.com/wippyai/framework/issues/143)) ([945264c](https://github.com/wippyai/framework/commit/945264c22c19101651c357352f61ae1381a6bf5f))

## [0.5.1](https://github.com/wippyai/framework/compare/llm-v0.5.0...llm-v0.5.1) (2026-09-25)


### Features

* **llm:** model profile for Claude models that cannot be forced ([#137](https://github.com/wippyai/framework/issues/137)) ([8d8df71](https://github.com/wippyai/framework/commit/8d8df7130926267eacd8c0dc9782cafd501c4961))
* **llm:** normalized context_tokens and public resolve_model ([#136](https://github.com/wippyai/framework/issues/136)) ([784e730](https://github.com/wippyai/framework/commit/784e73087037a9881b0157f355fa85e80e06250f))
