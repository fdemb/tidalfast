package app

// The devices playback can go to: the player bar's button and its menu, the
// servers the settings remember and the ones src/discovery finds on the
// network, and Add device for one it doesn't find. What picking one does is
// in remote.odin.

import "core:net"
import "core:strconv"
import "core:strings"

import "../discovery"
import "../remote"
import "../text"
import "../ui"

MAX_DEVICES :: 16
DEVICE_PORT :: 7700 // tidalfast-server's own default
DEVICE_W :: 36
DEVICE_MENU :: "device_menu"
DEVICE_MENU_W :: 280
ADD_DEVICE_MENU :: "add_device_menu"

// BROWSE_AT_START is how long the app looks for servers after it starts, if
// it remembers any, so the menu knows at once which are on. BROWSE_KEEP is how
// long a new search shows the last one's servers, while they answer.
BROWSE_AT_START :: 5.0
BROWSE_KEEP :: 1.5

Devices :: struct {
	started:      bool,
	browser:      ^discovery.Browser, // while the menu is open and just after the start
	browse_until: f64,
	browse_since: f64,
	found:        [discovery.MAX_FOUND]discovery.Found,
	found_count:  int,

	anchor:       [2]f32, // the menus' bottom right corner
	field:        ui.Text_Field,
	focus_field:  bool,
	bad_address:  bool,
}

device_name :: proc(d: ^Device) -> string {
	return small_str(&d.name) if d.name.len > 0 else small_str(&d.address)
}

// same_device goes by the servers' ids, or the addresses while one of them
// isn't known, or neither is paired, when an id is only what somebody
// announced.
same_device :: proc(a, b: ^Device) -> bool {
	if a.id.len > 0 && b.id.len > 0 && (a.id == b.id || device_paired(a) || device_paired(b)) {
		return a.id == b.id
	}
	return a.address == b.address
}

// device_address is what the user typed as a host and a port. ok is false
// when it can't be one.
device_address :: proc(typed: string) -> (address: Small, ok: bool) {
	s := strings.trim_space(typed)
	if s == "" || strings.contains_any(s, " \t\r\n/@\"") || len(s) > 100 {
		return
	}
	host, port := s, ""
	if s[0] == '[' {
		end := strings.index_byte(s, ']')
		if end < 0 {
			return
		}
		host, port = s[:end + 1], s[end + 1:]
		if _, is_ip6 := net.parse_ip6_address(s[1:end]); !is_ip6 || (port != "" && port[0] != ':') {
			return
		}
	} else if i := strings.index_byte(s, ':'); i >= 0 {
		if strings.count(s, ":") > 1 {
			if _, is_ip6 := net.parse_ip6_address(s); !is_ip6 {
				return
			}
			host = cat("[", s, "]")
		} else {
			host, port = s[:i], s[i:]
		}
	}
	if host == "" {
		return
	}
	n := DEVICE_PORT
	if port != "" {
		n, ok = strconv.parse_int(port[1:], 10)
		if !ok || n < 1 || n > 65535 {
			return {}, false
		}
	}
	return small(cat(host, ":", num(n))), true
}

// devices_remember keeps d in the settings, in place of what they had of it.
devices_remember :: proc(s: ^State, d: Device) {
	st := &s.settings
	d := d
	at := -1
	for &one, i in st.devices[:st.device_count] {
		if same_device(&one, &d) {
			at = i
			break
		}
	}
	if at < 0 {
		if st.device_count == MAX_DEVICES {
			copy(st.devices[:], st.devices[1:])
			st.device_count -= 1
		}
		at = st.device_count
		st.device_count += 1
	} else if st.devices[at] == d {
		return
	}
	st.devices[at] = d
	settings_queue(&s.data, settings_to_save(s))
}

// device_replace puts d in the settings in place of old, which has another
// key or none.
device_replace :: proc(s: ^State, old: ^Device, d: Device) {
	st := &s.settings
	for i := st.device_count - 1; i >= 0; i -= 1 {
		if same_device(&st.devices[i], old) {
			device_forget(s, i)
		}
	}
	if s.remote.changed == old.id {
		s.remote.changed = {}
	}
	devices_remember(s, d)
}

// device_known is d as the settings have it, or nil.
device_known :: proc(s: ^State, d: ^Device) -> ^Device {
	for &one in s.settings.devices[:s.settings.device_count] {
		if same_device(&one, d) {
			return &one
		}
	}
	return nil
}

