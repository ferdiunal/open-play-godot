# Open Play for Godot

A pure-GDScript addon for Godot 4: player sign-in, plugin calls, matchmaking, rooms without a game server, game servers, realtime, and tools that keep movement smooth on a bad line. No GDExtension, no native code. Tested with Godot 4.7.2.

## Install

1. Copy the folder `addons/open_play` to `res://addons/open_play` in your project. Keep `THIRD-PARTY-NOTICES.md` in it.
2. Turn on **Project > Project Settings > Plugins > Open Play**. This adds the `OpenPlay` autoload.

```gdscript
func _ready() -> void:
    var configured = OpenPlay.configure({
        "base_url": "https://my-studio.open-play.tech/api",
        "environment_id": "0192a3b4-0000-7000-8000-000000000001",
    })
    assert(configured.ok)
    var guest = await OpenPlay.session.sign_in_guest()   # the same guest on every launch
    if not guest.ok:
        push_warning(guest.error.describe())
```

The full guide is in [`addons/open_play/README.md`](addons/open_play/README.md).

### As a package

Every version is also the npm package `@ferdiunal/open-play-godot` on GitHub Packages. GitHub asks for a token with the scope `read:packages` even for public packages; without one, take the zip from [Releases](https://github.com/ferdiunal/open-play-godot/releases). In the folder of your project:

```bash
npm login --scope=@ferdiunal --auth-type=legacy --registry=https://npm.pkg.github.com   # once; the password is the token
npm pack @ferdiunal/open-play-godot@0.2.0
tar -xzf ferdiunal-open-play-godot-0.2.0.tgz --strip-components=1 package/addons
```

To update, delete `addons/open_play` and run the last two commands with the new version.

## Example scenes

Open this repository as a Godot project. The scenes read the address and the environment from the command line or from environment variables; see the comment at the top of each script.

| Scene | What it shows |
|---|---|
| `example/client.tscn` | A player: sign in, queue for a match, accept it, get the ticket. |
| `example/server.tscn` | A headless game server: register, heartbeat, check tickets, report the result. |
| `example/room_host.tscn` | The host of a room without a game server. |
| `example/room_guest.tscn` | A guest of that room. |

A server key belongs only on a game server, never in a game that players download.

## Status

The sources come from the Open Play repository, where the tests of the addon run. Changes made here are overwritten by the next release, so please open an issue instead.

## Licence

No licence has been chosen for Open Play's own code yet. The parts taken from other projects keep theirs; see [`addons/open_play/THIRD-PARTY-NOTICES.md`](addons/open_play/THIRD-PARTY-NOTICES.md).
