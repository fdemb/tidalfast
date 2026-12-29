package app

// Playing on another device: a tidalfast-server on the network, spoken to
// through src/remote. While one plays, this computer's player is silent and
// the player bar, the media keys and the menus control the server. The
// procedures in player.odin send each call here then.
//
// The server has the queue. Playback keeps a copy of it, the mirror, in the
// same arrays the local queue uses, so the lists, menus and the queue's file
// go on as before. Every status names the queue's generation, and one the
// mirror doesn't have means someone changed the queue, so it's fetched
// again. The mirror has only items that can play, unlike a list, where rows
// are blank until their page comes.
//
// A command shows at once and the next status corrects it. src/remote holds
// back statuses from before a command, so nothing jumps back and forth.
//
// Moving playback goes in steps (Switch), so the old device plays on until
// the new one has answered, and takes over again if it fails. Everything
// here runs on the UI thread, at the start of a frame (remote_update), where
// nothing borrows the queue's strings. The network is on src/remote's
// threads.

import "base:runtime"
import "core:log"
import "core:strings"
import "core:time"

import "../audio"
import "../channel"
import "../playback"
import "../remote"

// Positions go to the server in seconds, and the engine wants samples. It
// scales these once it knows the track's rate.
REMOTE_RATE :: 44100

// Device is a server as the settings remember it.
Device :: struct {
	name:    Small,
	address: Small, // host:port
	id:      Small, // made from its key, "" until we've heard it
	key:     channel.Key, // its public key, from pairing; zero if we aren't paired
	login:   Device_Login, // its TIDAL login, as it last said
	account: Small, // and whose that is
}

Device_Login :: enum u8 {
	Unknown,
	None,
	In,
	Fake,
}

// Device_Pick is a choice in the device menu, for the next frame's start.
Device_Pick :: union {
	This_Computer,
	Device,
}

This_Computer :: struct {}

Switch_Step :: enum u8 {
	None,
	Connecting, // to the new device
	Fetching, // the old device's queue
	Sending, // the queue to the new one, with the old one paused
}

// Switch is playback on its way to another device, or to this computer
// when client is nil.
Switch :: struct {
	step:        Switch_Step,
	since:       time.Tick,
	client:      ^remote.Client,
	device:      Device,
	status:      ^remote.Status, // the new device's latest
	play:        i64, // the play command's id
	was_playing: bool, // the old device was, before Sending paused it
	position:    f64,
	queue_gen:   u32, // the queue that was sent
	loaded:      int, // and how much of its list was in it
}

Remote_Edit_Kind :: enum u8 {
	Next,
	Last,
	Remove,
}

// Remote_Edit is a change to the server's queue, waiting its turn.
Remote_Edit :: struct {
	kind:  Remote_Edit_Kind,
	item:  ^remote.Queue, // the one item to add
	track: i64, // to remove
	at:    int, // where it was
	tries: int,
}

MAX_EDIT_TRIES :: 3
MAX_REMOTE_EDITS :: 64

Remote :: struct {
	client:        ^remote.Client, // of the device that plays, nil for this computer
	device:        Device,
	online:        bool,

	// What plays there, from the last status and what the user did since.
	status:        ^remote.Status, // the last one, nil until one came
	state:         remote.Play_State,
	track:         i64, // its id there, 0 for none
	item:          Queue_Item, // the track, borrowed from status, for when the mirror doesn't have it
	item_artists:  [remote.MAX_ARTISTS]Artist_Ref,
	position:      f64, // seconds, at came
	came:          time.Tick,
	advancing:     bool,
	duration:      f64,
	volume:        f32,
	volume_unmute: f32, // what Unmute goes back to
	shuffle:       bool,
	repeat:        audio.Repeat,
	waiting:       Small, // why a playing track doesn't advance
	waiting_since: time.Tick,
	jumps:         u64, // goes up when the position does, for Now Playing

	generation:    u64, // the server's queue's
	mirror:        u64, // the one the mirror is a copy of, 0 for none
	fetching:      bool,
	unfetchable:   u64, // the generation that couldn't be fetched
	own_change:    bool, // the next queue fetched differs by our own edit

	// Commands without an answer yet.
	play:          i64,
	volume_id:     i64,
	volume_sent:   f32,
	edit:          i64,
	edit_follows:  bool, // edit is a list's rows and not edits[0]
	edits:         [dynamic]Remote_Edit, // heap

	// The queue is a list whose pages are still coming (queue_list), and
	// follow_loaded of its rows have been looked at.
	following:     bool,
	follow_loaded: int,

	sw:            Switch,
	pick:          Device_Pick,
	error:         Small,
	error_until:   f64,
	devices:       Devices,
	pair:          Pair,
	why:           remote.Why, // why client stopped trying to connect, None while it tries
	changed:       Small, // the id of a device that had another key
}

remote_on :: proc(s: ^State) -> bool {
	return s.remote.client != nil
}

