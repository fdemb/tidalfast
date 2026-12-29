# tidalfast-server

`tidalfast-server` plays TIDAL on a machine without a screen, such as a small computer with a DAC by the speakers, for TIDALfast on other devices to control. It streams from TIDAL with its own login, so the device that sent it a queue can sleep or close, and only commands and statuses go over the network, never audio or tokens. It has no window, renderer or fonts. `src/playback` runs its queue, as it does the app's ([Playback](playback.md)).

`./build.py` builds it next to the app, as `build/tidalfast-server`.

## Running it

```
tidalfast-server login                       # once
tidalfast-server run -listen=0.0.0.0:7700 -name="Living room"
```

`login` is TIDAL's PKCE login, the one with hi-res: it prints an address to open in a browser on any device, and reads back the address of the "Oops" page TIDAL sends the browser to. Over SSH that's a copy and a paste. The tokens go to `session.json` in the state folder, a 0700 folder and a 0600 file: `$XDG_STATE_HOME/tidalfast-server` (or `~/.local/state/tidalfast-server`) on Linux, `~/Library/Application Support/tidalfast-server` on macOS, `%LOCALAPPDATA%\tidalfast-server` on Windows, or `-state=DIR`. The server writes the file again whenever TIDAL refreshes the tokens, the refresh while it starts included, since it may hand out a new refresh token each time and stop taking the old one. That write makes no request, so a rate limit or a bad network can't lose the new token (`src/server/login.odin`).

If TIDAL can't be reached when `run` starts, as on a machine that boots before its network, the server tries again after 1 s, then 2 s, and so on up to 60 s, until it's logged in or stopped. It takes no connections until then. It says "not logged in" and exits only when there's no login it can read or TIDAL refuses it.

`run` flags:

- `-listen=ADDR:PORT`: 127.0.0.1:7700 by default. Pass 0.0.0.0:7700 for other devices to reach it. Until pairing exists there's no authentication or encryption: anyone who reaches the port can control playback and see what plays, though no login ever goes over it. Use it only on a network you trust.
- `-name=NAME`: what TIDALfast shows for it. By default `TIDALFAST_SERVER_NAME`, `COMPUTERNAME`, `HOSTNAME`, then `/etc/hostname` on Linux.
- `-no-announce`: don't tell the network about the server over mDNS (below).
- `-volume=0..1`: the starting volume, 1 by default.
- `-fake`: sine tones for any track id, without a login.
- `-null`: play to the null device, which keeps real time and reaches no speaker. `TIDALFAST_AUDIO_NULL=1` does the same, and `TIDALFAST_AUDIO_CAPTURE` records what reaches the device, as for the app.
- `-api=URL`: debug builds only, and only a URL on this machine: send every request and the login to `tests/mock_tidal`.

`run` keeps a random id in `server-id` in the state folder. The app knows the server by it when its name or address changes.

SIGINT and SIGTERM stop it cleanly. The output is the system's default, through its mixer. Bit-perfect output isn't offered yet.

## Announcing

A server that listens on an address other devices can reach announces itself as `_tidalfast._tcp`, with its name, port, protocol version and id, so the app's device menu shows it. It takes the announcement back when it stops. One that listens on 127.0.0.1, the default, announces nothing, and nor does one run with `-no-announce`. So a server for the other devices at home needs `-listen=0.0.0.0:7700`. An announcement that fails only logs a warning, and the app can still add the server by address. [Devices](devices.md#finding-servers) has how the search works on each OS.

## Protocol

One JSON object per line over TCP, both ways, described in full at the top of `src/server/protocol.odin`. A client's first line has to be `{"cmd":"hello","protocol":1}`. Anything else gets an `error` line and the connection is closed. That keeps web pages out: a page can make a browser on the same machine send an HTTP request to a loopback port, with commands as its body. A client then sends `play` with the whole queue (TIDAL ids with the title, artists, album, cover and length it shows), the index to start at, the position and whether to start paused. A client that moves a queue that's already shuffled also sends its play order. Then `pause`, `resume`, `toggle`, `next`, `previous`, `seek`, `volume`, `shuffle`, `repeat` and `stop`. The server sends a `hello` with its name and id as soon as a client connects. Once the client has said hello it gets a `status`, and another when what the server plays changes: the state, the current item and its track, the position, the length, the volume, shuffle and repeat, and the message for a track that didn't play.

A status carries the position when it was sent and `advancing`, true while the track's audio reaches the device. A client moves its progress bar on by itself from when the status arrived, so no status goes out only because time passed and an idle server sleeps. When a track is playing and doesn't advance, `waiting` says why in one of a few fixed texts: the server is asking TIDAL for the stream, TIDAL can't be reached, has a fault or asked it to slow down, the login couldn't be renewed, or the audio hasn't arrived. After the audio has run dry, `advancing` stays false until it has played for a second without a gap (`STARVED_HOLD`), so a network slower than the stream brings a status or two a second and not one for each gap.

A line that isn't a command, or has a field missing, of the wrong type or out of range, changes nothing and gets an `error` line back. It says what was wrong in the server's own words and never repeats the line. A command can have an `id`. Its error then has the same id, and if it worked the client gets an `ok` with it. A status always follows the `ok`, even when nothing changed, so a client that shows a command's result at once can ignore the statuses that come before the `ok`. A line over 16 MB closes the connection. A slow client gets only the latest status, and one that takes nothing for 2 s is closed.

