# Changelog

Written by the release workflow for every release after 0.3.8; see "Releases" in [README.md](README.md#releases). Each entry is also the note of its GitHub release.

## [v0.5.0](https://github.com/sesturm/factorio-mcp/compare/v0.4.1...v0.5.0) (2026-12-20)

### Features

- **tasks:** stopped jobs store their partial result (#[118](https://github.com/sesturm/factorio-mcp/issues/118)) ([eaa0650](https://github.com/sesturm/factorio-mcp/commit/eaa065049523d4bd525e2a3e9d03c01f7e0c8d71)) (#111 (part of #69).)
- repair tool (repair packs, like a player) (#[85](https://github.com/sesturm/factorio-mcp/issues/85)) ([7e4f895](https://github.com/sesturm/factorio-mcp/commit/7e4f8950cc87111a9ab4430d75cee76c14c6c69d)) (#81)

### Bug Fixes

- step out of spitter acid during jobs and name the damage cause (#[97](https://github.com/sesturm/factorio-mcp/issues/97)) ([6a26531](https://github.com/sesturm/factorio-mcp/commit/6a26531f3dc51c7ed4adc516810240641e451681)) (#96)
- **defend:** leave an unreachable enemy out of the scan so service and repairs run (#[93](https://github.com/sesturm/factorio-mcp/issues/93)) ([d178b14](https://github.com/sesturm/factorio-mcp/commit/d178b14b99346d9bbe68fdb4d40f735a9e459c66)) (#87)
- hand items out from the main inventory only (#[64](https://github.com/sesturm/factorio-mcp/issues/64)) (#[92](https://github.com/sesturm/factorio-mcp/issues/92)) ([0170eab](https://github.com/sesturm/factorio-mcp/commit/0170eab3ef0466965a44851a6f9ec23b549b6e98)) (#64)
- name characters that block a build; walk_to steps clear of buildings it is stuck against (#[89](https://github.com/sesturm/factorio-mcp/issues/89)) ([80deb2c](https://github.com/sesturm/factorio-mcp/commit/80deb2ccab9a594eb061dccc5cbb10962737d475)) (#82)
- **defend:** pass over unsuppliable service so repairs are not starved (#[88](https://github.com/sesturm/factorio-mcp/issues/88)) ([d1140d4](https://github.com/sesturm/factorio-mcp/commit/d1140d477d0e23ad957b12231b47e2cda7e60f75)) (#84)

## [v0.4.1](https://github.com/sesturm/factorio-mcp/compare/v0.4.0...v0.4.1) (2026-12-13)

### Bug Fixes

- run vision update again (one on_nth_tick handler per interval) (#[79](https://github.com/sesturm/factorio-mcp/issues/79)) ([fb4bef1](https://github.com/sesturm/factorio-mcp/commit/fb4bef179fa8be5ee8993bae3134444ca8f79e67)) (#78)

## [v0.4.0](https://github.com/sesturm/factorio-mcp/compare/v0.3.8...v0.4.0) (2026-12-07)

### Features

- **drive:** shunt through corners tighter than the turning circle (#[73](https://github.com/sesturm/factorio-mcp/issues/73)) ([e51036e](https://github.com/sesturm/factorio-mcp/commit/e51036e7ebab07d19e8daa25650c14a2da6b5920)) (#59, #74)
- report interrupted mutating calls on the next call (#[70](https://github.com/sesturm/factorio-mcp/issues/70)) ([707a61a](https://github.com/sesturm/factorio-mcp/commit/707a61a3bc37295f031eeeb9dcad03c3c936886c)) (#62)
- distribute_items spreads one item over matching buildings (#[63](https://github.com/sesturm/factorio-mcp/issues/63)) ([d7c8327](https://github.com/sesturm/factorio-mcp/commit/d7c8327e01a8cd3c80d7b998025781fe8cb3b53f)) (#58)
