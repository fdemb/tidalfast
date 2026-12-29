# Playing on other devices

The app can hand playback to a [`tidalfast-server`](server.md) on the network and control it. The server streams from TIDAL with its own login, so only commands and statuses go between the two, encrypted. The two have to be paired first. `src/remote` is the client of its protocol, `src/discovery` finds servers, and `src/app/remote.odin` and `src/app/devices.odin` connect both to the queue and the player bar. `src/app/pair.odin` has the dialog for pairing and the device's login.

## In the app

The devices button in the player bar opens a menu with "This computer", the devices the settings remember, and the servers found on the network that aren't among them. "Online" stands next to a remembered device when the search has found it, "Not paired" next to one the app has no key for, and "Pairing" and "Identity changed" while they're true. "Add device…" takes an address for a server the search doesn't find, with port 7700 if it has none. A device is remembered once it's paired, up to 16 of them. Settings has a Devices card that shows which TIDAL login each one has, with "Manage" to log it in or out and "Forget", which removes its key. A device saved before pairing existed has "Pair" there instead.

Picking a device that isn't paired opens the pairing dialog, and playback moves once that's done and the device has a TIDAL login. Picking a paired one moves playback there: the same queue in the same play order, the same track at the same second, playing or paused as it was. If nothing plays here and the device is already playing, the app joins it and shows its queue instead. While a device plays, the bar says "Playing on" and its name, and every control, media key and Now Playing command goes to it. The volume is the device's own, and moving playback changes neither. The output button is hidden, since it's about this computer.

Picking "This computer" fetches the server's queue and position, stops the server and plays on from there. If the server can't be reached, the app uses the queue it last saw and comes back paused, since the server may still be playing.

If the connection drops, the bar says "Reconnecting to" and the name, and the server plays on. The app tries again after 1 s, then 2 s, up to 30 s, and at once when the user presses a control. Closing the app leaves the server playing. The app starts on this computer the next time, and picking the device joins it.

"Play next" and "Add to queue" in a track's menu and "Remove from queue" in the player bar's work for both kinds of playback. They're off while the list the queue came from is still loading.

## Pairing

