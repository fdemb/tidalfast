# tidalfast-server

`tidalfast-server` plays TIDAL on a machine without a screen, such as a small computer with a DAC by the speakers, for TIDALfast on other devices to control. It streams from TIDAL with its own login, so the device that sent it a queue can sleep or close. Only commands and statuses go over the network, encrypted and between paired devices, and never audio or tokens. It has no window, renderer or fonts. `src/playback` runs its queue, as it does the app's ([Playback](playback.md)).

`./build.py` builds it next to the app, as `build/tidalfast-server`.

## Running it

```
tidalfast-server run -name="Living room"
tidalfast-server pair                        # in another terminal, once per device
```

Pick the server in the app's device menu while `pair` runs, and compare the codes. The app then offers to log the server in to TIDAL.

The other commands work on the server that runs with the same state folder, from the same machine and user:

- `pair` lets one device pair ([Pairing](#pairing)).
- `clients` lists the paired devices with their ids, and `forget ID` takes one off the list and hangs up on it.
- `login` logs in to TIDAL without the app, and `logout` deletes the login. Both work without a running server too.

They connect to the server as a client with the server's own key, which only someone who can read the state folder has. `run` writes its address to `address` in that folder for them, and removes it when it stops.

The state folder is `$XDG_STATE_HOME/tidalfast-server` (or `~/.local/state/tidalfast-server`) on Linux, `~/Library/Application Support/tidalfast-server` on macOS, `%LOCALAPPDATA%\tidalfast-server` on Windows, or `-state=DIR`. The folder is 0700 and its files 0600: `identity` is the server's private key, `clients.json` the paired devices with their public keys, and `session.json` the TIDAL login. Copying `identity` copies the server's identity. The server refuses to start with a damaged `identity` or `clients.json` instead of replacing it, since a new key ends every pairing.

`run` flags:

- `-listen=ADDR:PORT`: 0.0.0.0:7700 by default, the whole network, since a paired device is all that can use it ([What pairing protects](#what-pairing-protects)). With 127.0.0.1:7700 only this machine reaches it.
- `-name=NAME`: what TIDALfast shows for it. By default `TIDALFAST_SERVER_NAME`, `COMPUTERNAME`, `HOSTNAME`, then `/etc/hostname` on Linux.
- `-no-announce`: don't tell the network about the server over mDNS (below).
- `-volume=0..1`: the starting volume, 1 by default.
- `-fake`: sine tones for any track id, without a login.
- `-null`: play to the null device, which keeps real time and reaches no speaker. `TIDALFAST_AUDIO_NULL=1` does the same, and `TIDALFAST_AUDIO_CAPTURE` records what reaches the device, as for the app.
- `-api=URL`: debug builds only, and only a URL on this machine: send every request and the login to `tests/mock_tidal`.

SIGINT and SIGTERM stop it cleanly. The output is the system's default, through its mixer. Bit-perfect output isn't offered yet.

## Announcing

A server that listens on an address other devices can reach, as it does by default, announces itself as `_tidalfast._tcp`, with its name, port, protocol version and id, so the app's device menu shows it. The id is made from the server's public key. The server takes the announcement back when it stops. One that listens on 127.0.0.1 announces nothing, and nor does one run with `-no-announce`. An announcement that fails only logs a warning, and the app can still add the server by address. [Devices](devices.md#finding-servers) has how the search works on each OS.

## Pairing

`tidalfast-server pair` opens a window on the running server for 10 minutes. The app that connects gets a 6-digit code, and so does the terminal. The user compares them and says yes on both sides, and each side then keeps the other's public key. The window closes after one pairing. A command was chosen over a window that opens by itself, since the person at the terminal is who proves that the device may use the server, and it's the natural place to show the code on a machine without a screen.

The code comes from the hash of the Noise handshake and a random nonce from each side (`src/channel/pairing.odin`). A code from the hash alone would be too weak: someone in between runs a handshake with each side, and could try keys until the two hashes gave the same 6 digits, about a million tries. So the server first sends a hash of its nonce, then the client its nonce, then the server its own. Nobody can choose a value after seeing the others, and someone in between has one guess in a million for each attempt.

The server allows 5 attempts in 5 minutes for all devices together, 2 minutes to compare a code, and 4 devices waiting at once. A successful pairing starts the count again. It keeps 64 paired devices at most.

A paired device can do everything the protocol has, logging the server in and out included. There are no lesser rights.

## The TIDAL login

The server has a login of its own, from TIDAL's PKCE login, the one with hi-res. There are two ways to give it one:

- **From the app.** "Log in with TIDAL" in the device's dialog asks the server for a login page. The server makes the PKCE verifier and keeps it. The app checks that the address is TIDAL's, opens it in the browser, and sends the address of the "Oops" page TIDAL ends on back through the encrypted channel. The server trades the code in it for tokens.
- **From the terminal.** `tidalfast-server login` prints the address to open in a browser on any device, and reads back the address of the "Oops" page. Over SSH that's a copy and a paste.

The app never sends its own tokens. TIDAL may hand out a new refresh token at each refresh and stop taking the old one. If the app and the server held the same one, the first to refresh could log the other out, on some later day and for no visible reason. Two logins refresh apart from each other, at the cost of one more trip to the browser.

The server writes `session.json` again whenever TIDAL refreshes the tokens, the refresh while it starts included. That write makes no request, so a rate limit or a bad network can't lose the new token (`src/server/login.odin`).

"Log it out" in the app and `tidalfast-server logout` delete the login. TIDAL still lists it under the account until the user removes it there.

The server runs and takes connections without a login, so it can be paired first. A track then waits, and the status says why. If TIDAL can't be reached at the start, as on a machine that boots before its network, the server tries again after 1 s, then 2 s, and so on up to 60 s.

## What pairing protects

Every connection from another machine is a Noise XX channel (`Noise_XX_25519_ChaChaPoly_BLAKE2s`, `src/channel`), and all but pairing needs a key the server has pinned. With that, someone else on the network can't:

- control playback, or read the queue, the statuses, the account's name or the login page's address
- change, replay or reorder what's sent, since that closes the connection
- pretend to be the server to a paired app, or the app to the server. The app shows that the identity changed and doesn't connect
- pair without someone at the server's terminal saying yes

What it doesn't protect against:

- **Traffic itself.** Someone on the network can see that the two talk, when and how much. The server's name, address and id go out in the announcement for everyone.
- **Being kept out.** Anyone who reaches the port can fill the 32 connections, or the pairing attempts while the window is open.
- **False announcements.** mDNS has no proof of who sends it. A false one can give a saved device a wrong address. The connection then fails at the key, and the device can't be reached until the right announcement comes back.
- **A code nobody compares.** Someone in between shows two different codes. Pressing "They match" without looking lets them in.
- **The server's own machine.** Any program there can control playback through protocol 1 on loopback, but can't log the server in or out. Something that forwards a port to loopback, such as a reverse proxy, opens that to whoever reaches it. Whoever can read the state folder has the server's identity and its TIDAL login.
- **A device that's lost.** It stays paired until `tidalfast-server forget`. Forgetting the server in the app only removes the app's half.

## Protocol

One JSON object per line, both ways, described in full at the top of `src/server/protocol.odin`. Protocol 2 is encrypted: the client starts with the Noise handshake, whose prologue has the version, and the lines go in frames of a 2-byte length and the ciphertext. The server sends a `hello` that says whether the client is paired. One that isn't can only pair. One that is says hello itself, `{"cmd":"hello","protocol":2}`, and then sends commands.

Protocol 1 is the same lines in the clear, for scripts and tests on the server's own machine. The server takes it only from a loopback address, and only for playback. Anyone else who tries gets a `hello` with protocol 2 and an error that says to update, which an app from before pairing shows. The first line has to be `{"cmd":"hello","protocol":1}`, and anything else closes the connection. That keeps web pages out: a page can make a browser on the same machine send an HTTP request to a loopback port, with commands as its body.

A client sends `play` with the whole queue (TIDAL ids with the title, artists, album, cover and length it shows), the index to start at, the position and whether to start paused. A client that moves a queue that's already shuffled also sends its play order. Then `pause`, `resume`, `toggle`, `next`, `previous`, `seek`, `volume`, `shuffle`, `repeat` and `stop`. Once the client has said hello it gets a `status`, and another when what the server plays changes: the state, the current item and its track, the position, the length, the volume, shuffle and repeat, and the message for a track that didn't play. A paired client also gets a `login` line, which says whose TIDAL login the server has.

A status carries the position when it was sent and `advancing`, true while the track's audio reaches the device. A client moves its progress bar on by itself from when the status arrived, so no status goes out only because time passed and an idle server sleeps. When a track is playing and doesn't advance, `waiting` says why in one of a few fixed texts: the server is asking TIDAL for the stream, TIDAL can't be reached, has a fault or asked it to slow down, the login couldn't be renewed, or the audio hasn't arrived. After the audio has run dry, `advancing` stays false until it has played for a second without a gap (`STARVED_HOLD`), so a network slower than the stream brings a status or two a second and not one for each gap.

A line that isn't a command, or has a field missing, of the wrong type or out of range, changes nothing and gets an `error` line back. It says what was wrong in the server's own words and never repeats the line. A command can have an `id`. Its error then has the same id, and if it worked the client gets an `ok` with it. A status always follows the `ok`, even when nothing changed, so a client that shows a command's result at once can ignore the statuses that come before the `ok`. A line over 16 MB closes the connection, and JSON nested deeper than 16 levels is refused. A slow client gets only the latest status, and one that takes nothing for 2 s is closed.

### The queue

Every status has the queue's `generation`, which goes up whenever the items or their play order change. A new process starts from a random one, so a client can't mistake a restarted server's queue for the one it knew. `queue` fetches the items in pages of up to 500 (or 128 KB), in play order, each with its index in the list. So one sequence of pages gives both the list and the order shuffle made, and a client that only shows what's next asks for the page from the status's `place`. The items have every field `play` takes, so the app can take playback back with them.

`play_index`, `insert` and `remove` name the generation the client saw, and get an error with `"stale":true` if the queue has changed since. The client then fetches it again. None of them restarts the current track unless it's the one removed. `insert` takes an index, or `next` to play its items right after the current one with shuffle on or off. The `ok` for an edit has the new generation, so a client can send the next edit without waiting for a status. The rules for the edges, such as removing the current track, are in the protocol comment. An edit copies the queue into a new arena, which keeps removed items from staying in memory. The queue holds at most 100,000 items.

### Connections

The server takes 32 connections, those that haven't said hello included, and answers any more with an error. A connection that hasn't said hello after 10 s, or whose first line passes 4 KB, is closed with one too. Every 30 s the server sends each client a `ping`, which the client answers with `pong`, and closes one it has heard nothing from for 75 s. A client that hears nothing for that long can take the server to be gone, and it can send a `ping` of its own to know sooner. TCP's keepalive isn't used: its default is 2 hours, the calls to shorten it differ on every OS, and it says nothing while data waits to be delivered.

To try it by hand on the server's machine, keep the connection open after the hello:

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

`tests/noise_vectors_test.odin` checks the Noise code against published test vectors, message by message. `tests/channel_test.odin` runs the channel over real sockets, with changed, replayed, reordered and cut frames and a wrong static key. `tests/pair_test.odin` pairs with a real server, turns codes down, runs out of attempts, tries commands unpaired, comes back under another key, forgets clients, and gives the server a login from a client.

To try the whole binary, start `tests/mock_tidal`, run `tidalfast-server login -api=http://127.0.0.1:<port> -state=/tmp/state` with `TIDALFAST_PKCE_REDIRECT` set to where the mock's `/authorize` redirects, then `run` with the same `-api`, `-state` and `-null`, and send it lines with `nc` or a script, the hello first. The mock's hi-res album, tracks 900101 to 900103, plays a 16/44.1 track and two 24/96 DASH tracks gaplessly.

## Not done yet

- Taking the server off TIDAL's own list of devices when it's logged out.
- Fewer rights for some paired devices, such as playback only.
- Moving items within the queue. Removing and inserting them does it for any but the current track.
- A download that breaks off halfway for longer than the player's own retries still ends the track and moves on to the next.
- A login TIDAL has revoked fails every track in the queue in turn.
- Bit-perfect output, an ALSA output for systems without PipeWire, and a systemd unit.
