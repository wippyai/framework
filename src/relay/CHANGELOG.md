# Changelog

## [0.3.24](https://github.com/wippyai/framework/compare/relay-v0.3.23...relay-v0.3.24) (2026-12-30)


### Bug Fixes

* **relay:** retry transient raft errors during central singleton claim ([#394](https://github.com/wippyai/framework/issues/394)) ([b2d785f](https://github.com/wippyai/framework/commit/b2d785f54ec9587f1284243bd121903bb50406af))
* **relay:** take over the central hub when the owner's node is gone ([#400](https://github.com/wippyai/framework/issues/400)) ([1747466](https://github.com/wippyai/framework/commit/174746670cb6badf93c87643fcdf21355526b224))

## [0.3.23](https://github.com/wippyai/framework/compare/relay-v0.3.22...relay-v0.3.23) (2026-12-24)


### Bug Fixes

* **relay:** add bounded standby backoff on repeated MONITOR_DOWN ([#392](https://github.com/wippyai/framework/issues/392)) ([064ad0a](https://github.com/wippyai/framework/commit/064ad0a3cbda3bf646641075337806e071818803))

## [0.3.22](https://github.com/wippyai/framework/compare/relay-v0.3.21...relay-v0.3.22) (2026-12-23)


### Bug Fixes

* **relay:** cluster-safe CONSISTENT central singleton, EVENTUAL user hubs, and client crash monitoring ([#390](https://github.com/wippyai/framework/issues/390)) ([5d63ea7](https://github.com/wippyai/framework/commit/5d63ea772745c839c4d0ef96c14393b13a91a2c1))

## [0.3.21](https://github.com/wippyai/framework/compare/relay-v0.3.20...relay-v0.3.21) (2026-12-19)


### Bug Fixes

* **relay:** let user hubs and their plugins monitor the client connections they serve ([#357](https://github.com/wippyai/framework/issues/357)) ([90db5e4](https://github.com/wippyai/framework/commit/90db5e40dcb6f100785bd18e6baa5b4721f84c30))

## [0.3.20](https://github.com/wippyai/framework/compare/relay-v0.3.19...relay-v0.3.20) (2026-10-30)


### Bug Fixes

* **relay:** exclude per-login session metadata from hub authority ([#230](https://github.com/wippyai/framework/issues/230)) ([885c818](https://github.com/wippyai/framework/commit/885c8180a4677cb8913335ac2623df3e86680d41))

## [0.3.19](https://github.com/wippyai/framework/compare/relay-v0.3.18...relay-v0.3.19) (2026-10-30)


### Bug Fixes

* **relay:** refresh hub authority on authenticated reconnect ([#227](https://github.com/wippyai/framework/issues/227)) ([e5c1bc1](https://github.com/wippyai/framework/commit/e5c1bc11c4f08a10fecff94634f74306881daf5f))

## [0.3.18](https://github.com/wippyai/framework/compare/relay-v0.3.17...relay-v0.3.18) (2026-10-29)


### Bug Fixes

* **relay:** preserve authenticated composed scopes ([#224](https://github.com/wippyai/framework/issues/224)) ([aeed650](https://github.com/wippyai/framework/commit/aeed650066fafa8c155b50744e2ceff4104501e6))

## [0.3.17](https://github.com/wippyai/framework/compare/relay-v0.3.16...relay-v0.3.17) (2026-10-14)


### Bug Fixes

* Browser disconnects now start a reconnect grace period, and reconnecting cancels pending retirement. Pair Relay 0.3.17 with Session 0.6.8 or newer so accepted model, tool, and handoff work drains before session exit.
* harden Lua actor, relay, tool-round and runner behavior ([#165](https://github.com/wippyai/framework/issues/165)) ([d4607bb](https://github.com/wippyai/framework/commit/d4607bb274e09a1d0cc6bef533f45546846fb79b))
* **relay:** drain sessions before idle hub cleanup ([#179](https://github.com/wippyai/framework/issues/179)) ([c6c8734](https://github.com/wippyai/framework/commit/c6c873448d73e3c8d16c943262b4461002e8f33f))
* **relay:** enforce connected-client ownership before command dispatch ([#176](https://github.com/wippyai/framework/issues/176)) ([b2f1e92](https://github.com/wippyai/framework/commit/b2f1e924980722694856a70d2b46165b3dd71ec7))
* **relay:** preserve sessions through disconnect grace ([#180](https://github.com/wippyai/framework/issues/180)) ([5208546](https://github.com/wippyai/framework/commit/520854662a4a32e52100c14013f338acf3b1bd86))

## [0.3.16] (2026-10-07)

### Bug fixes

* Forward the existing `attention_context_enabled` setting when opening a Session through the user relay. Omitted settings retain the existing behavior.