// remote_update runs at the start of a frame.
remote_update :: proc(s: ^State) {
	r := &s.remote
	if r.error.len > 0 && s.ui.time >= r.error_until {
		r.error = {}
	}
	pair_update(s)
	if pick := r.pick; pick != nil {
		// The key comes from the Keychain the first time.
		_, away := pick.(Device)
		if !away || device_key_ready(&s.data) {
			r.pick = nil
			switch_start(s, pick)
		}
	}
	if r.client != nil {
		active_take(s)
	}
	if r.sw.step != .None {
		switch_run(s)
	}
	if r.client != nil {
		remote_run(s)
	}
	devices_update(s)
}

// remote_close hangs up. The server plays on.
remote_close :: proc(s: ^State) {
	r := &s.remote
	switch_end(s)
	if r.client != nil {
		remote.close(r.client)
	}
	remote_forget(r)
	r.pick = nil
}

// remote_forget clears everything about the device that played, whose
// client is closed or somebody else's by now.
@(private = "file")
remote_forget :: proc(r: ^Remote) {
	remote.status_free(r.status)
	edits_drop(r)
	delete(r.edits)
	r^ = {
		sw          = r.sw,
		pick        = r.pick,
		error       = r.error,
		error_until = r.error_until,
		devices     = r.devices,
		pair        = r.pair,
		changed     = r.changed,
	}
}

@(private = "file")
edits_drop :: proc(r: ^Remote) {
	for e in r.edits {
		remote.queue_free(e.item)
	}
	clear(&r.edits)
}

@(private = "file")
edit_pop :: proc(r: ^Remote) {
	if len(r.edits) > 0 {
		remote.queue_free(r.edits[0].item)
		ordered_remove(&r.edits, 0)
	}
}

remote_error :: proc(s: ^State, text: string) {
	r := &s.remote
	r.error = small(text)
	r.error_until = s.ui.time + TOAST_SECONDS + 1
	log.warnf("app: %s", text)
}

// The device that plays.

@(private = "file")
active_take :: proc(s: ^State) {
	r := &s.remote
	pb := &s.playback
	events, st := remote.take(r.client)
	for event in events {
		switch e in event {
		case remote.Online:
			r.online, r.why = true, .None
			// It may be another run of the server, with a queue of its own.
			r.mirror, r.unfetchable = 0, 0
			device_met(s, &r.device, e)
			log.infof("app: connected to \"%s\"", small_str(&r.device.name))
		case remote.Offline:
			if r.online {
				reason := e.reason
				log.warnf("app: lost \"%s\": %s", small_str(&r.device.name), small_str(&reason))
			}
			r.online, r.fetching = false, false
			r.play, r.volume_id, r.edit = 0, 0, 0
			if e.final && r.why == .None {
				r.why = e.why
				device_trouble(s, r.device, e.why)
			}
			if len(r.edits) > 0 {
				edits_drop(r)
				remote_error(s, cat("The connection to ", small_str(&r.device.name), " was lost, so its queue may not have changed."))
			}
		case remote.Answer:
			answer_take(s, e)
		case ^remote.Queue:
			// A play sent since replaces the queue this is a copy of.
			if r.play == 0 {
				mirror_take(s, e)
			}
			r.fetching = false
			remote.queue_free(e)
		case remote.Login:
			device_login(s, &r.device, e)
		case remote.Pair_Waiting, remote.Pair_Code, remote.Paired:
		case remote.Login_Url:
			remote.event_free(event)
		}
	}
	if st != nil {
		remote_status(s, st)
	}
	pb.paused = r.state != .Playing
}

@(private = "file")
answer_take :: proc(s: ^State, a: remote.Answer) {
	r := &s.remote
	a := a
	switch a.id {
	case 0:
		r.fetching = false
		r.unfetchable = r.generation
		remote_error(s, cat("Couldn't get the queue from ", small_str(&r.device.name), ". ", small_str(&a.message)))
		return
	case r.play:
		r.play = 0
		if a.failed {
			r.mirror = 0
			remote_error(s, cat(small_str(&r.device.name), " couldn't play that. ", small_str(&a.message)))
			return
		}
		r.mirror, r.generation = a.generation, a.generation
		return
	case r.volume_id:
		r.volume_id = 0
		if !a.failed && r.volume != r.volume_sent {
			volume_send(r)
		}
		return
	case r.edit:
		r.edit = 0
		switch {
		case !a.failed:
			// Its queue is fetched again rather than changed the same way
			// here: only the server knows which track was playing, and so
			// where the new ones went.
			r.generation = a.generation
			r.own_change = true
			if !r.edit_follows {
				edit_pop(r)
			}
		case a.stale:
			r.mirror = 0
			if r.edit_follows {
				return
			}
			r.edits[0].tries += 1
			if r.edits[0].tries >= MAX_EDIT_TRIES {
				edit_pop(r)
				remote_error(s, cat("The queue on ", small_str(&r.device.name), " kept changing. Try again."))
			}
		case r.edit_follows:
			r.following = false
			remote_error(s, small_str(&a.message))
		case:
			edit_pop(r)
			remote_error(s, small_str(&a.message))
		}
		return
	}
	if a.failed {
		remote_error(s, small_str(&a.message))
	}
}

