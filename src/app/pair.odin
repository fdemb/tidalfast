package app

// Pairing with a tidalfast-server, and the TIDAL login it plays with: the
// dialog for both, which has a connection of its own (src/remote).
//
// A device in the settings with a key is one we paired with. Nothing else is
// ever connected to for playing, and one that shows another key is an error
// that only the user can clear, by pairing again.
//
// The server's login is its own. The user logs in once more in the browser,
// for the server alone, and only the address TIDAL ends on goes to it. So the
// app and the server never hold the same refresh token, which TIDAL may take
// from one when the other renews it.

import "core:fmt"
import "core:log"
import "core:strings"

import "../channel"
import "../os_services"
import "../remote"
import "../sys"
import "../tidal"
import "../ui"

PAIR_DIALOG :: "pair_dialog"
PAIR_W :: 420
PAIR_PAD :: 24

Pair_Step :: enum u8 {
	None,
	Connecting,
	Waiting, // for someone to open pairing on the device
	Code, // for the user to compare
	Confirmed, // for the device's side to agree
	Manage, // paired: what login it has
	Paste, // for the address TIDAL ended on
	Failed,
	Changed, // it has another key than the one we pinned
	Unknown, // it doesn't know us any more
}

Pair :: struct {
	step:        Pair_Step,
	device:      Device,
	play:        bool, // play there once it's paired
	fresh:       bool, // it was paired just now
	anew:        bool, // pair, though we have a key for it
	client:      ^remote.Client,
	code:        channel.Code,
	login:       remote.Login,
	knows_login: bool, // login came
	asked:       i64, // the login command without an answer
	note:        Small, // why it failed
	field:       ui.Text_Field,
	focus_field: bool,
	open_url:    proc(url: string) -> bool, // for tests, nil for the browser
}

// device_paired says whether we have d's key.
device_paired :: proc(d: ^Device) -> bool {
	return d.key != {}
}

// pair_open shows the dialog for d: pairing, or what login it has if it's
// paired. With play, playback goes there once that's done.
pair_open :: proc(s: ^State, d: Device, play: bool) {
	pair_show(s, d, play, .Connecting)
}

// pair_trouble shows why a paired device was refused, with the way out.
@(private)
pair_trouble :: proc(s: ^State, d: Device, why: remote.Why) {
	pair_show(s, d, true, .Changed if why == .Identity_Changed else .Unknown)
}

@(private = "file")
pair_show :: proc(s: ^State, d: Device, play: bool, step: Pair_Step) {
	p := &s.remote.pair
	pair_end(s)
	p.device, p.play, p.step = d, play, step
	if s.ui.frame > 0 {
		ui.open_dialog(PAIR_DIALOG)
		ui.data_changed()
	}
}

// pair_end hangs up and forgets what the dialog was about.
pair_end :: proc(s: ^State) {
	p := &s.remote.pair
	if p.client != nil {
		remote.close(p.client)
	}
	ui.field_set_text(&p.field, "") // the address has a login code in it
	p^ = {
		field    = p.field,
		open_url = p.open_url,
	}
}

@(private = "file")
pair_close :: proc(s: ^State) {
	pair_end(s)
	if ui.menu_is_open(PAIR_DIALOG) {
		ui.close_menu(at_once = true)
	}
	ui.data_changed()
}

// pair_again starts over with a device whose key we don't take, or that
// doesn't take ours. After a change the old pin goes; the code is what the
// user trusts then.
@(private = "file")
pair_again :: proc(s: ^State) {
	p := &s.remote.pair
	if p.client != nil {
		remote.close(p.client)
		p.client = nil
	}
	p.note = {}
	p.step = .Connecting
	p.anew = true
	ui.data_changed()
}

@(private = "file")
pair_connect :: proc(s: ^State) {
	p := &s.remote.pair
	name := sys.host_name(context.temp_allocator)
	opts := remote.Options {
		wake = wake_of(s),
		key  = s.data.device_key.key,
		name = name if name != "" else "TIDALfast",
	}
	if device_paired(&p.device) && !p.anew {
		opts.pin = p.device.key
	} else {
		opts.pair = true
	}
	p.client = remote.open(small_str(&p.device.address), opts)
}

