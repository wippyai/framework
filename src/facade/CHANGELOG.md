# Changelog

## [0.6.64](https://github.com/wippyai/framework/compare/facade-v0.6.63...facade-v0.6.64) (2026-12-25)


### Bug Fixes

* **facade:** omit login_redirect_param when already at workspace root ([#396](https://github.com/wippyai/framework/issues/396)) ([47bec8d](https://github.com/wippyai/framework/commit/47bec8d977c71dba4d587ea9a07975f7ccec652a))

## [0.6.63](https://github.com/wippyai/framework/compare/facade-v0.6.62...facade-v0.6.63) (2026-12-23)


### Bug Fixes

* **facade:** target Web Host 1.0.78 ([#373](https://github.com/wippyai/framework/issues/373)) ([37ae276](https://github.com/wippyai/framework/commit/37ae276eda2cabfb2dcd0a0672f99a44df9ecfba))

## [0.6.62](https://github.com/wippyai/framework/compare/facade-v0.6.61...facade-v0.6.62) (2026-12-19)


### Bug Fixes

* **facade:** the load fetches end with the page and a page left while loading logs no error ([#349](https://github.com/wippyai/framework/issues/349)) ([0cde7db](https://github.com/wippyai/framework/commit/0cde7db0a476c4254bb772e85552013469b7d085))

## [0.6.61](https://github.com/wippyai/framework/compare/facade-v0.6.60...facade-v0.6.61) (2026-12-15)


### Bug Fixes

* **facade:** target Web Host 1.0.76 ([#345](https://github.com/wippyai/framework/issues/345)) ([f66420e](https://github.com/wippyai/framework/commit/f66420e6a6cf2609539662c70bd0264a6874c6ab))

## [0.6.60](https://github.com/wippyai/framework/compare/facade-v0.6.59...facade-v0.6.60) (2026-12-11)


### Bug Fixes

* **facade:** send the wippy-context-2.3 schema URL ([#337](https://github.com/wippyai/framework/issues/337)) ([b3cf965](https://github.com/wippyai/framework/commit/b3cf965e5d076b0be33f1cc9b2a1475235c2e995))

## [0.6.59](https://github.com/wippyai/framework/compare/facade-v0.6.53...facade-v0.6.59) (2026-12-10)


### Miscellaneous Chores

* **facade:** no module change from 0.6.58. This release moves the release manifest from 0.6.53, because 0.6.54 to 0.6.58 were published by hand ([#333](https://github.com/wippyai/framework/issues/333)) ([6af4f89](https://github.com/wippyai/framework/commit/6af4f8989b785f7dae4fe70ef8a8772bcf57e2d4))

## [0.6.58](https://github.com/wippyai/framework/compare/facade-v0.6.57...facade-v0.6.58) (2026-12-10)

- Target Web Host 1.0.75. The chat shows provider thinking in order with the tool rows, and tool rows and thinking boxes load their content with the reader's own check. Both turn on only with a Session that declares them; with an older Session the chat looks as before. Web Host 1.0.75 also adds relay error codes for a rejected `ws.sendWithResponse()` and fixes the chat scroll position on resize.
- When the Web Host `import-map.json` cannot be loaded, the facade now shows the error page "Failed to load import map" with the URL and the cause, and stops. Before, it logged a warning, and the Host bundle then failed with a bare-specifier error (#327).
- The vendored `loading.js`, `import-map-bootstrap.js` and their source maps are unchanged from Web Host 1.0.74.

## [0.6.57](https://github.com/wippyai/framework/compare/facade-v0.6.56...facade-v0.6.57) (2026-12-01)

- Target Web Host 1.0.74. Tool calls and decided tool approvals show as collapsed status rows. They open to details only with Session 0.8.0 or later; with an older Session they look as before. Thinking shows as plain text, and the Session form text areas use the dark input background.
- The vendored `import-map-bootstrap.js` and its source map are refreshed from the Web Host 1.0.74 build: an isolated (opaque-origin) page no longer tries to read its frame element, so WebKit logs no error for it.
- The vendored `loading.js` and its source map are unchanged from Web Host 1.0.73.

## [0.6.56](https://github.com/wippyai/framework/compare/facade-v0.6.55...facade-v0.6.56) (2026-11-30)

- Target Web Host 1.0.73. Web Host 1.0.73 no longer passes the session's tool approval data in the answer to a page's own WebSocket command, or to a Host-realm component's `ws.sendWithResponse`.
- The vendored `loading.js`, `import-map-bootstrap.js` and their source maps are unchanged from Web Host 1.0.72.

## [0.6.55](https://github.com/wippyai/framework/compare/facade-v0.6.53...facade-v0.6.55) (2026-11-24)

- Target Web Host 1.0.72.
- New optional `tool_approval` requirement (JSON object). The facade sends it to the Web Host as `toolApproval` (`display`, `isolateAgentContent`); Web Host 1.0.71 and older ignore it.
- Both shells pass `tanstack` to the Web Host.
- The README says that `variables.css` is sent with `Cache-Control: no-store`.
- The vendored `loading.js`, `import-map-bootstrap.js` and their source maps are unchanged from Web Host 1.0.71.

## [0.6.53](https://github.com/wippyai/framework/compare/facade-v0.6.51...facade-v0.6.53) (2026-11-17)


### Miscellaneous Chores

* **facade:** target Web Host 1.0.69 ([#260](https://github.com/wippyai/framework/issues/260)) ([17ca470](https://github.com/wippyai/framework/commit/17ca470ad888ceeec1ecdeb8f0f904d07f4cac75))
* **facade:** target Web Host 1.0.70 ([#277](https://github.com/wippyai/framework/issues/277)) ([6f31338](https://github.com/wippyai/framework/commit/6f3133894b73ac933649d6572abfba9eb2d9830d))

## [0.6.52](https://github.com/wippyai/framework/compare/facade-v0.6.51...facade-v0.6.52) (2026-11-12)

- Target Web Host 1.0.69. The vendored `loading.js`, `import-map-bootstrap.js` and their source maps are unchanged from Web Host 1.0.68.

## [0.6.51](https://github.com/wippyai/framework/compare/facade-v0.6.49...facade-v0.6.51) (2026-11-09)


### Bug Fixes

* **views,facade:** load fragment pages from the resolved Web Host URL ([#248](https://github.com/wippyai/framework/issues/248)) ([23f742d](https://github.com/wippyai/framework/commit/23f742d2c53099fbb86734dbb540236a82b1e53f))


### Documentation

* **facade:** describe 0.6.51 and release it as 0.6.51 ([#250](https://github.com/wippyai/framework/issues/250)) ([7598a42](https://github.com/wippyai/framework/commit/7598a42150e69136c6df4771d9fcf4ea458fbe86))

## [0.6.50](https://github.com/wippyai/framework/compare/facade-v0.6.49...facade-v0.6.50) (2026-11-08)

- Target Web Host 1.0.68. The vendored `loading.js`, `import-map-bootstrap.js` and their source maps are unchanged from Web Host 1.0.67.

## [0.6.49](https://github.com/wippyai/framework/compare/facade-v0.6.48...facade-v0.6.49) (2026-10-26)


### Bug Fixes

* **facade:** report theme configuration fallback failures ([2fa105d](https://github.com/wippyai/framework/commit/2fa105d261b93612b2f5550367fdb01d1763bb51))
* **facade:** report theme configuration fallback failures ([d6635c7](https://github.com/wippyai/framework/commit/d6635c7759be3e6ebdb45e4a1635188f48b21e4c))

## [0.6.48](https://github.com/wippyai/framework/compare/facade-v0.6.46...facade-v0.6.48) (2026-10-26)


### Bug Fixes

* **facade:** show the app title while the shell loads ([#217](https://github.com/wippyai/framework/issues/217)) ([9f5cdec](https://github.com/wippyai/framework/commit/9f5cdecbaae1ed9deb8b1365e5c1eaa7b6fb9323))

## [0.6.47](https://github.com/wippyai/framework/compare/facade-v0.6.46...facade-v0.6.47) (2026-10-22)

- Target Web Host 1.0.67. The vendored `loading.js`, `import-map-bootstrap.js` and their source maps are unchanged from Web Host 1.0.66.

## [0.6.46](https://github.com/wippyai/framework/compare/facade-v0.6.45...facade-v0.6.46) (2026-10-20)

- Grant the config and CSS variable handlers only the resolver contract permissions they use.
- Do not cache CSS variables because resolver output can vary by request.
- Test the resolver permissions in each handler's combined security scope.
- Target Web Host 1.0.66.
- Vendor `loading.js` and the source maps of both vendored scripts from Web Host 1.0.66. `make sync` now also copies the `.map` files, so each map matches its script.

## [0.6.45](https://github.com/wippyai/framework/compare/facade-v0.6.44...facade-v0.6.45) (2026-10-19)

- Compose module settings through generic configuration contributors, so a module can supply Facade requirement values without a Facade dependency on that module.
- Compose installed CDN source choices through Facade.
- Remove the unused SQL module and keep the test runner compatible.
- Target Web Host 1.0.64.

## [0.6.44](https://github.com/wippyai/framework/compare/facade-v0.6.43...facade-v0.6.44) (2026-10-12)

- Forward frontend providers and import maps through Facade with the `iconify` and `import_map` requirements, which need Web Host 1.0.63 or newer.
- Target Web Host 1.0.63.

## [0.6.43](https://github.com/wippyai/framework/compare/facade-v0.6.42...facade-v0.6.43) (2026-10-09)

- Target Web Host 1.0.62 and forward model selection, session selector visibility, and sanitizer tags as shared top-level policy. Existing requirement names stay unchanged.
- Preserve older and private hosts with automatic legacy policy mirroring; add `host_policy_mode` for explicit legacy or shared policy.
- Use schema 2.0 for legacy policy and schema 2.1 for shared policy in both shells, with a schema 2.0 fallback for older backends.
- Preserve Attention configuration and the existing transport and theming scopes.


### Bug Fixes

* **facade:** expose shared chat policy for Host 1.0.62 ([#168](https://github.com/wippyai/framework/issues/168)) ([6aa84fe](https://github.com/wippyai/framework/commit/6aa84fe9057b859e430910922c413dad98f91978))

## [0.6.42](https://github.com/wippyai/framework/compare/facade-v0.6.41...facade-v0.6.42) (2026-10-09)


### Features

* add opt-in Attention context and browser tools ([3cdba7e](https://github.com/wippyai/framework/commit/3cdba7e62e141f96d1b9bb32dafc19a5a7cb0891))


### Bug Fixes

* shipped modules do not depend on wippy/test ([#161](https://github.com/wippyai/framework/issues/161)) ([1ec020b](https://github.com/wippyai/framework/commit/1ec020bea001b4413d1b517454e313aa86e0890a))

## [0.6.41](https://github.com/wippyai/framework/compare/facade-v0.6.40...facade-v0.6.41) (2026-10-01)


### Bug Fixes

* update facade Web Host URL to 1.0.59 ([#146](https://github.com/wippyai/framework/issues/146)) ([126ef1e](https://github.com/wippyai/framework/commit/126ef1e812b287a80456bb28460d4e8d807df2b2))
