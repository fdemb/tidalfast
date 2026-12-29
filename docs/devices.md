# Playing on other devices

The app can hand playback to a [`tidalfast-server`](server.md) on the network and control it. The server streams from TIDAL with its own login, so only commands and statuses go between the two. `src/remote` is the client of its protocol, `src/discovery` finds servers, and `src/app/remote.odin` and `src/app/devices.odin` connect both to the queue and the player bar.

## In the app

The devices button in the player bar opens a menu with "This computer", the devices the settings remember, and the servers found on the network that aren't among them. "Online" stands next to a remembered device when the search has found it. "Add device…" takes an address for a server the search doesn't find, with port 7700 if it has none. A device is remembered once the app has connected to it, up to 16 of them, and Settings has a Devices card to forget one.

Picking a device moves playback there: the same queue in the same play order, the same track at the same second, playing or paused as it was. If nothing plays here and the device is already playing, the app joins it and shows its queue instead. While a device plays, the bar says "Playing on" and its name, and every control, media key and Now Playing command goes to it. The volume is the device's own, and moving playback changes neither. The output button is hidden, since it's about this computer.

Picking "This computer" fetches the server's queue and position, stops the server and plays on from there. If the server can't be reached, the app uses the queue it last saw and comes back paused, since the server may still be playing.

If the connection drops, the bar says "Reconnecting to" and the name, and the server plays on. The app tries again after 1 s, then 2 s, up to 30 s, and at once when the user presses a control. Closing the app leaves the server playing. The app starts on this computer the next time, and picking the device joins it.

"Play next" and "Add to queue" in a track's menu and "Remove from queue" in the player bar's work for both kinds of playback. They're off while the list the queue came from is still loading.

## The queue

The server has the queue. The app keeps a copy of it, the mirror, in the arrays the local queue uses, so the lists, the menus and the saved queue work as they do without a device. Every status names the queue's generation. When it isn't the mirror's, something changed the queue, and the app fetches it again at most once per generation that fails.

An edit names the mirror's generation, and one waits for the answer to the one before. If the server says it's stale, the app fetches the queue and tries again, three times at most. A removal looks for its track by id then, and is dropped if someone else took it out. After its own edit the app also fetches the queue again rather than change the mirror the same way, because only the server knows which track was playing when the edit arrived. Edits that wait when the connection drops are dropped with a message, since they may have run.

A list that's still loading when it's played goes to the server in parts. The app sends the rows that came since whenever twice as many have loaded, and at the end.

## Commands and statuses

Play, pause, seek, volume, shuffle and repeat show at once, and the next status corrects them. `src/remote` keeps back statuses that came before the answer to the last command, so the progress bar doesn't jump back. Between statuses the app works the position out from the last one while `advancing` is true.

Moving goes in steps, `Switch` in `remote.odin`. The old device plays on until the new one has said hello. Then the app fetches the old device's queue if it has to, pauses it and sends the queue on. The old device stops once the new one has answered, and goes on playing if it fails.

A `Client` has a thread that connects and reads and one that writes. The UI thread only queues commands and takes what has come, so it never waits for the network. The threads wake the app for news and answer the server's pings without it, so an app connected to an idle server uses no CPU between pings. A connection that brings nothing for 75 s, or leaves a command unanswered for 6 s, counts as lost.

The connection isn't encrypted and has no login yet. All of it goes through the socket calls in `connection.odin` and the two `dial_` files, which is where an encrypted channel would go.

## Finding servers

Servers announce themselves over mDNS as `_tidalfast._tcp`, with `protocol` and `id` in the TXT record ([Announcing](server.md#announcing)). The app searches while the device menu is open, and for the first 5 s after it starts if it remembers any device. A remembered server that shows up under a new address or name, with the id it had, is updated in the settings. A found one is the same device as a remembered one when their ids match, or their addresses if one of them has no id.

- **Linux.** `discovery_linux.odin` speaks mDNS itself, over IPv4 only, since a machine may have no avahi. It shares port 5353 with one that runs. `dns.odin` writes and reads the packets. A firewall has to let UDP port 5353 in.
- **macOS.** `discovery_darwin.odin` uses the system's DNS-SD calls. macOS asks the user before an app may look at the local network, with the text in `packaging/macos/Info.plist`.
- **Windows.** `discovery_windows.odin` uses the DNS-SD calls in `dnsapi.dll`. Nobody has run it on Windows yet, only type-checked it. Nor has the macOS code run.

`TIDALFAST_MDNS_LOOPBACK=port` keeps the search and the announcements of the app and the server on the loopback interface at that UDP port, so a test never reaches the network. It also makes a server on 127.0.0.1 announce itself. Only Linux has it.

## Tests

`tests/remote_test.odin` runs `src/remote` against a real server in the test's process: every command, a shuffled queue, edits and stale generations, statuses a command outdates, a server that restarts, one that goes silent, and answers from something that isn't a server. `tests/device_test.odin` runs the app's half without a window, also against real servers. It moves playback there and back, joins a device, plays rows and edits the queue, drops the connection, fails a move, and sends a list that's still loading. It checks the address field, the settings and the menu too. `tests/discovery_test.odin` covers the mDNS packets, damaged ones included, the cache and two servers of one name, and finds a server over loopback mDNS.

To try it in the app, with sine tones:

```
export TIDALFAST_MDNS_LOOPBACK=5454
build/tidalfast-server run -fake -null -name="Living room" -state=/tmp/state &
TIDALFAST_FAKE=1 TIDALFAST_AUDIO_NULL=1 build/tidalfast
```

## Not done yet

- Pairing, encryption and handing the server the app's login.
- Remembering across restarts which device was playing.
- Finding servers over IPv6 on Linux.