// device_login notes which TIDAL login d has, for the settings page.
device_login :: proc(s: ^State, d: ^Device, l: remote.Login) {
	switch l.state {
	case .None:
		d.login = .None
	case .Checking:
		return // it passes
	case .In:
		d.login = .In
	case .Fake:
		d.login = .Fake
	}
	d.account = l.name
	if known := device_known(s, d); known != nil && (known.login != d.login || known.account != d.account) {
		known.login, known.account = d.login, d.account
		settings_queue(&s.data, settings_to_save(s))
	}
}

// device_forget takes device i out of the settings, and its key with it. It
// plays on if it plays.
device_forget :: proc(s: ^State, i: int) {
	st := &s.settings
	copy(st.devices[i:], st.devices[i + 1:st.device_count])
	st.device_count -= 1
	st.devices[st.device_count] = {}
	settings_queue(&s.data, settings_to_save(s))
}

@(private = "file")
device_found :: proc(f: discovery.Found) -> Device {
	return {name = f.name, address = f.address, id = f.id}
}

// devices_update runs the search for servers, and follows a remembered one
// to its new address or name.
devices_update :: proc(s: ^State) {
	dv := &s.remote.devices
	// The ui calls below need a frame, which a State the tests make by hand
	// may never have begun.
	if s.data.wake == nil || s.ui.frame == 0 {
		return
	}
	if !dv.started {
		dv.started = true
		if s.settings.device_count > 0 {
			dv.browse_until = s.ui.time + BROWSE_AT_START
		}
	}
	wanted := ui.menu_is_open(DEVICE_MENU) || s.ui.time < dv.browse_until
	if wanted && dv.browser == nil {
		dv.browser = discovery.browse_start(s.data.wake, discovery.options_from_env())
		dv.browse_since = s.ui.time
		if dv.browser == nil {
			dv.browse_until = 0
			return
		}
	} else if !wanted && dv.browser != nil {
		devices_stop(s)
	}
	if dv.browser == nil {
		return
	}
	if s.ui.time < dv.browse_until {
		ui.wake_at(dv.browse_until)
	}
	list: [discovery.MAX_FOUND]discovery.Found
	n := discovery.browse_found(dv.browser, list[:])
	if n < dv.found_count && s.ui.time < dv.browse_since + BROWSE_KEEP {
		ui.wake_at(dv.browse_since + BROWSE_KEEP)
		return
	}
	dv.found, dv.found_count = list, n
	for f in list[:n] {
		d := device_found(f)
		if d.id.len == 0 {
			continue
		}
		for known in s.settings.devices[:s.settings.device_count] {
			// Anyone can announce any id. A wrong address only makes the
			// connection fail, since the key is what counts.
			if known.id == d.id && (known.name != d.name || known.address != d.address) {
				moved := known
				moved.name, moved.address = d.name, d.address
				devices_remember(s, moved)
			}
		}
	}
}

devices_stop :: proc(s: ^State) {
	dv := &s.remote.devices
	discovery.browse_stop(dv.browser)
	dv.browser = nil
}

// Device_Row is a device in the menu.
Device_Row :: struct {
	device: Device,
	seen:   bool, // it answered on the network
}

// device_rows are the remembered devices, then the found ones that aren't
// among them.
device_rows :: proc(s: ^State) -> []Device_Row {
	dv := &s.remote.devices
	rows := make([dynamic]Device_Row, context.temp_allocator)
	for d in s.settings.devices[:s.settings.device_count] {
		append(&rows, Device_Row{device = d})
	}
	each: for f in dv.found[:dv.found_count] {
		d := device_found(f)
		for &row in rows {
			if same_device(&row.device, &d) {
				row.seen = true
				continue each
			}
		}
		append(&rows, Device_Row{d, true})
	}
	return rows[:]
}

// draw_device_button is the player bar's button for the device menu, which
// opens with its bottom right corner at anchor.
draw_device_button :: proc(s: ^State, anchor: [2]f32) {
	s.remote.devices.anchor = anchor
	ui.radius(DEVICE_W / 2)
	on := remote_on(s)
	color := ACCENT if on || ui.menu_is_open(DEVICE_MENU) else SECONDARY
	_, sig := icon_button("devices", text.ICON_DEVICES, .Icon, "Play on another device", color, 1, DEVICE_W, {.Focusable}, 18)
	if sig.clicked {
		open_device_menu(s)
	}
	ui.tooltip(sig, cat("Playing on ", device_name(&s.remote.device)) if on else "Play on another device")
}