// pair_update runs at the start of a frame.
pair_update :: proc(s: ^State) {
	r := &s.remote
	p := &r.pair
	if p.step == .None {
		return
	}
	if s.ui.frame > 0 && !ui.menu_is_open(PAIR_DIALOG) {
		// Escape closed it. What it showed is gone, so it doesn't fade.
		pair_end(s)
		ui.close_menu(at_once = true)
		return
	}
	if p.step == .Connecting && p.client == nil {
		if !device_key_ready(&s.data) {
			return
		}
		pair_connect(s)
	}
	if p.client == nil {
		return
	}
	events, st := remote.take(p.client)
	remote.status_free(st)
	for event in events {
		#partial switch e in event {
		case remote.Pair_Waiting:
			p.step = .Waiting
		case remote.Pair_Code:
			p.code, p.step = e.code, .Code
		case remote.Paired:
			old := p.device
			p.device.key = e.key
			p.device.id = small(channel.key_id(e.key, context.temp_allocator))
			device_replace(s, &old, p.device)
			p.fresh, p.anew = true, false
			log.infof("app: paired with \"%s\"", small_str(&p.device.name))
		case remote.Online:
			device_met(s, &p.device, e)
			p.step = .Manage
			device_adopt(s, p.device)
		case remote.Login:
			p.login, p.knows_login = e, true
			device_login(s, &p.device, e)
			// Nothing left to ask.
			if p.fresh && p.play && (e.state == .In || e.state == .Fake) {
				pair_play(s)
				return
			}
		case remote.Login_Url:
			pair_browse(s, e.url)
			remote.event_free(event)
		case remote.Answer:
			if e.id == p.asked {
				p.asked = 0
				p.note = e.message
				if !e.failed && p.step == .Paste {
					p.step = .Manage
					ui.field_set_text(&p.field, "")
				}
			}
		case remote.Offline:
			#partial switch e.why {
			case .Identity_Changed:
				p.step = .Changed
				r.changed = p.device.id
			case .Not_Paired:
				p.step = .Unknown
			case:
				p.step = .Failed
				p.note = e.reason
			}
			remote.close(p.client)
			p.client = nil
		case ^remote.Queue:
			remote.queue_free(e)
		}
		ui.data_changed()
		if p.client == nil {
			break
		}
	}
}

@(private = "file")
pair_play :: proc(s: ^State) {
	p := &s.remote.pair
	if p.play {
		s.remote.pick = p.device
	}
	pair_close(s)
}

// pair_browse opens the login page the device asked for, if it's TIDAL's. A
// paired device is trusted to play, not to send the user anywhere.
@(private = "file")
pair_browse :: proc(s: ^State, url: string) {
	p := &s.remote.pair
	p.asked = 0
	page, redirect := tidal.PKCE_AUTH, tidal.PKCE_REDIRECT
	if s.data.session != nil {
		page, redirect = s.data.session.config.api_pkce_auth, s.data.session.config.pkce_uri_redirect
	}
	if len(url) <= len(page) || !strings.has_prefix(url, page) || url[len(page)] != '?' {
		p.note = small("The device sent an address that isn't TIDAL's.")
		return
	}
	p.step, p.note, p.focus_field = .Paste, {}, true
	ui.field_set_text(&p.field, "")
	if given := pkce_redirect_env(); given != "" {
		pair_paste(s, given)
		return
	}
	open := p.open_url if p.open_url != nil else os_services.open_url
	if !open(url) {
		p.step = .Manage
		p.note = small("The browser couldn't be opened.")
	}
}

@(private = "file")
pair_paste :: proc(s: ^State, text: string) {
	p := &s.remote.pair
	redirect := tidal.PKCE_REDIRECT
	if s.data.session != nil {
		redirect = s.data.session.config.pkce_uri_redirect
	}
	url, problem := pkce_check(text, redirect)
	if problem != "" {
		p.note = small(problem)
	} else {
		p.note = {}
		p.asked = remote.login_finish(p.client, url)
	}
	ui.data_changed()
}

// The dialog.

draw_pair_dialog :: proc(s: ^State) {
	if ui.menu(PAIR_DIALOG, PAIR_W) {
		draw_pair_step(s)
	}
}