// remote_status takes over st, the server's latest status.
@(private = "file")
remote_status :: proc(s: ^State, st: ^remote.Status) {
	r := &s.remote
	pb := &s.playback
	now := time.tick_now()
	expected := remote.position(r.position, r.came, r.advancing, r.duration, now)
	actual := remote.position(st.position, st.came, st.advancing, st.duration, now)
	if abs(actual - expected) > 1 {
		r.jumps += 1
	}
	remote.status_free(r.status)
	r.status = st
	r.state = st.state
	r.position, r.came, r.advancing, r.duration = st.position, st.came, st.advancing, st.duration
	r.shuffle, r.repeat = st.shuffle, st.repeat
	if r.volume_id == 0 {
		r.volume = st.volume
	}
	if r.waiting != st.waiting {
		r.waiting, r.waiting_since = st.waiting, st.came
	}
	pb.message = st.message
	if r.play == 0 {
		r.generation = st.generation
	}
	r.item = queue_item_of(st.track, r.item_artists[:])
	mirror_locate(s)
	if st.track.id != r.track {
		r.track = st.track.id
		track_changed(s)
	}
}

// mirror_locate points the queue's index at the track of the last status,
// or at -1 when the mirror doesn't have it.
@(private = "file")
mirror_locate :: proc(s: ^State) {
	r := &s.remote
	pb := &s.playback
	if r.status == nil {
		return
	}
	id := r.status.track.id
	at := r.status.index
	if r.mirror == r.status.generation && wire_id(pb, at) == id && id != 0 {
		pb.index = at
		return
	}
	if id != 0 && wire_id(pb, pb.index) == id {
		return
	}
	pb.index = -1
	for i in 0 ..< len(pb.entries) {
		if id != 0 && wire_id(pb, i) == id {
			pb.index = i
			return
		}
	}
}

// track_changed gives the current track a new serial, which its cover for
// Now Playing goes by, and asks for the cover.
@(private = "file")
track_changed :: proc(s: ^State) {
	r := &s.remote
	pb := &s.playback
	pb.serial += 1
	pb.cur = {serial = pb.serial, item = pb.index, track = r.track}
	pb.next = {}
	if item := playback_item(s); item != nil {
		artwork_push(s, &pb.cur, item)
	}
}

// remote_run sends what waits for the mirror to be a copy of the queue the
// server has now.
@(private = "file")
remote_run :: proc(s: ^State) {
	r := &s.remote
	if !r.online || r.play != 0 || r.edit != 0 || r.generation == 0 {
		return
	}
	if r.mirror != r.generation {
		if !r.fetching && r.unfetchable != r.generation {
			r.fetching = remote.fetch_queue(r.client)
		}
		return
	}
	if len(r.edits) > 0 {
		edit_send(s)
	} else if r.following {
		follow_send(s)
	}
}

@(private = "file")
edit_send :: proc(s: ^State) {
	r := &s.remote
	pb := &s.playback
	e := r.edits[0]
	r.edit_follows = false
	switch e.kind {
	case .Next, .Last:
		q := remote.queue_new(1)
		if q == nil {
			edit_pop(r)
			return
		}
		remote.queue_set(q, 0, e.item.items[0])
		at: Maybe(int)
		if e.kind == .Last {
			at = len(pb.entries)
		}
		r.edit = remote.insert(r.client, q, r.mirror, at)
	case .Remove:
		at := -1
		if wire_id(pb, e.at) == e.track {
			at = e.at
		} else {
			for i in 0 ..< len(pb.entries) {
				if wire_id(pb, i) == e.track {
					at = i
					break
				}
			}
		}
		if at < 0 {
			edit_pop(r) // somebody else took it out
			return
		}
		r.edit = remote.remove(r.client, r.mirror, at)
	}
}

// follow_send adds rows of the list the queue came from that have loaded
// since. The mirror has the rows sent so far in the list's order, so going
// through both side by side finds the first run of rows it lacks. To send a
// long list in few commands, it waits until twice as many have loaded or the
// list is done.
@(private = "file")
follow_send :: proc(s: ^State) {
	r := &s.remote
	pb := &s.playback
	v := queue_list(&s.data)
	if v == nil {
		r.following = false
		return
	}
	done := !view_filling(v)
	if v.loaded_rows == r.follow_loaded || (!done && v.loaded_rows < 2 * r.follow_loaded) {
		r.following = !done || v.loaded_rows != r.follow_loaded
		return
	}
	at := 0 // in the mirror
	missing := make([dynamic]int, context.temp_allocator)
	for i in 0 ..< v.count {
		row := list_row(v, i)
		if row == nil || row.id == 0 {
			continue
		}
		if at < len(pb.entries) && pb.entries[at].id == row.id {
			if len(missing) > 0 {
				break
			}
			at += 1
			continue
		}
		append(&missing, i)
	}
	if len(missing) == 0 {
		r.follow_loaded = v.loaded_rows
		r.following = !done
		return
	}
	q := remote.queue_new(len(missing))
	if q == nil {
		r.following = false
		return
	}
	names: [remote.MAX_ARTISTS]remote.Artist
	for i, k in missing {
		remote.queue_set(q, k, wire_row(s, v, i, names[:]))
	}
	r.edit = remote.insert(r.client, q, r.mirror, at)
	r.edit_follows = true
}

