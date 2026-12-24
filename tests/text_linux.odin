package tidal_tests

import "core:testing"

import "../src/text"

// A string's characters are all asked for before the loader has a face for
// the first, and one fontconfig search is enough for those that face has.
@(test)
one_font_search_covers_a_string :: proc(t: ^testing.T) {
	s: Shaper
	context.allocator = shaper_init(&s)
	defer shaper_destroy(&s)
	native := &s.state.loader.native

	run := shape_loaded(&s, .Regular, 13, "夜空日本東京")
	if !testing.expect(t, !run.pending && len(run.glyphs) == 6) {
		return
	}
	for g in run.glyphs {
		testing.expect(t, g.id != 0 && g.face == run.glyphs[0].face, "another face")
	}
	testing.expect_value(t, native.searches, 1)

	// A character that face lacks, an emoji and another weight are each
	// searched for.
	shape_loaded(&s, .Regular, 13, "ب")
	testing.expect_value(t, native.searches, 2)
	emoji := shape_loaded(&s, .Regular, 13, "😀")
	testing.expect_value(t, native.searches, 3)
	testing.expect(t, s.state.faces[emoji.glyphs[0].face].color, "a black and white emoji")
	shape_loaded(&s, .Bold, 13, "夜空")
	testing.expect_value(t, native.searches, 4)
}
