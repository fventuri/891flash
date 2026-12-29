package main

import (
	"bytes"
	"encoding/hex"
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

// Stacking modekeys v1.1 + keyhook-chain v1.2 + bandupdown v3.0 + eq v2.0 on MAIN
// must satisfy all declared requires/conflicts with zero overlapping writes, redirect
// 0xCE82 to 0x2F480, and populate all three keyhook-chain TABLE slots at 0x2F7F0..0x2F7FC.
func TestKeyhookChainStackingWithModekeysBandupdownEQ(t *testing.T) {
	dir := filepath.Join("..", "..", "patches")
	names := []string{
		"ft891_modekeys.patch.json",
		"ft891_keyhook_chain.patch.json",
		"ft891_bandupdown.patch.json",
		"ft891_eq.patch.json",
	}
	var entries []patchDepEntry
	type patchItem struct {
		name string
		pf   *PatchFile
	}
	var items []patchItem
	for _, name := range names {
		path := filepath.Join(dir, name)
		pf, err := loadPatch(path)
		if err != nil {
			t.Fatalf("load %s: %v", name, err)
		}
		entries = append(entries, patchDepEntry{
			id:        patchID(pf, path),
			label:     name,
			requires:  pf.Requires,
			conflicts: pf.Conflicts,
		})
		items = append(items, patchItem{name: name, pf: pf})
	}
	if err := validatePatchDeps(entries); err != nil {
		t.Fatalf("validatePatchDeps: %v", err)
	}

	// Build a synthetic 0x60000 MAIN image seeded with each region's expect bytes
	// and apply every patch sequentially while checking for overlapping writes.
	img := bytes.Repeat([]byte{0xFF}, imageSize)
	owner := make([]string, imageSize)
	for _, item := range items {
		tgt, ok := item.pf.Targets["main"]
		if !ok {
			t.Fatalf("%s missing main target", item.name)
		}
		for _, r := range tgt.Regions {
			off64, err := strconv.ParseInt(strings.TrimSpace(r.Offset), 0, 64)
			if err != nil {
				t.Fatalf("%s offset %q: %v", item.name, r.Offset, err)
			}
			off := int(off64)
			want, err := hex.DecodeString(strings.TrimSpace(r.Hex))
			if err != nil {
				t.Fatalf("%s hex at %s: %v", item.name, r.Offset, err)
			}
			exp, err := hex.DecodeString(strings.TrimSpace(r.Expect))
			if err != nil {
				t.Fatalf("%s expect at %s: %v", item.name, r.Offset, err)
			}
			if len(exp) != len(want) {
				t.Fatalf("%s at %s: expect len %d != hex len %d", item.name, r.Offset, len(exp), len(want))
			}
			for i := 0; i < len(want); i++ {
				img[off+i] = exp[i]
			}
		}
	}
	for _, item := range items {
		tgt := item.pf.Targets["main"]
		for _, r := range tgt.Regions {
			off64, _ := strconv.ParseInt(strings.TrimSpace(r.Offset), 0, 64)
			off := int(off64)
			want, _ := hex.DecodeString(strings.TrimSpace(r.Hex))
			exp, _ := hex.DecodeString(strings.TrimSpace(r.Expect))
			if !bytes.Equal(img[off:off+len(exp)], exp) {
				t.Fatalf("%s at 0x%05X: expect mismatch", item.name, off)
			}
			for i := 0; i < len(want); i++ {
				if prev := owner[off+i]; prev != "" {
					t.Fatalf("MAIN byte 0x%05X written by both %s and %s", off+i, prev, item.name)
				}
				owner[off+i] = item.name
			}
			copy(img[off:off+len(want)], want)
		}
	}

	if got := hex.EncodeToString(img[0xce82:0xce86]); got != "5a02f480" {
		t.Errorf("0xCE82 hook = %s, want 5a02f480 (jmp 0x2F480)", got)
	}
	erased := []byte{0xFF, 0xFF, 0xFF, 0xFF}
	for slot, addr := range []int{0x2f7f0, 0x2f7f4, 0x2f7f8} {
		if bytes.Equal(img[addr:addr+4], erased) {
			t.Errorf("keyhook-chain TABLE[%d] @0x%05X is still erased", slot, addr)
		}
	}
}