open_device_menu :: proc(s: ^State) {
	ui.open_menu(DEVICE_MENU, s.remote.devices.anchor - {DEVICE_MENU_W, 0}, up = true)
	// For devices_update, which runs at a frame's start.
	ui.data_changed()
}

// draw_device_line says which other device plays, under the artist, or how
// getting to it goes. It returns whether there was anything to say.
draw_device_line :: proc(s: ^State) -> bool {
	line, fault, again := remote_line(s)
	if again > 0 {
		ui.wake_at(s.ui.time + again + 0.005)
	}
	if line == "" {
		return false
	}
	ui.text_style(.Medium, 11, PLAYBACK_ERROR if fault else ACCENT)
	ui.text_pad(0)
	if ui.link("###device_line", TEXT, ui.px(16), line).clicked {
		open_device_menu(s)
	}
	return true
}

draw_device_menus :: proc(s: ^State) {
	r := &s.remote
	dv := &r.devices
	add := false
	if ui.menu(DEVICE_MENU, DEVICE_MENU_W) {
		ui.menu_heading("Play on")
		ui.text_style(.Regular, 13, TEXT)
		if ui.menu_item("This computer###device_here", text.ICON_LAPTOP, checked = !remote_on(s)).clicked {
			r.pick = This_Computer{}
			ui.data_changed()
		}
		for &row, i in device_rows(s) {
			current := remote_on(s) && same_device(&r.device, &row.device)
			note := "Online" if row.seen else ""
			if !device_paired(&row.device) {
				note = "Not paired"
			}
			if r.changed.len > 0 && row.device.id == r.changed {
				note = "Identity changed"
			}
			if r.pair.step != .None && r.pair.step != .Manage && same_device(&r.pair.device, &row.device) {
				note = "Pairing"
			} else if r.sw.client != nil && same_device(&r.sw.device, &row.device) {
				note = "Connecting"
			} else if current && !r.online {
				note = "Reconnecting"
			}
			if ui.menu_item(cat(device_name(&row.device), "###device", num(i)), text.ICON_SPEAKER_HIFI, checked = current, note = note).clicked {
				r.pick = row.device
				ui.data_changed()
			}
		}
		ui.menu_separator()
		add = ui.menu_item("Add device…###add_device", text.ICON_PLUS).clicked
	}
	if add {
		ui.field_set_text(&dv.field, "")
		dv.focus_field, dv.bad_address = true, false
		ui.open_menu(ADD_DEVICE_MENU, dv.anchor - {DEVICE_MENU_W, 0}, up = true)
	}
	if ui.menu(ADD_DEVICE_MENU, DEVICE_MENU_W) {
		draw_add_device(s)
	}
	draw_pair_dialog(s)
}

@(private = "file")
draw_add_device :: proc(s: ^State) {
	dv := &s.remote.devices
	ui.menu_heading("Add device")
	typed, submitted := "", false
	{
		ui.row("", {}, ui.fill(), ui.px(32))
		ui.spacer(ui.px(6))
		ui.text_style(.Regular, 13, TEXT)
		ui.set_next_background(SURFACE)
		ui.set_next_border_color(OUTLINE)
		ui.set_next_radius(6)
		dv.field.limit = 100
		sig := ui.text_field("device_address", &dv.field, "Address, such as 192.168.1.20", ui.fill(), 32, focus = dv.focus_field)
		dv.focus_field = false
		if sig.changed {
			dv.bad_address = false
		}
		if sig.cancelled {
			ui.close_menu()
		}
		typed, submitted = sig.submitted_text, sig.submitted
		ui.spacer(ui.px(6))
	}
	ui.text_style(.Regular, 12, PLAYBACK_ERROR if dv.bad_address else QUIET)
	ui.set_next_text_pad(ui.MENU_ITEM_PAD)
	hint := "That isn't an address." if dv.bad_address else "The port is 7700 if you leave it out."
	ui.accessible(ui.label(hint, ui.fill(), ui.px(26)), .Static_Text, hint)
	if !submitted {
		return
	}
	address, ok := device_address(typed)
	if !ok {
		dv.bad_address = true
		ui.data_changed()
		return
	}
	d := Device {
		name    = small(typed),
		address = address,
	}
	for row in device_rows(s) {
		if row.device.address == address {
			d = row.device
		}
	}
	s.remote.pick = d
	ui.close_menu(at_once = true)
	ui.data_changed()
}