// mirror_take makes the mirror a copy of q. The queue still counts as the
// list it came from when it has the same tracks, or our own edit is all
// that changed.
@(private = "file")
mirror_take :: proc(s: ^State, q: ^remote.Queue) {
	r := &s.remote
	pb := &s.playback
	same := len(q.items) == len(pb.entries)
	for i := 0; same && i < len(q.items); i += 1 {
		same = q.items[i].id == wire_id(pb, i)
	}
	if !same && !r.own_change {
		pb.list_key = 0
		pb.origin = {}
		r.following = false
	}
	r.own_change = false
	r.mirror = q.generation
	r.generation = max(r.generation, q.generation)
	if !same {
		a := queue_reset(pb, len(q.items))
		pb.fake = s.data.fake
		names: [remote.MAX_ARTISTS]Artist_Ref
		for it, i in q.items {
			item := queue_item_of(it, names[:])
			row := Row {
				title    = item.title,
				artist   = item.artist,
				album    = item.album,
				cover    = item.cover,
				seconds  = item.seconds,
				id       = it.id,
				album_id = item.album_id,
				artists  = item.artists,
				track    = it.track_num,
			}
			queue_fill(pb, i, &row, a)
			if pb.fake {
				pb.items[i].row = item.row
				pb.entries[i].id = -i64(i + 1)
			}
		}
		pb.loaded = len(q.items)
		pb.queue_gen += 1
		pb.index = -1
	}
	copy(pb.order, q.order)
	mirror_locate(s)
	pb.cur.item = pb.index
}

// Between the queue and the protocol.

// wire_id is queue item i's id for a server, 0 for one that isn't there or
// can't play. The fake data has no ids, so its tracks go by row.
wire_id :: proc(pb: ^Playback, i: int) -> i64 {
	if i < 0 || i >= len(pb.entries) || pb.entries[i].id == 0 {
		return 0
	}
	return i64(pb.items[i].row) + 1 if pb.fake else pb.entries[i].id
}

@(private = "file")
wire_artists :: proc(joined: string, refs: []Artist_Ref, out: []remote.Artist) -> []remote.Artist {
	n := min(len(refs), len(out))
	for ref, i in refs[:n] {
		out[i] = {ref.id, artist_name(joined, ref)}
	}
	return out[:n]
}

@(private = "file")
wire_item :: proc(pb: ^Playback, i: int, names: []remote.Artist) -> remote.Item {
	it := &pb.items[i]
	return {
		id        = wire_id(pb, i),
		title     = it.title,
		artist    = it.artist,
		album     = it.album,
		cover     = it.cover,
		seconds   = it.seconds,
		album_id  = it.album_id,
		track_num = pb.entries[i].track_num,
		artists   = wire_artists(it.artist, it.artists, names),
	}
}

// wire_row is row i of v, or of the open list with the fake data.
@(private = "file")
wire_row :: proc(s: ^State, v: ^Track_View, i: int, names: []remote.Artist) -> remote.Item {
	row := view_row(s, i) if s.data.fake else list_row(v, i)
	if row == nil {
		return {}
	}
	return {
		id        = i64(fake_row_index(s, i)) + 1 if s.data.fake else row.id,
		title     = row.title,
		artist    = row.artist,
		album     = row.album,
		cover     = row.cover,
		seconds   = row.seconds,
		album_id  = row.album_id,
		track_num = row.track,
		artists   = wire_artists(row.artist, row.artists, names),
	}
}

// queue_item_of is a server's item as the queue has them, with its strings
// and its artists in refs. An artist whose name isn't in the artist line, as
// another client may send it, leaves the line without links.
@(private = "file")
queue_item_of :: proc(it: remote.Item, refs: []Artist_Ref) -> Queue_Item {
	n, from := 0, 0
	for a in it.artists {
		at := strings.index(it.artist[from:], a.name)
		if at < 0 || a.name == "" || n == len(refs) {
			n = 0
			break
		}
		refs[n] = {a.id, i32(from + at), i32(from + at + len(a.name))}
		from += at + len(a.name)
		n += 1
	}
	return {
		title    = it.title,
		artist   = it.artist,
		album    = it.album,
		cover    = it.cover,
		seconds  = it.seconds,
		album_id = it.album_id,
		artists  = refs[:n],
		row      = int(max(it.id - 1, 0)),
	}
}

// queue_wire is the queue for a server, without the items it couldn't play,
// and where item index is in it. nil when that's one of those.
@(private = "file")
queue_wire :: proc(pb: ^Playback, index: int) -> (q: ^remote.Queue, at: int) {
	if wire_id(pb, index) == 0 {
		return nil, 0
	}
	n := 0
	moved := make([]int, len(pb.entries), context.temp_allocator)
	for &m, i in moved {
		m = -1
		if wire_id(pb, i) != 0 {
			m = n
			n += 1
		}
	}
	q = remote.queue_new(n, ordered = true)
	if q == nil {
		return nil, 0
	}
	names: [remote.MAX_ARTISTS]remote.Artist
	for m, i in moved {
		if m >= 0 {
			remote.queue_set(q, m, wire_item(pb, i, names[:]))
		}
	}
	k := 0
	for i in pb.order {
		if moved[i] >= 0 {
			q.order[k] = moved[i]
			k += 1
		}
	}
	return q, moved[index]
}

