package app

// The right-click menus of things that open a page, a card, a playlist in
// the sidebar or a search result, and of the playing track. The track
// table's menu, the list's and the artist page's More menus are with what
// they're for, and share their items with these.
//
// A menu stays open while the page it was opened on can change under it, so
// Item_Menu copies what its items need.

import "core:fmt"

import "../text"
import "../ui"

ITEM_MENU :: "item_menu"
PLAYING_MENU :: "playing_menu"
MENU_W :: 236
MENU_ARTISTS :: 6 // an album by more offers these

Menu_Artist :: struct {
	id:   i64, // with the fake data, a row by the artist
	name: Small,
}

// Item_Menu is what the open item menu is for.
Item_Menu :: struct {
	source:       Source, // .Album, .Artist, .Playlist or .Liked
	place:        Place,
	id:           Small, // TIDAL's, "" with the fake data
	name:         Small,
	artist:       i64, // of an .Artist, as Followed_Set has it
	artists:      [MENU_ARTISTS]Menu_Artist, // of an .Album
	artist_count: int,
}

// found_place is the place that shows f, an album, an artist or a playlist,
// or nil when it has no id to open. The fake data's id is a row of the album
// or artist, or a playlist's sidebar entry.
found_place :: proc(s: ^State, source: Source, f: Found) -> Place {
	if s.data.fake {
		if source == .Playlist {
			return Playlist_Place{index = int(f.id)}
		}
		return List_Place{source = source, index = int(f.id)}
	}
	id := f.uuid if source == .Playlist else fmt.tprint(f.id)
	if id == "" || id == "0" {
		return nil
	}
	return List_Place {
		source = source,
		id     = small(id),
		name   = small(f.name),
		image  = small(f.image),
		hint   = 0 if source == .Artist else f.tracks,
	}
}

// open_place shows p once the frame is done.
open_place :: proc(s: ^State, p: Place) {
	switch v in p {
	case Playlist_Place:
		pending_set(s, v)
	case List_Place:
		pending_set(s, v)
	case Search_Place:
		pending_set(s, v)
	case Home_Place:
		pending_set(s, v)
	case Settings_Place:
		pending_set(s, v)
	}
}

// open_found_menu opens the menu for a card or a search result at the click.
open_found_menu :: proc(s: ^State, source: Source, f: Found) {
	m := Item_Menu {
		source = source,
		place  = found_place(s, source, f),
		name   = small(f.name),
	}
	if m.place == nil {
		return
	}
	if p, ok := m.place.(List_Place); ok {
		m.id = p.id
	}
	#partial switch source {
	case .Artist:
		m.artist = artist_fake_key(int(f.id)) if s.data.fake else f.id
	case .Album:
		if s.data.fake {
			m.artists[0] = {f.id, small(f.artist)}
			m.artist_count = 1
			break
		}
		for a in f.artists {
			if a.id != 0 && m.artist_count < MENU_ARTISTS {
				m.artists[m.artist_count] = {a.id, small(artist_name(f.artist, a))}
				m.artist_count += 1
			}
		}
	}
	s.library.item_menu = m
	ui.open_menu_at_click(ITEM_MENU)
}

// open_entry_menu opens the menu for sidebar entry i at the click. It keeps
// the playlist's id, since the sidebar can change order under it.
open_entry_menu :: proc(s: ^State, i: int) {
	place := playlist_place(s, i)
	s.library.item_menu = {
		source = .Liked if i == 0 else .Playlist,
		place  = place,
		id     = place.id,
		name   = small(sidebar_entry(s, i).name),
	}
	ui.open_menu_at_click(ITEM_MENU)
}

draw_item_menu :: proc(s: ^State) {
	m := &s.library.item_menu
	if ui.menu(ITEM_MENU, MENU_W) {
		ui.text_style(.Regular, 13, TEXT)
		if ui.menu_item("Play", text.ICON_PLAY_OUTLINE).clicked {
			pending_set(s, Play_Place{m.place, .In_Order})
		}
		if ui.menu_item("Shuffle", text.ICON_SHUFFLE).clicked {
			pending_set(s, Play_Place{m.place, .Shuffled})
		}
		ui.menu_separator()
		if ui.menu_item("Open", text.ICON_ARROW_RIGHT).clicked {
			open_place(s, m.place)
		}
		for &a, k in m.artists[:m.artist_count] {
			label := "Go to artist" if m.artist_count == 1 else fmt.tprintf("Go to %s", small_str(&a.name))
			if ui.menu_item(fmt.tprintf("%s###artist%d", label, k), text.ICON_USER).clicked {
				open_artist(s, a.id, small_str(&a.name), int(a.id))
			}
		}
		if m.source == .Artist {
			follow_item(s, m.artist)
		}
		if link, name := source_link(m.source, small_str(&m.id)); link != "" {
			ui.menu_separator()
			if ui.menu_item(name, text.ICON_LINK).clicked {
				ui.copy_to_clipboard(link)
				s.library.status_name = m.name
				set_status(s, .Copied_Item, -1)
			}
		}
	}
}

