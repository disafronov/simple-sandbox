## [2.0.0](https://github.com/disafronov/simple-sandbox/compare/v1.1.2...v2.0.0) (2026-12-02)

### ⚠ BREAKING CHANGES

* jobs no longer inherit the launcher environment and no
longer see host /run or /var/run. Add variables to "keep" and re-expose
specific runtime paths with path policies.

Signed-off-by: Dmitrii Safronov <dhameoelin@gmail.com>

### Features

* allowlist job environment and mask host runtime ([1de60b9](https://github.com/disafronov/simple-sandbox/commit/1de60b930c0ca2569014d0fb96b9bf4d32bff20d))

### Bug Fixes

* attach before resolving config and path policies ([bb6a6f0](https://github.com/disafronov/simple-sandbox/commit/bb6a6f0c64d480d1e3dd44e51c1ee3764370e65b))

## [1.1.2](https://github.com/disafronov/simple-sandbox/compare/v1.1.1...v1.1.2) (2026-11-29)

### Bug Fixes

* bound supervisor buffers at job completion and on every read path ([d064d51](https://github.com/disafronov/simple-sandbox/commit/d064d51806b3211a5e6d8b3d413abef9c8a5e5a8))

## [1.1.1](https://github.com/disafronov/simple-sandbox/compare/v1.1.0...v1.1.1) (2026-11-29)

### Bug Fixes

* track all sandbox processes and never block the supervisor loop ([b7585c8](https://github.com/disafronov/simple-sandbox/commit/b7585c8ad7ef77b1f5a1e5ddb7fbd2b317b23bf4))

## [1.1.0](https://github.com/disafronov/simple-sandbox/compare/v1.0.6...v1.1.0) (2026-11-29)

### Features

* run one long-lived sandbox per working directory ([4d92652](https://github.com/disafronov/simple-sandbox/commit/4d926520c284effac0260af0196db13ee8756b08))

### Bug Fixes

* cancel the job when its client gets a terminal signal ([b580ed1](https://github.com/disafronov/simple-sandbox/commit/b580ed1a8d65e25a7c71069b0771afb04312d133))
* mirror real-terminal signal semantics in both attach modes ([f75fc75](https://github.com/disafronov/simple-sandbox/commit/f75fc75cb552bced16482152fbe7470358bad16b))

### Code Refactoring

* execute sandbox roles from the self-mounted script file ([5297e13](https://github.com/disafronov/simple-sandbox/commit/5297e13c516787806e832650138770dc0fdb2833))

## [1.0.6](https://github.com/disafronov/simple-sandbox/compare/v1.0.5...v1.0.6) (2026-10-08)

### Bug Fixes

* check bubblewrap overlay support only when required ([abbe0f8](https://github.com/disafronov/simple-sandbox/commit/abbe0f83e7bfa91170c3484ae903b3cb33b99ec9))

## [1.0.5](https://github.com/disafronov/simple-sandbox/compare/v1.0.4...v1.0.5) (2026-08-07)

## [1.0.4](https://github.com/disafronov/simple-sandbox/compare/v1.0.3...v1.0.4) (2026-08-06)

## [1.0.3](https://github.com/disafronov/simple-sandbox/compare/v1.0.2...v1.0.3) (2026-08-06)

## [1.0.2](https://github.com/disafronov/simple-sandbox/compare/v1.0.1...v1.0.2) (2026-08-05)

## [1.0.1](https://github.com/disafronov/simple-sandbox/compare/v1.0.0...v1.0.1) (2026-08-02)

## 1.0.0 (2026-08-02)