@(private = "file")
draw_pair_step :: proc(s: ^State) {
	p := &s.remote.pair
	name := device_name(&p.device)
	switch p.step {
	case .None:
	case .Connecting:
		pair_title(cat("Connecting to ", name, "…"))
		pair_text(small_str(&p.device.address))
		pair_buttons()
		if pair_button("cancel", "Cancel") {
			pair_close(s)
		}
	case .Waiting:
		pair_title(cat("Pair with ", name))
		pair_text("On the device's own terminal, run")
		pair_mono("tidalfast-server pair")
		pair_text("It then shows a code, and so does this window.")
		pair_note(s)
		pair_buttons()
		if pair_button("cancel", "Cancel") {
			pair_close(s)
		}
	case .Code, .Confirmed:
		pair_title(cat("Pair with ", name))
		digits := string(p.code[:])
		pair_code(cat(digits[:3], " ", digits[3:]))
		if p.step == .Confirmed {
			pair_text("Waiting for the yes on the device…")
			pair_buttons()
			if pair_button("cancel", "Cancel") {
				pair_close(s)
			}
			return
		}
		pair_text("Does the device show the same code? If it doesn't,")
		pair_text("someone on the network may be in between.")
		pair_buttons()
		no := pair_button("cancel", "They differ")
		ui.spacer(ui.px(10))
		if pair_button("confirm", "They match", true) {
			remote.pair_confirm(p.client)
			p.step = .Confirmed
			ui.data_changed()
		}
		if no {
			pair_close(s)
		}
	case .Failed:
		pair_title(cat("Couldn't connect to ", name) if device_paired(&p.device) && !p.anew else cat("Not paired with ", name))
		pair_fault(small_str(&p.note))
		pair_buttons()
		no := pair_button("cancel", "Close")
		ui.spacer(ui.px(10))
		if pair_button("retry", "Try again", true) {
			p.note, p.step = {}, .Connecting
			ui.data_changed()
		}
		if no {
			pair_close(s)
		}
	case .Changed:
		pair_title("This device's identity changed")
		pair_text(cat(name, " doesn't have the key it had when you paired."))
		pair_text("Someone may be pretending to be it. If you know it was")
		pair_text("set up anew, pair again and compare the code.")
		pair_buttons()
		no := pair_button("cancel", "Cancel")
		ui.spacer(ui.px(10))
		if pair_button("again", "Pair again") {
			pair_again(s)
		}
		if no {
			pair_close(s)
		}
	case .Unknown:
		pair_title(cat("Not paired with ", name))
		pair_text("The device doesn't know this app any more. Someone may")
		pair_text("have removed it there.")
		pair_buttons()
		no := pair_button("cancel", "Cancel")
		ui.spacer(ui.px(10))
		if pair_button("again", "Pair again", true) {
			pair_again(s)
		}
		if no {
			pair_close(s)
		}
	case .Manage:
		draw_pair_manage(s, name)
	case .Paste:
		draw_pair_paste(s, name)
	}
}

@(private = "file")
draw_pair_manage :: proc(s: ^State, name: string) {
	p := &s.remote.pair
	pair_title(cat("Paired with ", name) if p.fresh else name)
	if !s.data.device_key.kept {
		pair_fault("This computer couldn't save its key, so this lasts until you quit.")
	}
	out := false
	switch {
	case !p.knows_login:
		pair_text("Asking which TIDAL login it has…")
	case p.login.state == .In:
		who := small_str(&p.login.name)
		pair_text(cat("It plays with a TIDAL login of its own, ", who, "'s.") if who != "" else "It plays with a TIDAL login of its own.")
	case p.login.state == .Checking:
		pair_text("It's logging in to TIDAL…")
	case p.login.state == .Fake:
		pair_text("It plays test tones and needs no TIDAL login.")
	case:
		out = true
		pair_text("It needs a TIDAL login of its own to play. You log in in")
		pair_text("your browser, and the device keeps that login.")
		if p.login.message.len > 0 && p.note.len == 0 {
			pair_fault(small_str(&p.login.message))
		}
	}
	pair_note(s)
	pair_buttons()
	if p.knows_login && (p.login.state == .In || p.login.state == .Checking) {
		if pair_button("log_out", "Log it out") && p.asked == 0 {
			p.asked = remote.logout(p.client)
		}
		ui.spacer(ui.px(10))
	}
	done := pair_button("done", "Not now" if out else "Done", !out)
	if out {
		ui.spacer(ui.px(10))
		if pair_button("log_in", "Log in with TIDAL", true) && p.asked == 0 {
			p.note = {}
			p.asked = remote.login_begin(p.client)
		}
	}
	if done {
		pair_close(s)
	}
}

