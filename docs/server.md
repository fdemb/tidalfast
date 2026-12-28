# tidalfast-server

`tidalfast-server` plays TIDAL on a machine without a screen, such as a small computer with a DAC by the speakers, for TIDALfast on other devices to control. It streams from TIDAL with its own login, so the device that sent it a queue can sleep or close, and only commands and statuses go over the network, never audio or tokens. It has no window, renderer or fonts. `src/playback` runs its queue, as it does the app's ([Playback](playback.md)).

`./build.py` builds it next to the app, as `build/tidalfast-server`.

## Running it

```
tidalfast-server login                       # once
tidalfast-server run -listen=0.0.0.0:7700 -name="Living room"
```

`login` is TIDAL's PKCE login, the one with hi-res: it prints an address to open in a browser on any device, and reads back the address of the "Oops" page TIDAL sends the browser to. Over SSH that's a copy and a paste. The tokens go to `session.json` in the state folder, a 0700 folder and a 0600 file: `$XDG_STATE_HOME/tidalfast-server` (or `~/.local/state/tidalfast-server`) on Linux, `~/Library/Application Support/tidalfast-server` on macOS, `%LOCALAPPDATA%\tidalfast-server` on Windows, or `-state=DIR`. The server writes the file again whenever TIDAL refreshes the tokens, since it may hand out a new refresh token each time.

`run` flags:

- `-listen=ADDR:PORT`: 127.0.0.1:7700 by default. Pass 0.0.0.0:7700 for other devices to reach it. Until pairing exists, anyone who reaches the port can control playback, though no login ever goes over it.
- `-name=NAME`: what TIDALfast shows for it. By default `TIDALFAST_SERVER_NAME`, `COMPUTERNAME`, `HOSTNAME`, then `/etc/hostname` on Linux.
- `-volume=0..1`: the starting volume, 1 by default.
- `-fake`: sine tones for any track id, without a login.
- `-null`: play to the null device, which keeps real time and reaches no speaker. `TIDALFAST_AUDIO_NULL=1` does the same, and `TIDALFAST_AUDIO_CAPTURE` records what reaches the device, as for the app.
- `-api=URL`: debug builds only, and only a URL on this machine: send every request and the login to `tests/mock_tidal`.

SIGINT and SIGTERM stop it cleanly. The output is the system's default, through its mixer. Bit-perfect output isn't offered yet.

## Protocol

One JSON object per line over TCP, both ways, described in full at the top of `src/server/protocol.odin`. A client sends `play` with the whole queue (TIDAL ids with the title, artist, album, cover and length it shows), the index to start at, the position and whether to start paused. Then `pause`, `resume`, `toggle`, `next`, `previous`, `seek`, `volume`, `shuffle`, `repeat` and `stop`. The server answers a connection with a `hello` naming itself, and sends every client a `status` when what it plays changes: the state, the current item and its track, the position, the length, the volume, shuffle and repeat, and the message for a track that didn't play.

A status carries the position when it was sent and `advancing`, true while the track's audio plays. A client moves its progress bar on by itself from when the status arrived, so no status goes out only because time passed and an idle server sleeps. `advancing` stays false while a stream resolves, when the player plays silence in the track's place.

A line the server can't read changes nothing and gets an `error` line back, a line over 16 MB closes the connection, and a client that doesn't take a status within 2 s is closed.

## Threads

The main loop owns the engine, the queue and the client list. An accept thread takes connections, a thread per client reads its lines into commands, and a worker resolves streams with `tidal.resolve_stream_flac`, HI_RES_LOSSLESS and then LOSSLESS. While TIDAL rate-limits the login the worker waits for the backoff to end, so the queue doesn't fail track by track. All of them, and the player, wake the main loop through one futex, `wake_gen`, which it sleeps on otherwise. With nothing playing the server uses no CPU.

Logs follow the app's rule ([Playback](playback.md#getting-a-stream)): error kinds and HTTP status through `tidal.error_summary`, never tokens, stream URLs or server text. What TIDAL said about a track that didn't play goes to clients in the status message, as the app shows it in the player bar.

## Tests

`tests/server_test.odin` runs a server in the test's process on a free loopback port and talks to it over TCP. It plays a fake queue through every command, with a second client seeing the same status. It also logs in to the test HTTP mock, resolves a FLAC stream, skips a track TIDAL won't play with a message naming it, and checks that the status gives the file's own length. Command parsing and the JSON strings are tested on their own.

To try the whole binary, start `tests/mock_tidal`, run `tidalfast-server login -api=http://127.0.0.1:<port> -state=/tmp/state` with `TIDALFAST_PKCE_REDIRECT` set to where the mock's `/authorize` redirects, then `run` with the same `-api`, `-state` and `-null`, and send it lines with `nc` or a script. The mock's hi-res album, tracks 900101 to 900103, plays a 16/44.1 track and two 24/96 DASH tracks gaplessly.

## Not done yet

- Discovery over mDNS (`_tidalfast._tcp`), and adding a server by address in the app.
- Pairing, so only paired devices can control the server, and handing it the app's login.
- The app's device picker and moving playback between devices.
- Bit-perfect output, an ALSA output for systems without PipeWire, and a systemd unit.