The dialog asks for `tidalfast-server pair` on the server, then shows the code to compare ([Pairing](server.md#pairing)). After both sides have said yes, the app saves the server's public key in the device's entry in the settings. If the device has no TIDAL login, the dialog offers to log it in ([The TIDAL login](server.md#the-tidal-login)).

The app connects to a paired device only if it shows the pinned key. If it shows another, the dialog says the identity changed, nothing is sent, and the only way on is to pair again and compare a new code. There's no way to connect without a key, and none to accept a new one without a code. If the server has forgotten the app, the dialog says that and offers to pair again.

A changed device can show up twice in the menu, as the remembered one with "Identity changed" and as a found one that isn't paired. That's on purpose, since the app can't tell a server set up again from one that only claims the name.

The app's own private key is in the Keychain, service `tidalfast`, account `device-key`, next to the login's `auth`. Logging out of TIDAL leaves it. The app loads or makes it when a device is first needed. If the Keychain can't be read or written the key lasts until the app quits, and the dialog says so. The app doesn't write over an item it can't read, since that would end every pairing.

## The queue

The server has the queue. The app keeps a copy of it, the mirror, in the arrays the local queue uses, so the lists, the menus and the saved queue work as they do without a device. Every status names the queue's generation. When it isn't the mirror's, something changed the queue, and the app fetches it again at most once per generation that fails.

An edit names the mirror's generation, and one waits for the answer to the one before. If the server says it's stale, the app fetches the queue and tries again, three times at most. A removal looks for its track by id then, and is dropped if someone else took it out. After its own edit the app also fetches the queue again rather than change the mirror the same way, because only the server knows which track was playing when the edit arrived. Edits that wait when the connection drops are dropped with a message, since they may have run.

A list that's still loading when it's played goes to the server in parts. The app sends the rows that came since whenever twice as many have loaded, and at the end.

## Commands and statuses

Play, pause, seek, volume, shuffle and repeat show at once, and the next status corrects them. `src/remote` keeps back statuses that came before the answer to the last command, so the progress bar doesn't jump back. Between statuses the app works the position out from the last one while `advancing` is true.

Moving goes in steps, `Switch` in `remote.odin`. The old device plays on until the new one has said hello. Then the app fetches the old device's queue if it has to, pauses it and sends the queue on. The old device stops once the new one has answered, and goes on playing if it fails.

A `Client` has a thread that connects and reads and one that writes. The UI thread only queues commands and takes what has come, so it never waits for the network. The threads wake the app for news and answer the server's pings without it, so an app connected to an idle server uses no CPU between pings. A connection that brings nothing for 75 s, or leaves a command unanswered for 6 s, counts as lost.

All of it goes through `src/channel`, which encrypts it, in `connection.odin` and the two `dial_` files. A `Client` needs either a pinned key or to be told to pair, and never connects without one of them.

## Finding servers

Servers announce themselves over mDNS as `_tidalfast._tcp`, with `protocol` and `id` in the TXT record ([Announcing](server.md#announcing)). The app searches while the device menu is open, and for the first 5 s after it starts if it remembers any device. A remembered server that shows up under a new address or name, with the id it had, is updated in the settings. A found one is the same device as a remembered one when their ids match, or their addresses if neither is paired or one has no id. Anyone can announce anything, so the search only says where to look. The key decides who it is.

- **Linux.** `discovery_linux.odin` speaks mDNS itself, over IPv4 only, since a machine may have no avahi. It shares port 5353 with one that runs. `dns.odin` writes and reads the packets. A firewall has to let UDP port 5353 in.
- **macOS.** `discovery_darwin.odin` uses the system's DNS-SD calls. macOS asks the user before an app may look at the local network, with the text in `packaging/macos/Info.plist`.
- **Windows.** `discovery_windows.odin` uses the DNS-SD calls in `dnsapi.dll`. Nobody has run it on Windows yet, only type-checked it. Nor has the macOS code run.

`TIDALFAST_MDNS_LOOPBACK=port` keeps the search and the announcements of the app and the server on the loopback interface at that UDP port, so a test never reaches the network. It also makes a server on 127.0.0.1 announce itself. Only Linux has it.

## Tests

`tests/remote_test.odin` runs `src/remote` against a real server in the test's process: every command, a shuffled queue, edits and stale generations, statuses a command outdates, a server that restarts, one that goes silent, and answers from something that isn't a server. `tests/device_test.odin` runs the app's half without a window, also against real servers. It moves playback there and back, joins a device, plays rows and edits the queue, drops the connection, fails a move, and sends a list that's still loading. It checks the address field, the settings and the menu too, pairs through the dialog, refuses a device with another key, and logs one in from the settings. `tests/discovery_test.odin` covers the mDNS packets, damaged ones included, the cache and two servers of one name, and finds a server over loopback mDNS.

To try it in the app, with sine tones:

```
export TIDALFAST_MDNS_LOOPBACK=5454
build/tidalfast-server run -fake -null -name="Living room" -state=/tmp/state &
TIDALFAST_FAKE=1 TIDALFAST_AUDIO_NULL=1 build/tidalfast &
build/tidalfast-server pair -state=/tmp/state
```

With `TIDALFAST_FAKE=1` the app's key and settings last until it quits, so it pairs each time. To keep them, run against `tests/mock_tidal` with `TIDALFAST_SETTINGS` and `TIDALFAST_KEYCHAIN` set.

## Not done yet

- Showing the paired devices of a server in the app, or forgetting another one there. `tidalfast-server clients` and `forget` do it.
- Remembering across restarts which device was playing.
- Finding servers over IPv6 on Linux.