@(private = "file")
draw_pair_paste :: proc(s: ^State, name: string) {
	p := &s.remote.pair
	pair_title(cat("Log in for ", name))
	pair_text("Log in in the browser. TIDAL ends on a page that doesn't")
	pair_text("load. Copy that page's address and paste it here.")
	ui.spacer(ui.px(10))
	typed, submitted := "", false
	{
		ui.row("", {}, ui.fill(), ui.px(36))
		ui.spacer(ui.px(PAIR_PAD))
		p.field.limit = PKCE_REDIRECT_MAX
		ui.text_style(.Regular, 13, TEXT)
		ui.set_next_background(SURFACE)
		ui.set_next_border_color(OUTLINE)
		ui.set_next_radius(6)
		sig := ui.text_field("pair_url", &p.field, "Paste the address here", ui.fill(), 36, focus = p.focus_field)
		p.focus_field = false
		if sig.cancelled {
			pair_close(s)
			return
		}
		typed, submitted = sig.submitted_text, sig.submitted
		ui.spacer(ui.px(PAIR_PAD))
	}
	pair_note(s)
	pair_buttons()
	if pair_button("back", "Back") {
		p.step, p.note = .Manage, {}
		ui.data_changed()
	}
	ui.spacer(ui.px(10))
	if pair_button("continue", "Continue", true) {
		typed, submitted = ui.field_text(&p.field), true
	}
	if submitted && p.asked == 0 && p.step == .Paste {
		pair_paste(s, typed)
	}
}

@(private = "file")
pair_line :: proc(str: string, height: f32) {
	ui.set_next_text_pad(PAIR_PAD)
	ui.accessible(ui.label(str, ui.fill(), ui.px(height)), .Static_Text, str)
}

@(private = "file")
pair_title :: proc(str: string) {
	ui.spacer(ui.px(PAIR_PAD - 8))
	ui.text_style(.Bold, 18, TEXT)
	pair_line(str, 28)
	ui.spacer(ui.px(8))
}

@(private = "file")
pair_text :: proc(str: string) {
	ui.text_style(.Regular, 13, SECONDARY)
	pair_line(str, 20)
}

@(private = "file")
pair_fault :: proc(str: string) {
	ui.spacer(ui.px(6))
	ui.text_style(.Regular, 13, PLAYBACK_ERROR)
	pair_line(str, 20)
}

@(private = "file")
pair_note :: proc(s: ^State) {
	if p := &s.remote.pair; p.note.len > 0 {
		pair_fault(small_str(&p.note))
	}
}

// pair_mono is something to type, in a box of its own.
@(private = "file")
pair_mono :: proc(str: string) {
	ui.spacer(ui.px(8))
	{
		ui.row("", {}, ui.fill(), ui.px(36))
		ui.spacer(ui.px(PAIR_PAD))
		ui.text_style(.Medium, 14, TEXT)
		ui.set_next_background(SURFACE)
		ui.set_next_radius(6)
		ui.set_next_text_pad(12)
		b := ui.box_make("", {.Draw_Background, .Draw_Text}, ui.fill(), ui.fill())
		b.label = str
		ui.accessible(b, .Static_Text, str)
		ui.spacer(ui.px(PAIR_PAD))
	}
	ui.spacer(ui.px(8))
}

@(private = "file")
pair_code :: proc(str: string) {
	ui.text_style(.Bold, 40, TEXT)
	ui.set_next_text_align(.Center)
	ui.accessible(ui.label(str, ui.fill(), ui.px(64)), .Static_Text, str)
	ui.spacer(ui.px(4))
}

// pair_buttons is the row at the dialog's bottom, its buttons at the right.
@(private = "file", deferred_none = pair_buttons_end)
pair_buttons :: proc() {
	ui.spacer(ui.px(18))
	b := ui.box_make("", {}, ui.fill(), ui.px(32))
	b.child_axis = .X
	ui.push_parent(b)
	ui.spacer(ui.fill())
}

@(private = "file")
pair_buttons_end :: proc() {
	ui.spacer(ui.px(PAIR_PAD))
	ui.pop_parent()
	ui.spacer(ui.px(PAIR_PAD - 8))
}

@(private = "file")
pair_button :: proc(id, label: string, main := false) -> bool {
	ui.text_style(.Semibold, 13, PANEL if main else TEXT)
	ui.set_next_text_align(.Center)
	ui.set_next_radius(16)
	ui.set_next_background(ACCENT if main else SURFACE_ACTIVE)
	ui.set_next_hover_color({1, 1, 1, 0.2})
	b := ui.box_make(fmt.tprintf("%s###pair_%s", label, id), {.Clickable, .Focusable, .Draw_Background, .Draw_Text, .Draw_Hot_Effects}, ui.text_size(32), ui.fill())
	ui.accessible(b, .Button, label)
	return ui.signal(b).clicked
}
