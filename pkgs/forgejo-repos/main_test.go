package main

import "testing"

func TestAddress(t *testing.T) {
	for remote, want := range map[string]string{
		"https://codeberg.org/tmx/dotfiles.git":         "https://codeberg.org/tmx/dotfiles.git",
		"https://tmx:secret@codeberg.org/tmx/dotfiles":  "https://codeberg.org/tmx/dotfiles",
		"ssh://git@codeberg.org/tmx/dotfiles.git":       "ssh://codeberg.org/tmx/dotfiles.git",
		"git@codeberg.org:tmx/dotfiles.git":             "ssh://codeberg.org/tmx/dotfiles.git",
		"http://localhost:3535/tmx/push-target.git":     "http://localhost:3535/tmx/push-target.git",
		"http://tmx@localhost:3535/tmx/push-target.git": "http://localhost:3535/tmx/push-target.git",
	} {
		if got := address(remote); got != want {
			t.Errorf("address(%q) = %q, want %q", remote, got, want)
		}
	}
}