// queue_compact takes the items a server couldn't play out of the queue, as
// queue_wire does, and returns where item index is then.
@(private = "file")
queue_compact :: proc(pb: ^Playback, index: int) -> int {
	n := 0
	moved := make([]int, len(pb.entries), context.temp_allocator)
	for &m, i in moved {
		m = -1
		if wire_id(pb, i) != 0 {
			m = n
			pb.items[n], pb.entries[n] = pb.items[i], pb.entries[i]
			n += 1
		}
	}
	k := 0
	for i in pb.order {
		if moved[i] >= 0 {
			pb.order[k] = moved[i]
			k += 1
		}
	}
	pb.items, pb.entries, pb.order = pb.items[:n], pb.entries[:n], pb.order[:n]
	return moved[index]
}

// Moving playback.

@(private)
wake_of :: proc(s: ^State) -> proc "c" () {
	return s.data.wake if s.data.wake != nil else proc "c" () {}
}

@(private = "file")
switch_start :: proc(s: ^State, pick: Device_Pick) {
	r := &s.remote
	switch_cancel(s)
	pick := pick
	switch &p in pick {
	case This_Computer:
		if r.client != nil {
			r.unfetchable = 0
			r.sw = {step = .Fetching, since = time.tick_now()}
		}
	case Device:
		if r.client != nil && same_device(&r.device, &p) {
			switch {
			case r.online:
			case r.why != .None:
				pair_trouble(s, r.device, r.why)
			case:
				remote.retry_now(r.client)
			}
			return
		}
		if !device_paired(&p) {
			pair_open(s, p, play = true)
			return
		}
		log.infof("app: connecting to \"%s\"", small_str(&p.name))
		r.sw = {
			step   = .Connecting,
			since  = time.tick_now(),
			device = p,
			client = remote.open(small_str(&p.address), device_options(s, &p)),
		}
	}
}

// device_options connects to a paired device, and to nothing else at its
// address.
@(private = "file")
device_options :: proc(s: ^State, d: ^Device) -> remote.Options {
	return {
		wake = wake_of(s),
		key  = s.data.device_key.key,
		pin  = d.key,
	}
}

// device_trouble opens the dialog about a device that isn't the one we
// paired with, or doesn't know us.
@(private = "file")
device_trouble :: proc(s: ^State, d: Device, why: remote.Why) {
	d := d
	#partial switch why {
	case .Identity_Changed:
		s.remote.changed = d.id
		remote_error(s, cat("The identity of ", device_name(&d), " changed."))
	case .Not_Paired:
		remote_error(s, cat(device_name(&d), " isn't paired with this app any more."))
	case:
		return
	}
	if s.remote.pair.step == .None {
		pair_trouble(s, d, why)
	}
}

// device_adopt connects the device that plays again, after it was paired
// anew.
@(private)
device_adopt :: proc(s: ^State, d: Device) {
	r := &s.remote
	d := d
	if r.client == nil || r.why == .None || r.device.address != d.address {
		return
	}
	remote.close(r.client)
	r.device, r.why, r.online = d, .None, false
	r.mirror, r.fetching = 0, false
	r.client = remote.open(small_str(&d.address), device_options(s, &d))
}

// switch_end forgets the switch, and hangs up on a device it didn't get to.
@(private = "file")
switch_end :: proc(s: ^State) {
	sw := &s.remote.sw
	if sw.client != nil {
		remote.close(sw.client)
	}
	remote.status_free(sw.status)
	sw^ = {}
}

// switch_cancel stops switching and leaves playback where it was.
@(private = "file")
switch_cancel :: proc(s: ^State) {
	sw := &s.remote.sw
	resume := sw.step == .Sending && sw.was_playing
	switch_end(s)
	if resume {
		playback_set_paused(s, false)
	}
}

@(private = "file")
switch_failed :: proc(s: ^State, reason: string) {
	name := s.remote.sw.device.name
	switch_cancel(s)
	remote_error(s, cat("Couldn't play on ", small_str(&name), ". ", reason))
}

