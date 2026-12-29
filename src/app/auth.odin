package app

// The login kept between runs: the Keychain item and the JSON in it, and
// saving the tokens whenever the session gets new ones.

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:slice"
import "core:sync"
import "core:time"

import "../channel"
import "../os_services"
import "../tidal"

KEYCHAIN_SERVICE :: "tidalfast"
KEYCHAIN_MOCK_SERVICE :: "tidalfast-mock" // with TIDALFAST_API
KEYCHAIN_ACCOUNT :: "auth"
KEYCHAIN_DEVICE_ACCOUNT :: "device-key" // see device_key_load

// Keychain is where the login is kept between runs: the OS Keychain item
// for a service, or, in tests, an item in memory.
Keychain :: union {
	Os_Keychain,
	^Memory_Keychain,
}

// Os_Keychain is the items of a service: the login under KEYCHAIN_ACCOUNT and
// the key servers know us by under KEYCHAIN_DEVICE_ACCOUNT. Against a mock
// server, TIDALFAST_KEYCHAIN can name another service, so test runs of
// differently signed builds don't share one and the Keychain doesn't ask
// for access.
Os_Keychain :: struct {
	service: Small,
}

// Memory_Keychain holds the item on the heap, nil for none. Workers read
// and write it, so it has a lock of its own.
Memory_Keychain :: struct {
	mutex: sync.Mutex,
	item:  []u8,
	key:   []u8, // KEYCHAIN_DEVICE_ACCOUNT's
}

@(private = "file")
memory_item :: proc(k: ^Memory_Keychain, account: string) -> ^[]u8 {
	return &k.key if account == KEYCHAIN_DEVICE_ACCOUNT else &k.item
}

keychain_get :: proc(k: ^Keychain, allocator := context.allocator, account := KEYCHAIN_ACCOUNT) -> ([]u8, os_services.Status) {
	switch &k in k {
	case Os_Keychain:
		return os_services.secret_get(small_str(&k.service), account, allocator)
	case ^Memory_Keychain:
		sync.guard(&k.mutex)
		item := memory_item(k, account)
		if item^ == nil {
			return nil, os_services.SECRET_NOT_FOUND
		}
		return slice.clone(item^, allocator), os_services.SECRET_OK
	}
	return nil, os_services.SECRET_NOT_FOUND
}

keychain_set :: proc(k: ^Keychain, data: []u8, account := KEYCHAIN_ACCOUNT) -> os_services.Status {
	switch &k in k {
	case Os_Keychain:
		return os_services.secret_set(small_str(&k.service), account, data)
	case ^Memory_Keychain:
		sync.guard(&k.mutex)
		item := memory_item(k, account)
		delete(item^, runtime.heap_allocator())
		item^ = slice.clone(data, runtime.heap_allocator())
	}
	return os_services.SECRET_OK
}

keychain_delete :: proc(k: ^Keychain, account := KEYCHAIN_ACCOUNT) -> os_services.Status {
	switch &k in k {
	case Os_Keychain:
		return os_services.secret_delete(small_str(&k.service), account)
	case ^Memory_Keychain:
		sync.guard(&k.mutex)
		item := memory_item(k, account)
		delete(item^, runtime.heap_allocator())
		item^ = nil
	}
	return os_services.SECRET_OK
}

// Device_Key is the key that servers we paired with know this app by. It's
// loaded when a server is first needed, not at every start.
Device_Key :: struct {
	state: enum u8 {
		None,
		Asked, // a Device_Key_Job is out
		Ready,
	},
	key:   channel.Key, // private
	kept:  bool, // in the Keychain, so it's the same next time
}

// device_key_ready says whether the key is there, and asks for it if not.
device_key_ready :: proc(d: ^Data) -> bool {
	k := &d.device_key
	switch k.state {
	case .Ready:
		return true
	case .Asked:
	case .None:
		if d.fake {
			// Fake data keeps nothing, and has no Keychain.
			k^ = {.Ready, channel.key_generate(), true}
			return true
		}
		k.state = .Asked
		push_job(d, {payload = Device_Key_Job{}})
	}
	return false
}

