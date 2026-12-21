# Changelog

## [0.3.29](https://github.com/wippyai/framework/compare/migration-v0.3.28...migration-v0.3.29) (2026-12-19)


### Bug Fixes

* **migration:** services keep waiting for slow migrations and attach one caller policy ([#365](https://github.com/wippyai/framework/issues/365)) ([eb22a9a](https://github.com/wippyai/framework/commit/eb22a9ae9d36d7096cea779b3217e7c97821b0af))

## [0.3.28](https://github.com/wippyai/framework/compare/migration-v0.3.27...migration-v0.3.28) (2026-12-19)


### Bug Fixes

* **migration:** the wait default deadline is 120 s ([#363](https://github.com/wippyai/framework/issues/363)) ([cdb3c89](https://github.com/wippyai/framework/commit/cdb3c8976de3c6ce1e4374fb6b4e5ef39f4c3ce3))

## [0.3.27](https://github.com/wippyai/framework/compare/migration-v0.3.26...migration-v0.3.27) (2026-12-19)


### Features

* **migration:** services wait until their module's migrations are applied ([#361](https://github.com/wippyai/framework/issues/361)) ([058a3c6](https://github.com/wippyai/framework/commit/058a3c627d3aab2a197e90e496adb773122c3b6e))

## [0.3.26](https://github.com/wippyai/framework/compare/migration-v0.3.25...migration-v0.3.26) (2026-10-23)


### Features

* **migration:** support idempotent work outside page transactions ([#215](https://github.com/wippyai/framework/issues/215)) ([bbaf745](https://github.com/wippyai/framework/commit/bbaf7451b835ac0e97ec3b647d15bd030126e2d4))

## [0.3.25](https://github.com/wippyai/framework/compare/migration-v0.3.24...migration-v0.3.25) (2026-10-22)


### Bug Fixes

* support bounded resumable data migrations ([28820f0](https://github.com/wippyai/framework/commit/28820f00870104b10adac7eee94387df0cdb4e2b))

## [0.3.24](https://github.com/wippyai/framework/compare/migration-v0.3.23...migration-v0.3.24) (2026-10-21)


### Bug Fixes

* **migration:** detect ledgers through the database search path ([#198](https://github.com/wippyai/framework/issues/198)) ([8866877](https://github.com/wippyai/framework/commit/886687767230d778ff2910be95f2763d6d149e4f))

## [0.3.23](https://github.com/wippyai/framework/compare/migration-v0.3.22...migration-v0.3.23) (2026-10-14)


### Features

* **migration:** preserve history across migration renames ([#94](https://github.com/wippyai/framework/issues/94)) ([7a485e9](https://github.com/wippyai/framework/commit/7a485e9b59fc4d59720104bf55157adb3a01a386))

## [0.3.22](https://github.com/wippyai/framework/compare/migration-v0.3.21...migration-v0.3.22) (2026-10-09)


### Bug Fixes

* shipped modules do not depend on wippy/test ([#161](https://github.com/wippyai/framework/issues/161)) ([1ec020b](https://github.com/wippyai/framework/commit/1ec020bea001b4413d1b517454e313aa86e0890a))

## [0.3.21](https://github.com/wippyai/framework/compare/migration-v0.3.20...migration-v0.3.21) (2026-10-02)


### Bug Fixes

* **migration:** serialize concurrent runners before checking the ledger ([#160](https://github.com/wippyai/framework/issues/160)) ([1009f93](https://github.com/wippyai/framework/commit/1009f93e9e57927d205093bfb04643d90e38d4f1))

## [0.3.20](https://github.com/wippyai/framework/compare/migration-v0.3.19...migration-v0.3.20) (2026-10-01)


### Bug Fixes

* **migration:** pass go-lua v1.6.2 strict-any lint ([#154](https://github.com/wippyai/framework/issues/154)) ([86e0871](https://github.com/wippyai/framework/commit/86e0871a5a874ab336837c28441a15f8b372cb94))
* prepare framework checks for runtime v0.3.44a ([c81aaa6](https://github.com/wippyai/framework/commit/c81aaa61985e699909f9793de598a1e409f425f3))