@(private = "file")
switch_run :: proc(s: ^State) {
	r := &s.remote
	sw := &r.sw
	if sw.client != nil {
		events, st := remote.take(sw.client)
		over := false
		for event in events {
			switch e in event {
			case remote.Online:
				if !over {
					device_met(s, &sw.device, e)
				}
			case remote.Offline:
				if !over {
					reason, device := e.reason, sw.device
					switch_failed(s, small_str(&reason))
					device_trouble(s, device, e.why)
					over = true
				}
			case remote.Answer:
				if over || e.id != sw.play || sw.play == 0 {
					continue
				}
				if e.failed {
					message := e.message
					switch_failed(s, small_str(&message))
				} else if switch_done(s, e.generation) && st != nil {
					// It came with the answer, so it's from after it.
					remote_status(s, st)
					st = nil
				}
				over = true
			case ^remote.Queue:
				remote.queue_free(e)
			case remote.Login:
				if !over {
					device_login(s, &sw.device, e)
				}
			case remote.Pair_Waiting, remote.Pair_Code, remote.Paired:
			case remote.Login_Url:
				remote.event_free(event)
			}
		}
		if over {
			remote.status_free(st)
			return
		}
		if st != nil {
			remote.status_free(sw.status)
			sw.status = st
		}
	}
	#partial switch sw.step {
	case .Connecting:
		if sw.status == nil {
			return
		}
		if playback_item(s) == nil || (!playback_playing(s) && sw.status.state == .Playing) {
			switch_join(s)
			return
		}
		sw.step = .Fetching
		if r.client == nil {
			switch_send(s)
			return
		}
		r.unfetchable = 0
	case .Fetching:
		// Without a connection the mirror is all there is.
		if r.online && r.state != .Stopped && r.mirror != r.generation {
			if r.unfetchable != r.generation {
				return
			}
			if s.playback.index < 0 {
				switch_cancel(s)
				return
			}
		}
		if sw.client == nil {
			switch_home(s)
		} else {
			switch_send(s)
		}
	}
}

// switch_join shows what the new device already plays, when there's nothing
// here to move to it, or what's here is paused.
@(private = "file")
switch_join :: proc(s: ^State) {
	r := &s.remote
	pb := &s.playback
	log.infof("app: joined \"%s\"", small_str(&r.sw.device.name))
	if r.client != nil {
		remote.close(r.client)
	}
	engine_silence(s)
	queue_reset(pb, 0)
	pb.list_key = 0
	pb.origin = {}
	pb.index = -1
	switch_take(s)
}

// switch_take makes the new device the one that plays.
@(private = "file")
switch_take :: proc(s: ^State) {
	r := &s.remote
	sw := r.sw
	r.sw = {}
	remote_forget(r)
	r.client, r.device, r.online = sw.client, sw.device, true
	r.edits = make([dynamic]Remote_Edit, runtime.heap_allocator())
	s.data.queue_view = view_gen(&s.data)
	if sw.status != nil {
		r.volume_unmute = sw.status.volume
		remote_status(s, sw.status)
	}
}

// engine_silence stops this computer's player and drops its tracks. The
// queue stays.
@(private = "file")
engine_silence :: proc(s: ^State) {
	pb := &s.playback
	entries, order := pb.entries, pb.order
	playback.reset(engine(s))
	pb.entries, pb.order = entries, order
	pb.message = {}
}

// switch_send pauses the old device and sends the queue to the new one.
@(private = "file")
switch_send :: proc(s: ^State) {
	r := &s.remote
	sw := &r.sw
	pb := &s.playback
	if sw.step != .Sending {
		sw.was_playing = playback_playing(s)
	}
	over := r.state == .Ended if r.client != nil else playback.ended(&pb.engine)
	sw.position = 0 if over else playback_position(s)
	q, at := queue_wire(pb, pb.index)
	if q == nil {
		switch_failed(s, "There's no queue to move.")
		return
	}
	if playback_playing(s) {
		playback_set_paused(s, true)
	}
	remote.set_shuffle(sw.client, playback_shuffle(s))
	remote.set_repeat(sw.client, playback_repeat(s))
	sw.play = remote.play(sw.client, q, at, sw.position, !sw.was_playing)
	sw.step = .Sending
	sw.queue_gen, sw.loaded = pb.queue_gen, pb.loaded
}

// switch_done runs once the new device has the queue. It returns false when
// the queue has to go again.
@(private = "file")
switch_done :: proc(s: ^State, generation: u64) -> bool {
	r := &s.remote
	pb := &s.playback
	if pb.queue_gen != r.sw.queue_gen {
		// Something else was played meanwhile.
		r.sw.was_playing = playback_playing(s)
		switch_send(s)
		return false
	}
	shuffle, repeat := playback_shuffle(s), playback_repeat(s)
	position, playing := r.sw.position, r.sw.was_playing
	index := pb.index
	following := r.following
	loaded := r.follow_loaded
	grew := pb.loaded != r.sw.loaded
	if r.client != nil {
		remote.command(r.client, "stop")
		remote.close(r.client)
	} else {
		v := queue_list(&s.data)
		following = !pb.fake && v != nil && (view_filling(v) || v.loaded_rows != r.sw.loaded)
		loaded = r.sw.loaded
		index = queue_compact(pb, index)
		engine_silence(s)
	}
	log.infof("app: moved playback to \"%s\", item %d of %d, %.1f s in", small_str(&r.sw.device.name), index, len(pb.entries), position)
	// What the status says of a track is from before the move.
	volume := r.sw.status.volume if r.sw.status != nil else 1
	remote.status_free(r.sw.status)
	r.sw.status = nil
	view := s.data.queue_view
	switch_take(s)
	r.volume, r.volume_unmute = volume, volume
	r.following, r.follow_loaded = following, loaded
	if following {
		s.data.queue_view = view
	}
	r.shuffle, r.repeat = shuffle, repeat
	r.state = .Playing if playing else .Paused
	r.position, r.came, r.advancing = position, time.tick_now(), playing
	r.generation = generation
	// Rows that came after it was sent aren't in the server's queue.
	r.mirror = 0 if grew else generation
	r.own_change = grew
	pb.index = index
	r.track = wire_id(pb, index)
	r.jumps += 1
	track_changed(s)
	return true
}

