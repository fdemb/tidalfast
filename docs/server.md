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

- `-listen=ADDR:PORT`: 127.0.0.1:7700 by default. Pass 0.0.0.0:7700 for other devices to reach it. Until pairing exists, anyone who reaches the port can control playback, though no login ever goes over it.
- `-name=NAME`: what TIDALfast shows for it. By default `TIDALFAST_SERVER_NAME`, `COMPUTERNAME`, `HOSTNAME`, then `/etc/hostname` on Linux.
- `-volume=0..1`: the starting volume, 1 by default.
- `-fake`: sine tones for any track id, without a login.
- `-null`: play to the null device, which keeps real time and reaches no speaker. `TIDALFAST_AUDIO_NULL=1` does the same, and `TIDALFAST_AUDIO_CAPTURE` records what reaches the device, as for the app.
- `-api=URL`: debug builds only, and only a URL on this machine: send every request and the login to `tests/mock_tidal`.

SIGINT and SIGTERM stop it cleanly. The output is the system's default, through its mixer. Bit-perfect output isn't offered yet.

## Protocol

One JSON object per line over TCP, both ways, described in full at the top of `src/server/protocol.odin`. A client's first line has to be `{"cmd":"hello","protocol":1}`. Anything else gets an `error` line and the connection is closed. That keeps web pages out: a page can make a browser on the same machine send an HTTP request to a loopback port, with commands as its body. A client then sends `play` with the whole queue (TIDAL ids with the title, artist, album, cover and length it shows), the index to start at, the position and whether to start paused. Then `pause`, `resume`, `toggle`, `next`, `previous`, `seek`, `volume`, `shuffle`, `repeat` and `stop`. The server sends a `hello` naming itself as soon as a client connects. Once the client has said hello it gets a `status`, and another when what the server plays changes: the state, the current item and its track, the position, the length, the volume, shuffle and repeat, and the message for a track that didn't play.

A status carries the position when it was sent and `advancing`, true while the track's audio plays. A client moves its progress bar on by itself from when the status arrived, so no status goes out only because time passed and an idle server sleeps. `advancing` stays false while a stream resolves, when the player plays silence in the track's place.

A line that isn't a command, or has a field missing, of the wrong type or out of range, changes nothing and gets an `error` line back. It says what was wrong in the server's own words and never repeats the line. A line over 16 MB closes the connection. A slow client gets only the latest status, and one that takes nothing for 2 s is closed.

To try it by hand, keep the connection open after the hello:

```
(echo '{"cmd":"hello","protocol":1}'
 echo '{"cmd":"play","items":[{"id":1,"title":"One"},{"id":2,"title":"Two"}]}'
 sleep 3; echo '{"cmd":"next"}'; sleep 3) | nc 127.0.0.1 7700
```

## Threads

The main loop owns the engine, the queue and the client list. An accept thread takes connections. Each client has a thread that reads its lines into commands and a thread that writes to it, so one that stops reading holds up nobody else. A worker resolves streams with `tidal.resolve_stream_flac`, HI_RES_LOSSLESS and then LOSSLESS. It asks only for the engine's current and next tracks, the current one first, and leaves out tracks skipped since they were asked for. While TIDAL can't be reached or rate-limits the login, it tries the same track again after 1 s, then 2 s, up to 60 s, for as long as the engine wants it, so the queue doesn't fail track by track. A skip is asked for at once. All of these threads, and the player, wake the main loop through one futex, `wake_gen`, which it sleeps on otherwise. With nothing playing the server uses no CPU.

Logs follow the app's rule ([Playback](playback.md#getting-a-stream)): error kinds and HTTP status through `tidal.error_summary`, never tokens, stream URLs or server text. What TIDAL said about a track that didn't play goes to clients in the status message, as the app shows it in the player bar.

## Tests

`tests/server_test.odin` runs a server in the test's process on a free loopback port and talks to it over TCP. It plays a fake queue through every command, with a second client seeing the same status. It also logs in to the test HTTP mock, resolves a FLAC stream, skips a track TIDAL won't play with a message naming it, and checks that the status gives the file's own length. Other tests hang up right after connecting, skip faster than TIDAL answers, take the network away, leave a client that never reads, send bad and overlong lines and an HTTP request, stop servers on several addresses, and load a login whose tokens TIDAL rotates. Command parsing and the JSON strings are tested on their own.

To try the whole binary, start `tests/mock_tidal`, run `tidalfast-server login -api=http://127.0.0.1:<port> -state=/tmp/state` with `TIDALFAST_PKCE_REDIRECT` set to where the mock's `/authorize` redirects, then `run` with the same `-api`, `-state` and `-null`, and send it lines with `nc` or a script, the hello first. The mock's hi-res album, tracks 900101 to 900103, plays a 16/44.1 track and two 24/96 DASH tracks gaplessly.

## Not done yet

- Discovery over mDNS (`_tidalfast._tcp`), and adding a server by address in the app.
- Pairing, so only paired devices can control the server, and handing it the app's login. It has to come before discovery, which would show an open server to the whole network.
- A keepalive or ping. A client that vanishes without closing its connection stays in the list until a status can't be sent to it.
- `advancing` during an underrun: it stays true while the player waits for bytes, so a client's progress bar runs ahead until the next status.
- Sending the queue itself to clients, with a generation number, playing an item by its index, inserting and removing items, and command ids that pair an error with its command.
- The app's device picker and moving playback between devices.
- Bit-perfect output, an ALSA output for systems without PipeWire, and a systemd unit.
