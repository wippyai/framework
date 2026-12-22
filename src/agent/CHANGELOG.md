# Changelog

## [0.5.25](https://github.com/wippyai/framework/compare/agent-v0.5.24...agent-v0.5.25) (2026-12-22)


### Features

* **agent:** an approval declaration carries a title and a note per action and a function for names ([b9134a1](https://github.com/wippyai/framework/commit/b9134a18d5fd67bbdee17ed236110c15ee92f4ad))

## [0.5.24](https://github.com/wippyai/framework/compare/agent-v0.5.23...agent-v0.5.24) (2026-12-21)


### Features

* **agent:** refuse a tool that asks for approval where nobody can be asked ([#371](https://github.com/wippyai/framework/issues/371)) ([aa19039](https://github.com/wippyai/framework/commit/aa19039fbef6e09201740acc59e00d192dda248d))

## [0.5.23](https://github.com/wippyai/framework/compare/agent-v0.5.22...agent-v0.5.23) (2026-12-20)


### Features

* **agent:** one reader for tool approval declarations with card sentence, note and when ([#369](https://github.com/wippyai/framework/issues/369)) ([3c1d3da](https://github.com/wippyai/framework/commit/3c1d3dab46f1ac1a03de73ffb99dab7ed131bac8))

## [0.5.22](https://github.com/wippyai/framework/compare/agent-v0.5.21...agent-v0.5.22) (2026-12-19)


### Features

* **agent:** expose the raw agent spec lookup and the loaded agent's traits ([#359](https://github.com/wippyai/framework/issues/359)) ([42121ee](https://github.com/wippyai/framework/commit/42121eeae7152b38a6beba17024d28a3d504189c))

## [0.5.21](https://github.com/wippyai/framework/compare/agent-v0.5.20...agent-v0.5.21) (2026-12-19)


### Bug Fixes

* **agent:** hand the model override to the agent resolver ([#351](https://github.com/wippyai/framework/issues/351)) ([2b79c1e](https://github.com/wippyai/framework/commit/2b79c1e08eacf2328998519843f068098a160ee4))
* **agent:** keep the typed resolver error behind the agent load failure ([#350](https://github.com/wippyai/framework/issues/350)) ([ba66dcd](https://github.com/wippyai/framework/commit/ba66dcd78b224d40218ac546bc71f5cf3c738bd7))

## [0.5.20](https://github.com/wippyai/framework/compare/agent-v0.5.19...agent-v0.5.20) (2026-12-11)


### Bug Fixes

* **llm:** configure system placement and reasoning replay per route ([#339](https://github.com/wippyai/framework/issues/339)) ([f509c2e](https://github.com/wippyai/framework/commit/f509c2eed476631df98bfc1cd168a3129353da5a))

## [0.5.19](https://github.com/wippyai/framework/compare/agent-v0.5.18...agent-v0.5.19) (2026-12-10)


### Bug Fixes

* **agent:** require wippy/llm 0.5.31 ([#331](https://github.com/wippyai/framework/issues/331)) ([cb48c5f](https://github.com/wippyai/framework/commit/cb48c5f4db7665c38e88f03b2018b315beffbca9))

## [0.5.18](https://github.com/wippyai/framework/compare/agent-v0.5.17...agent-v0.5.18) (2026-12-10)


### Features

* **llm,agent:** thinking display option and normalized thinking kinds ([#326](https://github.com/wippyai/framework/issues/326)) ([db521a0](https://github.com/wippyai/framework/commit/db521a063286b7a59f507f21a61c7b1601d1fd8f))
* Carry `thinking_display` from registry entries through discovery, compilation, and the runner, with an `agent_options` override. The option needs `wippy/llm` 0.5.31 or later; older llm versions ignore it.


### Bug Fixes

* **agent:** use fallback text for missing or invalid UI action reasons ([#325](https://github.com/wippyai/framework/issues/325)) ([96df1d7](https://github.com/wippyai/framework/commit/96df1d71f810fb3ea7368a7dc9b09dd0979d734b))

## [0.5.17](https://github.com/wippyai/framework/compare/agent-v0.5.16...agent-v0.5.17) (2026-12-07)


### Bug Fixes

* **agent:** Mark private Attention confirm, select and visual capture tools with `approval: tool_asks_user` so their own UI asks the user without a chat approval card. With tool approval active, this requires Session 0.8.0 or later; Session 0.7.x shows a card. ([#322](https://github.com/wippyai/framework/issues/322)) ([7679e21](https://github.com/wippyai/framework/commit/7679e213a00273411638a07e619dd32c2c990388))
* **agent:** An Attention read or UI action that the Session ends as unavailable (for example after the browser disconnects or the app turns Attention off) now returns the tool error `UI action unavailable: <reason>` instead of a result. ([#322](https://github.com/wippyai/framework/issues/322)) ([7679e21](https://github.com/wippyai/framework/commit/7679e213a00273411638a07e619dd32c2c990388))

## [0.5.16](https://github.com/wippyai/framework/compare/agent-v0.5.15...agent-v0.5.16) (2026-11-26)


### Features

* **llm:** Bedrock guardrails on the end user's marked message ([#312](https://github.com/wippyai/framework/issues/312)) ([be59559](https://github.com/wippyai/framework/commit/be5955996f1ffb41f244e4937487b51dc14cf3c8))


### Bug Fixes

* **agent:** require the LLM release that supports step guardrails ([#314](https://github.com/wippyai/framework/issues/314)) ([b9a24e8](https://github.com/wippyai/framework/commit/b9a24e8983b0a2d618e3f7397ff46a719c6e9e07))

## [0.5.15](https://github.com/wippyai/framework/compare/agent-v0.5.14...agent-v0.5.15) (2026-11-22)


### Features

* **agent:** let the tool caller take precomputed results ([#279](https://github.com/wippyai/framework/issues/279)) ([86f13d5](https://github.com/wippyai/framework/commit/86f13d579da814f5b59bb1ab5c3079605ce662b3))


### Bug Fixes

* **agent:** keep every array item and key in canonical JSON ([#280](https://github.com/wippyai/framework/issues/280)) ([acfb0d1](https://github.com/wippyai/framework/commit/acfb0d1d2db8359cec3225a0e0ab11118ace1b01))

## [0.5.14](https://github.com/wippyai/framework/compare/agent-v0.5.13...agent-v0.5.14) (2026-11-20)


### Features

* **agent:** render traits loaded mid-conversation where they were loaded ([#284](https://github.com/wippyai/framework/issues/284)) ([86b2a0e](https://github.com/wippyai/framework/commit/86b2a0edc75f14daadaf2ae0dd28450ca4af8f31))

## [0.5.13](https://github.com/wippyai/framework/compare/agent-v0.5.12...agent-v0.5.13) (2026-11-09)


### Bug Fixes

* preserve empty tool arguments during discovery and replay ([#251](https://github.com/wippyai/framework/issues/251)) ([18dc3ab](https://github.com/wippyai/framework/commit/18dc3abab9a87793c7844547f4e8c650d3591132))

## [0.5.12](https://github.com/wippyai/framework/compare/agent-v0.5.11...agent-v0.5.12) (2026-11-09)


### Features

* **agent:** agent_options.thinking_effort overrides the spec effort (trait-settable) ([#247](https://github.com/wippyai/framework/issues/247)) ([bd79c71](https://github.com/wippyai/framework/commit/bd79c71ed6a36bbe71a15ec8684bbf9c297cfbfa))
* **llm,agent,usage:** add cache_ttl and track cache writes by lifetime ([#243](https://github.com/wippyai/framework/issues/243)) ([06d9f5f](https://github.com/wippyai/framework/commit/06d9f5f1e99a20a03c31e1eda7139cb7cd0f18e7))

## [0.5.11](https://github.com/wippyai/framework/compare/agent-v0.5.10...agent-v0.5.11) (2026-11-04)


### Features

* **agent:** let behaviors configure the default checkpoint summarizer ([#241](https://github.com/wippyai/framework/issues/241)) ([4de3f74](https://github.com/wippyai/framework/commit/4de3f749d3c5b6ae25c6560b3326d9952fbff1a3))

## [0.5.10](https://github.com/wippyai/framework/compare/agent-v0.5.9...agent-v0.5.10) (2026-11-04)


### Features

* **agent:** keep the request prefix stable across steps ([#237](https://github.com/wippyai/framework/issues/237)) ([7d3eae8](https://github.com/wippyai/framework/commit/7d3eae8838a86e7e432c2a203ee1681afd8dfc69))
* **agent:** report each tool result as its call finishes ([#238](https://github.com/wippyai/framework/issues/238)) ([0abb934](https://github.com/wippyai/framework/commit/0abb934ce8967f7e067170bdc07372aee342ad21))


### Bug Fixes

* **llm,agent:** make thinking replay and request shaping safe ([#239](https://github.com/wippyai/framework/issues/239)) ([89b479d](https://github.com/wippyai/framework/commit/89b479d1975ca9434965dddb5644e80e1002cb24))

## [0.5.9](https://github.com/wippyai/framework/compare/agent-v0.5.8...agent-v0.5.9) (2026-10-22)


### Bug Fixes

* admit model prompts before provider dispatch ([#203](https://github.com/wippyai/framework/issues/203)) ([2ad866a](https://github.com/wippyai/framework/commit/2ad866a665248947d82b9e1f3eee341ad58c8bf3))

## [0.5.8](https://github.com/wippyai/framework/compare/agent-v0.5.7...agent-v0.5.8) (2026-10-22)


### Bug Fixes

* **agent:** declare a plain object root for attention_find_semantic ([#211](https://github.com/wippyai/framework/issues/211)) ([caaec9f](https://github.com/wippyai/framework/commit/caaec9fa979d9e1bb2df96f7291bec1f949e4b79))

## [0.5.7](https://github.com/wippyai/framework/compare/agent-v0.5.6...agent-v0.5.7) (2026-10-22)


### Features

* **agent:** add after_persist lifecycle phase, persisted event refs and recall diagnostics ([fa607e6](https://github.com/wippyai/framework/commit/fa607e6de45a95253ef0f57c6700002b48c2a266))


### Bug Fixes

* **agent:** keep authority test database in memory ([a60a800](https://github.com/wippyai/framework/commit/a60a80034d27aa267b489b966ecf60dc87794a8d))

## [0.5.6](https://github.com/wippyai/framework/compare/agent-v0.5.5...agent-v0.5.6) (2026-10-21)


### Bug Fixes

* preserve malformed tool argument diagnostics ([#196](https://github.com/wippyai/framework/issues/196)) ([5e10c11](https://github.com/wippyai/framework/commit/5e10c11575abc17d23840f0af73f4c6f5445db3e))
* propagate usage context through agent and llm ([#199](https://github.com/wippyai/framework/issues/199)) ([bcee7a5](https://github.com/wippyai/framework/commit/bcee7a5afd57a94dd58656d9a5ed96282c94f21f))

## [0.5.5](https://github.com/wippyai/framework/compare/agent-v0.5.4...agent-v0.5.5) (2026-10-19)


### Features

* **agent:** cancel in-flight model and tool calls ([c89e9e3](https://github.com/wippyai/framework/commit/c89e9e33719cec85707c62f04977d08e13e0ca49))
* **agent:** cancel in-flight model and tool calls through the host channel ([f6b2d9f](https://github.com/wippyai/framework/commit/f6b2d9f3734fafe20887bdfd3c52ff6a534d8a7d))
* **llm:** fail over provider routes and ranked model classes ([b520d29](https://github.com/wippyai/framework/commit/b520d297323648637389a14ecffd9effd53efa4b))


### Bug Fixes

* **agent:** identify recalled memory as background context ([5505567](https://github.com/wippyai/framework/commit/55055671683ae3c401066a0c890241366f141a6d))
* **agent:** label memory recall as background context ([61c596a](https://github.com/wippyai/framework/commit/61c596a0e4aa2475117f64b23f9b729d2a19621a))
* preserve completed calls and avoid dispatch after cancellation ([d348802](https://github.com/wippyai/framework/commit/d348802fe34d7e96b725286bfad0ea2de9fc30ca))

## [0.5.4](https://github.com/wippyai/framework/compare/agent-v0.5.3...agent-v0.5.4) (2026-10-14)


### Bug Fixes

* Permission refresh is opt-in: bind the execution identity resolver and set refresh_perms to true. Parallel tools share one refresh per batch; sequential tools refresh at each call boundary. Stop is checked again after prompt construction and before provider generation.
* **agent:** opt in to authority refresh at tool boundaries ([#173](https://github.com/wippyai/framework/issues/173)) ([3b92e76](https://github.com/wippyai/framework/commit/3b92e76d8f8d51343d3a1b5d94483ddf5d8285c9))
* harden Lua actor, relay, tool-round and runner behavior ([#165](https://github.com/wippyai/framework/issues/165)) ([d4607bb](https://github.com/wippyai/framework/commit/d4607bb274e09a1d0cc6bef533f45546846fb79b))

## [0.5.3] (2026-10-07)

### Features

* Add opt-in Attention traits and separate tools for semantic search, scoped CSS search, pointer, focus, selection and browser actions.
* Scope browser authority to each permitted tool call. Bound read results and remove expired or superseded observations through existing stale metadata.
* Support highlight, confirmation and approved capture. Capture prepares a removable draft for a later explicit Send.

### Dependencies

* Require LLM 0.5.5 for the validated Attention context renderer. Agents without Attention traits retain ordinary tool execution.

## [0.5.2](https://github.com/wippyai/framework/compare/agent-v0.5.1...agent-v0.5.2) (2026-10-02)


### Features

* **agent:** unify behavior lifecycle transitions ([#144](https://github.com/wippyai/framework/issues/144)) ([e9365b9](https://github.com/wippyai/framework/commit/e9365b9809e74ee582a58c73326b7909ce4ca2c7))


### Bug Fixes

* **agent:** normalize explicit tool failure results ([#157](https://github.com/wippyai/framework/issues/157)) ([15acebe](https://github.com/wippyai/framework/commit/15acebef9ae4d245823257eb3d2831dc7a630770))
* preserve tool identity and canonical model feedback ([#158](https://github.com/wippyai/framework/issues/158)) ([0eaf9ab](https://github.com/wippyai/framework/commit/0eaf9ab516aa6436c3c2f3042793cbd8f7876b4b))

## [0.5.1](https://github.com/wippyai/framework/compare/agent-v0.5.0...agent-v0.5.1) (2026-09-25)


### Features

* **agent:** cache breakpoint on the conversation tail ([#138](https://github.com/wippyai/framework/issues/138)) ([76c561f](https://github.com/wippyai/framework/commit/76c561f590a28cb0529c5004f35e7fde6cb45c31))
* **llm:** model profile for Claude models that cannot be forced ([#137](https://github.com/wippyai/framework/issues/137)) ([8d8df71](https://github.com/wippyai/framework/commit/8d8df7130926267eacd8c0dc9782cafd501c4961))