// source_link is the address on tidal.com of an album, an artist or a
// playlist, and the menu item that copies it, or "" for one without, such
// as Liked Songs.
source_link :: proc(source: Source, id: string) -> (link, name: string) {
	if id == "" {
		return
	}
	#partial switch source {
	case .Album:
		return fmt.tprintf("https://tidal.com/browse/album/%s", id), "Copy album link"
	case .Playlist:
		return fmt.tprintf("https://tidal.com/browse/playlist/%s", id), "Copy playlist link"
	case .Artist:
		return fmt.tprintf("https://tidal.com/browse/artist/%s", id), "Copy artist link"
	}
	return
}

// follow_item follows or unfollows an artist. Until the set of followed
// artists comes, one it lacks may be followed, so the item is off.
follow_item :: proc(s: ^State, artist: i64) {
	following := followed_has(&s.data, artist)
	icon := text.ICON_USER_MINUS if following else text.ICON_USER_PLUS
	if ui.menu_item("Unfollow###follow" if following else "Follow###follow", icon, s.data.fake || s.data.followed.known).clicked {
		follow_toggle(s, artist)
		ui.data_changed()
	}
}

// like_item puts a track in Liked Songs or takes it out. track is as
// liked_toggle takes it.
like_item :: proc(s: ^State, track: i64) {
	liked := liked_has(&s.data, track)
	label := "Remove from Liked Songs###like" if liked else "Save to Liked Songs###like"
	if ui.menu_item(label, text.ICON_HEART, s.data.fake || track > 0).clicked {
		liked_toggle(s, track)
		ui.data_changed()
	}
}

// go_to_items are Go to album and Go to artist, or one for each artist of a
// song by several, as far as their ids are known. The fake data goes by at,
// a row of the song's.
go_to_items :: proc(s: ^State, album: string, album_id: i64, cover: string, joined: string, artists: []Artist_Ref, at: int) {
	fake := s.data.fake
	if !fake && album_id == 0 && first_artist(artists) == 0 {
		return
	}
	ui.menu_separator()
	if (fake || album_id != 0) && ui.menu_item("Go to album", text.ICON_VINYL).clicked {
		open_album(s, album_id, album, cover, at)
	}
	if len(artists) <= 1 {
		if (fake || first_artist(artists) != 0) && ui.menu_item("Go to artist", text.ICON_USER).clicked {
			open_artist_of(s, joined, artists, 0, at)
		}
		return
	}
	for a, k in artists {
		if a.id != 0 && ui.menu_item(fmt.tprintf("Go to %s###artist%d", artist_name(joined, a), k), text.ICON_USER).clicked {
			open_artist_of(s, joined, artists, k, at)
		}
	}
}

// open_playing_menu opens the playing track's menu at the click.
open_playing_menu :: proc(s: ^State) {
	s.library.playing_menu = playing_menu_key(s)
	ui.open_menu_at_click(PLAYING_MENU)
}

// playing_menu_key tells the playing track from the others of the queue, and
// the queue from the ones before.
@(private = "file")
playing_menu_key :: proc(s: ^State) -> [2]int {
	if remote_on(s) {
		return {int(s.remote.track), -2} // the queue's index comes and goes there
	}
	return {int(s.playback.queue_gen), s.playback.index}
}

// draw_playing_menu closes once another track plays, so no item acts on a
// track the menu wasn't opened for.
draw_playing_menu :: proc(s: ^State) {
	item := playback_item(s)
	same := item != nil && s.library.playing_menu == playing_menu_key(s)
	if !same && ui.menu_is_open(PLAYING_MENU) {
		ui.close_menu()
	}
	if !same {
		return // at once, as there's nothing to fade out
	}
	if ui.menu(PLAYING_MENU, MENU_W) {
		ui.text_style(.Regular, 13, TEXT)
		if ui.menu_item("Show in list", text.ICON_PLAYLIST).clicked {
			pending_set(s, Reveal_Playing{})
		}
		if ui.menu_item("Remove from queue", text.ICON_MINUS_CIRCLE, queue_fixed(s)).clicked {
			pending_set(s, Queue_Remove{})
		}
		track := playing_track(s)
		like_item(s, track)
		go_to_items(s, item.album, item.album_id, item.cover, item.artist, item.artists, item.row)
		if !s.data.fake && track > 0 {
			ui.menu_separator()
			if ui.menu_item("Copy song link", text.ICON_LINK).clicked {
				ui.copy_to_clipboard(track_link(track))
				s.library.status_name = small(item.title)
				set_status(s, .Copied_Item, -1)
			}
		}
	}
}

// playing_track is the playing track as liked_toggle takes it: its TIDAL id,
// or its row with the fake data.
playing_track :: proc(s: ^State) -> i64 {
	pb := &s.playback
	item := playback_item(s)
	switch {
	case item == nil:
		return 0
	case remote_on(s) && !pb.fake:
		return s.remote.track
	case pb.fake:
		return i64(item.row)
	case pb.index < len(pb.entries):
		return pb.entries[pb.index].id
	}
	return 0
}
