# plextoria-core

The Minetest mod that ran in every Plextoria world. It links in-game players to their Plextoria accounts and adds the features shared across the platform.

> **Status:** Plextoria's servers are offline. This code is published for reference and is not actively maintained.

Built for **Minetest 5.4.1**. Some design choices, such as loading skins only at startup, work around limits in that version.

## Features

- **Accounts:** looks up each player on the website when they join and tracks their play sessions
- **Badges:** shows staff and membership badges in chat and on nametags
- **Skins:** applies the avatar each player made on the website
- **Chat:** custom on-screen chat, plus chat bubbles above players' heads. Guests can't chat
- **Privileges:** sets privileges on every join, based on staff badges, world settings and who created the world
- **WorldEdit:** basic tools for world creators, advanced tools for Builders Club members, with region size limits on the advanced tools. The commands that run Lua code are disabled for everyone
- **Spawn and homes:** a world spawn point, and saved homes for higher membership tiers and staff
- **Creative worlds:** blocks break instantly
- **Sprinting:** hold the Aux1 key while moving. Requires the `fast` privilege
- **Animals:** spawns animals near players during the day, up to 12 per world

## Commands

| Command | Who can use it | What it does |
|---------|----------------|--------------|
| `/spawn` | Everyone | Teleport to the world spawn |
| `/setspawn` | World creator, staff | Set the world spawn to your position |
| `/home`, `/sethome` | Turbo and Outrageous Builders Club, staff | Teleport to or save a home |
| `/wand` | World creator, administrators, super moderators | Get the WorldEdit selection wand |

## Setup

1. Clone into your Minetest mods folder. The folder must be named `plextoria_core`:
   ```bash
   git clone https://github.com/CarbonDiox/plextoria-core.git plextoria_core
   ```
2. Give the mod HTTP access in `minetest.conf`. Without it, the mod does not load:
   ```
   secure.http_mods = plextoria_core
   ```
3. In `init.lua`, set `API_SECRET` to your website's `INTERNAL_API_SECRET`, and replace the `https://plextoria.com` URLs with your own site.
4. Make the mods in `vendor/` available to the world. On Plextoria, [minetest-orchestrator](https://github.com/CarbonDiox/minetest-orchestrator) links each one into the world's `worldmods` folder.

> **Use your own secret.** The value in this repo is public and must not be reused.

The mod needs the [Plextoria website](https://github.com/CarbonDiox/plextoria) for accounts, badges and sessions.

## World settings

| Setting | Default | Purpose |
|---------|---------|---------|
| `world_creator` | none | Username that gets creator privileges |
| `default_privs` | `interact, shout` | Privileges for regular players |
| `visitor_interact` | `true` | Set to `false` to stop regular players building |
| `enable_sprint` | `true` | Allow sprinting |
| `enable_fall_damage` | `true` | Allow fall damage |
| `mobs_enabled` | `true` | Spawn animals |

## Skins

Skins are 64x32 PNG files in `textures/`, named `player_USERNAME.png`. Players without one get `plextoria_default_skin.png`. Minetest 5.4.1 only loads textures at startup, so a new player's skin appears after the world restarts.

## Included mods

These are in `vendor/` and keep their own licenses:

| Mod | License |
|-----|---------|
| WorldEdit | [AGPL-3.0](vendor/worldedit/LICENSE.txt) |
| Mobs Redo ([minenux fork](https://codeberg.org/minenux/minetest-mod-mobs_redo)) | [MIT, with separately licensed media](vendor/mobs/license.txt) |
| Mobs Animal | [MIT, with separately licensed media](vendor/mobs_animal/license.txt) |

## Related repos

- [plextoria](https://github.com/CarbonDiox/plextoria): website and API
- [minetest-orchestrator](https://github.com/CarbonDiox/minetest-orchestrator): starts and stops game servers
- [minetest-wasm-proxy](https://github.com/CarbonDiox/minetest-wasm-proxy): connects browsers to game servers
- [minetest-wasm-build](https://github.com/CarbonDiox/minetest-wasm-build): browser launcher