// switch_home moves playback to this computer, from where the server is. One
// that can't be reached may play on, so then it comes back paused.
@(private = "file")
switch_home :: proc(s: ^State) {
	r := &s.remote
	pb := &s.playback
	d := &s.data
	online, name := r.online, r.device.name
	paused := !online || r.state != .Playing
	position := 0 if r.state == .Ended else remote_position(s)
	index, nothing := pb.index, r.state == .Stopped
	track := r.track
	following := r.following
	s.settings.shuffle, s.settings.repeat = r.shuffle, r.repeat
	settings_queue(d, settings_to_save(s))
	if online {
		remote.command(r.client, "stop")
	}
	remote_close(s)
	if !online {
		remote_error(s, cat(small_str(&name), " can't be reached. It may still be playing."))
	}
	if nothing || index < 0 {
		playback_stop(s)
		return
	}
	pb.cur, pb.message, pb.paused = {}, {}, false
	e := engine(s)
	e.queue_gen += 1
	v := queue_list(d)
	if following && v != nil {
		// Its rows go where the list has them again, blank ones included.
		key, origin := pb.list_key, pb.origin
		queue_snapshot(s, v)
		pb.list_key, pb.origin = key, origin
		index = 0
		for entry, i in pb.entries {
			if entry.id == track {
				index = i
				break
			}
		}
		playback.reorder(e, {index})
	} else {
		d.queue_view = view_gen(d)
	}
	playback.start(e, index, i64(playback.clean_position(position) * REMOTE_RATE), paused)
	if e.cur.serial != 0 && !e.cur.resolved {
		e.cur.rate = REMOTE_RATE
	}
	log.infof("app: moved playback here from \"%s\", item %d of %d, %.1f s in", small_str(&name), index, len(pb.entries), position)
}

// The controls, for player.odin.

// remote_ready says whether a command can go out. When it can't, the user is
// waiting for the connection, so it's tried again now.
@(private = "file")
remote_ready :: proc(s: ^State) -> bool {
	r := &s.remote
	if !r.online {
		remote.retry_now(r.client)
	}
	return r.online
}

// remote_play_row plays row i of the open list on the server.
remote_play_row :: proc(s: ^State, i: int) {
	r := &s.remote
	pb := &s.playback
	if !remote_ready(s) {
		remote_error(s, cat(small_str(&r.device.name), " isn't connected."))
		return
	}
	v := &s.data.view
	queue_snapshot(s, v)
	pb.list_key = list_key(s)
	pb.origin = queue_origin(s, i)
	pb.queue_gen += 1
	audio.queue_order(pb.order, {i} if r.shuffle else nil, r.shuffle)
	r.following = !pb.fake && view_filling(v)
	r.follow_loaded = v.loaded_rows
	at := queue_compact(pb, i)
	q, _ := queue_wire(pb, at)
	if q == nil {
		return
	}
	edits_drop(r)
	r.edit = 0
	r.play = remote.play(r.client, q, at, 0, false)
	r.own_change = false
	r.mirror = 0
	pb.index = at
	pb.paused = false
	pb.message = {}
	r.state = .Playing
	r.track = wire_id(pb, at)
	r.position, r.came, r.advancing = 0, time.tick_now(), false
	r.duration = 0
	r.waiting = {}
	r.jumps += 1
	track_changed(s)
}

remote_command :: proc(s: ^State, name: string) {
	if remote_ready(s) {
		remote.command(s.remote.client, name)
	}
}

remote_set_paused :: proc(s: ^State, paused: bool) {
	r := &s.remote
	if !remote_ready(s) || r.state == .Stopped {
		return
	}
	remote.command(r.client, "pause" if paused else "resume")
	r.position = remote_position(s)
	r.came = time.tick_now()
	if paused {
		r.advancing = false
		if r.state == .Playing {
			r.state = .Paused
		}
	} else {
		r.advancing = r.state != .Ended
		r.state = .Playing
	}
	s.playback.paused = paused
	r.jumps += 1
}

remote_seek :: proc(s: ^State, seconds: f64) {
	r := &s.remote
	if !remote_ready(s) || r.state == .Stopped {
		return
	}
	remote.seek(r.client, seconds)
	r.position = clamp(seconds, 0, max(playback_duration(s), 0))
	r.came = time.tick_now()
	if r.state == .Ended {
		r.state = .Playing if !s.playback.paused else .Paused
	}
	r.jumps += 1
}

