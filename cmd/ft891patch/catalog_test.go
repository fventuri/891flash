package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The release ships patches/README.md alongside the JSON files. Check both
// directions: a missing board can leave an operator with half a feature.
func TestPatchCatalog(t *testing.T) {
	dir := filepath.Join("..", "..", "patches")
	readme, err := os.ReadFile(filepath.Join(dir, "README.md"))
	if err != nil {
		t.Fatal(err)
	}
	rows := make(map[string]string)
	for _, line := range strings.Split(string(readme), "\n") {
		cols := strings.SplitN(line, "|", 4)
		if len(cols) != 4 || !strings.Contains(cols[1], ".json") {
			continue
		}
		file := strings.Trim(strings.TrimSpace(cols[1]), "`")
		if _, exists := rows[file]; exists {
			t.Errorf("duplicate catalog entry: %s", file)
		}
		rows[file] = strings.TrimSpace(cols[2])
	}
	files, err := filepath.Glob(filepath.Join(dir, "*.json"))
	if err != nil {
		t.Fatal(err)
	}
	for _, path := range files {
		patch, err := loadPatch(path)
		if err != nil {
			t.Fatal(err)
		}
		var inputs []string
		for _, board := range []string{"main", "panel", "dsp"} {
			if target, ok := patch.Targets[board]; ok {
				inputs = append(inputs, "`"+target.BaseName+"`")
			}
		}
		file := filepath.Base(path)
		if len(inputs) == 0 || len(inputs) != len(patch.Targets) {
			t.Errorf("%s: missing or unknown board", file)
		}
		if want := strings.Join(inputs, " + "); rows[file] != want {
			t.Errorf("patches/README.md: %s inputs = %q, want %q", file, rows[file], want)
		}
		delete(rows, file)
	}
	for file := range rows {
		t.Errorf("patches/README.md: no patch named %s", file)
	}
}
