package main

import (
	"os"
	"path/filepath"
	"strconv"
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

// Non-conflicting bundled flat-target patches must never claim overlapping
// flash bytes (for example, a cave growing into a neighbour's allocation).
func TestBundledPatchesNoUnintendedOverlaps(t *testing.T) {
	files, err := filepath.Glob(filepath.Join("..", "..", "patches", "*.json"))
	if err != nil {
		t.Fatal(err)
	}
	type loaded struct {
		file      string
		id        string
		conflicts map[string]bool
		patch     *PatchFile
	}
	var all []loaded
	for _, path := range files {
		pf, err := loadPatch(path)
		if err != nil {
			t.Fatal(err)
		}
		confs := make(map[string]bool, len(pf.Conflicts))
		for _, c := range pf.Conflicts {
			if norm := normalizePatchID(c); norm != "" {
				confs[norm] = true
			}
		}
		all = append(all, loaded{
			file:      filepath.Base(path),
			id:        patchID(pf, path),
			conflicts: confs,
			patch:     pf,
		})
	}
	for _, board := range []string{"main", "panel"} {
		for i := 0; i < len(all); i++ {
			ti, ok := all[i].patch.Targets[board]
			if !ok || ti.Format != "" {
				continue
			}
			for j := i + 1; j < len(all); j++ {
				if all[i].conflicts[all[j].id] || all[j].conflicts[all[i].id] {
					continue
				}
				tj, ok := all[j].patch.Targets[board]
				if !ok || tj.Format != "" {
					continue
				}
				for _, ri := range ti.Regions {
					si64, err := strconv.ParseInt(strings.TrimSpace(ri.Offset), 0, 64)
					if err != nil {
						t.Fatalf("%s %s: %v", all[i].file, board, err)
					}
					si := int(si64)
					ei := si + len(strings.TrimSpace(ri.Hex))/2
					for _, rj := range tj.Regions {
						sj64, err := strconv.ParseInt(strings.TrimSpace(rj.Offset), 0, 64)
						if err != nil {
							t.Fatalf("%s %s: %v", all[j].file, board, err)
						}
						sj := int(sj64)
						ej := sj + len(strings.TrimSpace(rj.Hex))/2
						if si < ej && sj < ei {
							t.Errorf("%s overlap between %s [0x%X, 0x%X) and %s [0x%X, 0x%X) with no declared conflict",
								board, all[i].file, si, ei, all[j].file, sj, ej)
						}
					}
				}
			}
		}
	}
}