remote_set_shuffle :: proc(s: ^State, on: bool) {
	if remote_ready(s) {
		remote.set_shuffle(s.remote.client, on)
		s.remote.shuffle = on
	}
}

remote_set_repeat :: proc(s: ^State, repeat: audio.Repeat) {
	if remote_ready(s) {
		remote.set_repeat(s.remote.client, repeat)
		s.remote.repeat = repeat
	}
}

// remote_set_volume shows v at once. While the slider moves, one command is
// out at a time, and the latest value goes when it's answered.
remote_set_volume :: proc(s: ^State, v: f32) {
	r := &s.remote
	if !remote_ready(s) {
		return
	}
	r.volume = v
	if r.volume_id == 0 {
		volume_send(r)
	}
}

@(private = "file")
volume_send :: proc(r: ^Remote) {
	r.volume_sent = r.volume
	r.volume_id = remote.set_volume(r.client, r.volume)
}

remote_position :: proc(s: ^State) -> f64 {
	r := &s.remote
	return remote.position(r.position, r.came, r.advancing, playback_duration(s), time.tick_now())
}

// remote_item is the server's current track.
remote_item :: proc(s: ^State) -> ^Queue_Item {
	r := &s.remote
	pb := &s.playback
	switch {
	case r.state == .Stopped:
		return nil
	case pb.index >= 0 && pb.index < len(pb.items):
		return &pb.items[pb.index]
	case r.status != nil && r.status.track.id == r.track:
		return &r.item
	}
	return nil
}

// remote_queue_add queues row i of the open list, right after the current
// track or at the end.
remote_queue_add :: proc(s: ^State, i: int, next: bool) {
	names: [remote.MAX_ARTISTS]remote.Artist
	item := wire_row(s, &s.data.view, i, names[:])
	if item.id == 0 {
		return
	}
	q := remote.queue_new(1)
	if q == nil {
		return
	}
	remote.queue_set(q, 0, item)
	edit_add(s, {kind = .Next if next else .Last, item = q})
}

// remote_queue_remove takes queue item i out.
remote_queue_remove :: proc(s: ^State, i: int) {
	if id := wire_id(&s.playback, i); id != 0 {
		edit_add(s, {kind = .Remove, track = id, at = i})
	}
}

@(private = "file")
edit_add :: proc(s: ^State, e: Remote_Edit) {
	r := &s.remote
	if !remote_ready(s) || len(r.edits) >= MAX_REMOTE_EDITS {
		remote.queue_free(e.item)
		return
	}
	append(&r.edits, e)
	ui_again(s)
}

// ui_again asks for another frame, whose remote_update sends what was just
// queued.
@(private = "file")
ui_again :: proc(s: ^State) {
	wake_of(s)()
}

// remote_line is what the player bar says about the device, and whether it's
// a fault. It returns the seconds until that may change without news from a
// server, 0 for never.
remote_line :: proc(s: ^State) -> (line: string, fault: bool, again: f64) {
	r := &s.remote
	// Over before anyone could read it on most networks.
	SHOW_SWITCH :: 0.4
	SHOW_WAIT :: 1.0
	if r.sw.step != .None && r.sw.client != nil {
		since := time.duration_seconds(time.tick_since(r.sw.since))
		if since >= SHOW_SWITCH {
			return cat("Connecting to ", small_str(&r.sw.device.name), "…"), false, 0
		}
		again = SHOW_SWITCH - since
	}
	if r.client == nil {
		return
	}
	name := small_str(&r.device.name)
	#partial switch r.why {
	case .Identity_Changed:
		return cat("The identity of ", name, " changed"), true, again
	case .Not_Paired:
		return cat("Not paired with ", name), true, again
	}
	if !r.online {
		return cat("Reconnecting to ", name, "…"), true, again
	}
	if r.waiting.len > 0 && r.state == .Playing {
		since := time.duration_seconds(time.tick_since(r.waiting_since))
		if since >= SHOW_WAIT {
			return small_str(&r.waiting), false, again
		}
		again = SHOW_WAIT - since if again == 0 else min(again, SHOW_WAIT - since)
	}
	if playback_item(s) == nil {
		return cat("Connected to ", name), false, again
	}
	return cat("Playing on ", name), false, again
}

// remote_position_file is the queue file's place in the track: seconds as
// samples at REMOTE_RATE.
remote_position_file :: proc(s: ^State) {
	pb := &s.playback
	at := 0 if s.remote.state == .Ended else remote_position(s)
	pb.cur = {serial = pb.cur.serial, track = pb.cur.track, at = i64(at * REMOTE_RATE), rate = REMOTE_RATE}
	pb.status = {}
	pb.seek_id = 0
}

// device_met notes what a paired server says it's called.
@(private)
device_met :: proc(s: ^State, d: ^Device, hello: remote.Online) {
	if hello.name.len > 0 {
		d.name = hello.name
	}
	d.id = hello.id
	// One forgotten since stays so.
	if known := device_known(s, d); known != nil {
		moved := known^
		moved.name, moved.id = d.name, d.id
		devices_remember(s, moved)
	}
	if s.remote.changed == d.id {
		s.remote.changed = {}
	}
}