// device_key_load reads the key from the Keychain, or makes one if there's
// none. When the Keychain can't be read or written the key lasts until the
// app quits: writing over an item that's there but locked would end every
// pairing. It runs on a worker, as auth_load does.
device_key_load :: proc(k: ^Keychain) -> (key: channel.Key, kept: bool) {
	data, status := keychain_get(k, context.temp_allocator, KEYCHAIN_DEVICE_ACCOUNT)
	defer crypto.zero_explicit(raw_data(data), len(data))
	if status == os_services.SECRET_OK {
		if stored, ok := channel.key_from_hex(string(data)); ok {
			return stored, true
		}
		log.warn("app: the device key in the Keychain is damaged, so this run has one of its own")
		return channel.key_generate(), false
	}
	key = channel.key_generate()
	if status != os_services.SECRET_NOT_FOUND {
		log.errorf("app: couldn't read the device key from the Keychain (error %d)", status)
		return key, false
	}
	text := channel.key_hex(key, context.temp_allocator)
	defer crypto.zero_explicit(raw_data(text), len(text))
	if set := keychain_set(k, transmute([]u8)text, KEYCHAIN_DEVICE_ACCOUNT); set != os_services.SECRET_OK {
		log.errorf("app: couldn't save the device key in the Keychain (error %d)", set)
		return key, false
	}
	return key, true
}

// Stored_Auth is what goes in the Keychain item, as JSON.
Stored_Auth :: struct {
	token_type:    string,
	access_token:  string,
	refresh_token: string,
	expiry:        i64, // unix seconds, 0 for none
	session_id:    string,
	country_code:  string,
	locale:        string,
	user_id:       i64,
	is_pkce:       bool,
	client_id:     string, // the client the tokens belong to; refreshes must use it
}

auth_marshal :: proc(a: tidal.Auth, allocator: runtime.Allocator) -> []u8 {
	st := Stored_Auth {
		token_type    = a.token_type,
		access_token  = a.access_token,
		refresh_token = a.refresh_token,
		session_id    = a.session_id,
		country_code  = a.country_code,
		locale        = a.locale,
		user_id       = a.user_id,
		is_pkce       = a.is_pkce,
		client_id     = a.client_id,
	}
	if t, ok := a.expiry_time.?; ok {
		st.expiry = time.to_unix_seconds(t)
	}
	data, _ := json.marshal(st, allocator = allocator)
	return data
}

// auth_restore puts stored login state into the session. False if it holds
// no usable login.
auth_restore :: proc(s: ^tidal.Session, data: []u8) -> bool {
	st: Stored_Auth
	if json.unmarshal(data, &st, allocator = context.temp_allocator) != nil {
		return false
	}
	if st.access_token == "" && st.refresh_token == "" {
		return false
	}
	if st.user_id == 0 {
		return false
	}
	// Items from before the client id was stored go by is_pkce alone. A
	// client this build doesn't know can't refresh; the first request finds
	// out and the login starts over.
	if st.client_id != "" {
		pkce := st.client_id == s.config.client_id_pkce
		if !pkce && st.client_id != s.config.client_id && st.client_id != s.device_client_id {
			log.warn("app: the saved login is for a client this build doesn't know")
		}
		st.is_pkce = pkce
	}
	a := tidal.Auth {
		token_type    = st.token_type,
		access_token  = st.access_token,
		refresh_token = st.refresh_token,
		session_id    = st.session_id,
		country_code  = st.country_code,
		locale        = st.locale,
		is_pkce       = st.is_pkce,
		user_id       = st.user_id,
		user_kind     = .Logged_In_User,
	}
	if st.expiry != 0 {
		a.expiry_time = time.unix(st.expiry, 0)
	}
	tidal.session_restore(s, a)
	return true
}

// auth_load reads the Keychain item into the session. It runs on a worker:
// macOS may ask the user whether this build may read the item, and that
// blocks the caller until they answer.
auth_load :: proc(d: ^Data, res: ^Result) -> bool {
	data, status := keychain_get(&d.keychain, context.temp_allocator)
	if status == os_services.SECRET_NOT_FOUND {
		return false
	}
	if status != os_services.SECRET_OK {
		res.message = small(fmt.tprintf("Couldn't read the Keychain (error %d)", status))
		return false
	}
	return auth_restore(d.session, data)
}

// auth_changed is the session's on_auth_change: after a login or a token
// refresh, on whichever worker did it, the new tokens go to the Keychain.
// TIDAL may rotate the refresh token on refresh, and the old one stops
// working, so this happens every time. Tokens from a login that sign_out
// has cleared since are never saved: with keychain_mutex held, the epoch
// they were read in must still be the session's.
auth_changed :: proc(s: ^tidal.Session, data: rawptr) {
	d := (^Data)(data)
	refresh_gate_open(d)
	a := tidal.session_auth(s, context.temp_allocator)
	if a.user_id == 0 || (a.access_token == "" && a.refresh_token == "") {
		return
	}
	sync.guard(&d.keychain_mutex)
	if a.epoch != tidal.session_epoch(s) {
		return
	}
	bytes := auth_marshal(a, context.temp_allocator)
	if status := keychain_set(&d.keychain, bytes); status != os_services.SECRET_OK {
		log.errorf("app: couldn't save the login to the Keychain (error %d)", status)
	} else {
		d.keychain_saved = a.epoch
	}
}