### The queue

Every status has the queue's `generation`, which goes up whenever the items or their play order change. A new process starts from a random one, so a client can't mistake a restarted server's queue for the one it knew. `queue` fetches the items in pages of up to 500 (or 128 KB), in play order, each with its index in the list. So one sequence of pages gives both the list and the order shuffle made, and a client that only shows what's next asks for the page from the status's `place`. The items have every field `play` takes, so the app can take playback back with them.

`play_index`, `insert` and `remove` name the generation the client saw, and get an error with `"stale":true` if the queue has changed since. The client then fetches it again. None of them restarts the current track unless it's the one removed. `insert` takes an index, or `next` to play its items right after the current one with shuffle on or off. The `ok` for an edit has the new generation, so a client can send the next edit without waiting for a status. The rules for the edges, such as removing the current track, are in the protocol comment. An edit copies the queue into a new arena, which keeps removed items from staying in memory. The queue holds at most 100,000 items.

### Connections

The server takes 32 connections, those that haven't said hello included, and answers any more with an error. A connection that hasn't said hello after 10 s, or whose first line passes 4 KB, is closed with one too. Every 30 s the server sends each client a `ping`, which the client answers with `pong`, and closes one it has heard nothing from for 75 s. A client that hears nothing for that long can take the server to be gone, and it can send a `ping` of its own to know sooner. TCP's keepalive isn't used: its default is 2 hours, the calls to shorten it differ on every OS, and it says nothing while data waits to be delivered.

To try it by hand, keep the connection open after the hello:

```
(echo '{"cmd":"hello","protocol":1}'
 echo '{"cmd":"play","items":[{"id":1,"title":"One"},{"id":2,"title":"Two"}]}'
 sleep 3; echo '{"cmd":"next"}'; sleep 3) | nc 127.0.0.1 7700
```

A connection kept open for longer than 75 s has to send a `pong` or any other command now and then.

## Threads

The main loop owns the engine, the queue and the client list. An accept thread takes connections. Each client has a thread that reads its lines into commands and a thread that writes to it, so one that stops reading holds up nobody else. A worker resolves streams with `tidal.resolve_stream_flac`, HI_RES_LOSSLESS and then LOSSLESS. It asks only for the engine's current and next tracks, the current one first, and leaves out tracks skipped since they were asked for. While TIDAL can't be reached, answers with a 5xx or rate-limits the login, it tries the same track again after 1 s, then 2 s, up to 60 s, for as long as the engine wants it, so the queue doesn't fail track by track. TIDAL may answer a single broken track with a 5xx as well. The queue then waits on it until someone skips it, and the status says why. A skip is asked for at once. All of these threads, and the player, wake the main loop through one futex, `wake_gen`, which it sleeps on otherwise. The main loop also wakes every 30 s to ping the clients, and when a connection's time to say hello is up. With no clients and nothing playing it sleeps until something happens.

Stopping the server cancels requests in flight, except a token refresh that TIDAL already has. That one gets up to 3 s to finish, since the old refresh token may no longer work, and the new one is in the file before the process exits.

Logs follow the app's rule ([Playback](playback.md#getting-a-stream)): error kinds and HTTP status through `tidal.error_summary`, never tokens, stream URLs or server text. What TIDAL said about a track that didn't play goes to clients in the status message, as the app shows it in the player bar.

## Tests

`tests/server_test.odin` runs a server in the test's process on a free loopback port and talks to it over TCP. It plays a fake queue through every command, with a second client seeing the same status. It also logs in to the test HTTP mock, resolves a FLAC stream, skips a track TIDAL won't play with a message naming it, and checks that the status gives the file's own length. Other tests hang up right after connecting, skip faster than TIDAL answers, take the network away, leave a client that never reads, send bad and overlong lines and an HTTP request, stop servers on several addresses, and load a login whose tokens TIDAL rotates. They fetch and edit the queue, let clients go silent, fill the server with connections, answer with 5xx and 429, hold back a file's bytes halfway, and stop the server during a token refresh. `engine_edits_the_queue` and the tests after it in `tests/playback_test.odin` cover edits around the current and the preloaded track. Command parsing and the JSON strings are tested on their own.

To try the whole binary, start `tests/mock_tidal`, run `tidalfast-server login -api=http://127.0.0.1:<port> -state=/tmp/state` with `TIDALFAST_PKCE_REDIRECT` set to where the mock's `/authorize` redirects, then `run` with the same `-api`, `-state` and `-null`, and send it lines with `nc` or a script, the hello first. The mock's hi-res album, tracks 900101 to 900103, plays a 16/44.1 track and two 24/96 DASH tracks gaplessly.

## Not done yet

- Pairing and encryption, so only paired devices can control the server, and handing it the app's login. Until then a server on 0.0.0.0 is open to its whole network, and announces itself there unless it has `-no-announce`.
- Moving items within the queue. Removing and inserting them does it for any but the current track.
- A download that breaks off halfway for longer than the player's own retries still ends the track and moves on to the next.
- A login TIDAL has revoked fails every track in the queue in turn.
- Bit-perfect output, an ALSA output for systems without PipeWire, and a systemd unit.
