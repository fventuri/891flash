package main

import (
	"bytes"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func makeSyntheticDSP(entry uint32, sections []dspSection) []byte {
	return serializeDSP(entry, sections)
}

// A "dat" patch must round-trip a variable-length image that GROWS: make it from a
// base/mod pair, apply it back to the base, and get the modified file byte-for-byte.
func TestDatRoundTripGrows(t *testing.T) {
	dir := t.TempDir()
	stockData := make([]byte, 64)
	for i := range stockData {
		stockData[i] = byte(i + 1)
	}
	base := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: stockData},
	})

	// mod: in-place hook edit inside the stock section + an appended L2 cave section.
	modData := append([]byte(nil), stockData...)
	modData[40] = 0x99
	cave := []byte("APPENDED-CAVE-16")
	mod := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: modData},
		{addr: 0x1183f000, data: cave},
	})

	basePath := filepath.Join(dir, "base.dat")
	modPath := filepath.Join(dir, "mod.dat")
	patchPath := filepath.Join(dir, "p.patch.json")
	outPath := filepath.Join(dir, "out.dat")
	mustWrite(t, basePath, base)
	mustWrite(t, modPath, mod)

	if err := cmdMake([]string{"-base", basePath, "-mod", modPath, "-patch", patchPath, "-label", "dsp"}); err != nil {
		t.Fatalf("make: %v", err)
	}

	// The patch must declare the dat format and the grown size.
	pf, err := loadPatch(patchPath)
	if err != nil {
		t.Fatalf("loadPatch: %v", err)
	}
	tgt, ok := pf.Targets["dsp"]
	if !ok {
		t.Fatalf("no dsp target")
	}
	if tgt.Format != "dat" {
		t.Errorf("format = %q, want dat", tgt.Format)
	}
	if tgt.BaseSize != len(base) || tgt.ResultSize != len(mod) {
		t.Errorf("sizes base=%d result=%d, want %d/%d", tgt.BaseSize, tgt.ResultSize, len(base), len(mod))
	}
	// The appended tail must be a region at offset==base_size with no expect.
	wantAppendOff := fmt.Sprintf("0x%x", len(base))
	foundAppend := false
	for _, r := range tgt.Regions {
		if r.Offset == wantAppendOff {
			foundAppend = true
			if r.Expect != "" {
				t.Errorf("append region carries an expect (%q); it should not", r.Expect)
			}
		}
	}
	if !foundAppend {
		t.Errorf("no append region at %s", wantAppendOff)
	}

	// Apply and compare.
	if err := cmdPatch([]string{"-in", basePath, "-patch", patchPath, "-out", outPath}); err != nil {
		t.Fatalf("patch: %v", err)
	}
	got, err := os.ReadFile(outPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, mod) {
		t.Fatalf("round-trip mismatch: got %d bytes, want %d", len(got), len(mod))
	}
}

// A dat patch that would shrink the image is rejected by make (not supported).
func TestDatShrinkRejected(t *testing.T) {
	dir := t.TempDir()
	basePath := filepath.Join(dir, "base.dat")
	modPath := filepath.Join(dir, "mod.dat")
	mustWrite(t, basePath, make([]byte, 64))
	mustWrite(t, modPath, make([]byte, 40))
	err := cmdMake([]string{"-base", basePath, "-mod", modPath, "-patch", filepath.Join(dir, "p.json"), "-label", "dsp"})
	if err == nil {
		t.Fatalf("expected an error for a shrinking dat patch")
	}
}

// A flat (0x60000) patch still round-trips through make/patch unchanged.
func TestFlatRoundTrip(t *testing.T) {
	dir := t.TempDir()
	base := bytes.Repeat([]byte{0xFF}, imageSize)
	for i := 0; i < 0x100; i++ {
		base[i] = byte(i)
	}
	mod := append([]byte(nil), base...)
	mod[0x10] = 0x5E
	mod[0x2F130] = 0x42 // a "cave" byte up in the 0xFF arena

	basePath := filepath.Join(dir, "base.bin")
	modPath := filepath.Join(dir, "mod.bin")
	patchPath := filepath.Join(dir, "p.json")
	outPath := filepath.Join(dir, "out.bin")
	mustWrite(t, basePath, base)
	mustWrite(t, modPath, mod)

	if err := cmdMake([]string{"-base", basePath, "-mod", modPath, "-patch", patchPath, "-label", "main"}); err != nil {
		t.Fatalf("make: %v", err)
	}
	pf, _ := loadPatch(patchPath)
	if pf.Targets["main"].Format != "" {
		t.Errorf("flat target should have empty format, got %q", pf.Targets["main"].Format)
	}
	if pf.Targets["main"].BaseSize != imageSize {
		t.Errorf("flat base_size = %d, want %d", pf.Targets["main"].BaseSize, imageSize)
	}
	if err := cmdPatch([]string{"-in", basePath, "-patch", patchPath, "-out", outPath}); err != nil {
		t.Fatalf("patch: %v", err)
	}
	got, _ := os.ReadFile(outPath)
	if !bytes.Equal(got, mod) {
		t.Fatalf("flat round-trip mismatch")
	}
}

func mustWrite(t *testing.T, path string, b []byte) {
	t.Helper()
	if err := os.WriteFile(path, b, 0644); err != nil {
		t.Fatal(err)
	}
}

func writeTestPatch(t *testing.T, path string, pf PatchFile) {
	t.Helper()
	buf, err := json.MarshalIndent(pf, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	mustWrite(t, path, buf)
}

func makeFlatTarget(base []byte, off int, data []byte) Target {
	return Target{
		BaseName:   "base.bin",
		BaseSize:   len(base),
		BaseSHA256: sha256hex(base),
		Regions: []Region{
			{
				Offset: "0x" + strings.TrimLeft(hex.EncodeToString([]byte{byte(off >> 16), byte(off >> 8), byte(off)}), "0"),
				Expect: hex.EncodeToString(base[off : off+len(data)]),
				Hex:    hex.EncodeToString(data),
			},
		},
	}
}

func TestPatchIDDerivation(t *testing.T) {
	cases := []struct {
		id   string
		path string
		want string
	}{
		{"key-bus", "/tmp/anything.json", "key-bus"},
		{"Key_Bus", "/tmp/anything.json", "key-bus"},
		{"", "/tmp/ft891_bandupdown.patch.json", "bandupdown"},
		{"", "/tmp/ft891_ifshift_preserve.patch.json", "ifshift-preserve"},
		{"", "/tmp/ft891-key-bus.patch.json", "key-bus"},
		{"", "/tmp/custom_mod.json", "custom-mod"},
	}
	for _, tc := range cases {
		got := patchID(&PatchFile{ID: tc.id}, tc.path)
		if got != tc.want {
			t.Errorf("patchID(%q, %q) = %q, want %q", tc.id, tc.path, got, tc.want)
		}
	}
}

func TestRequiresAndConflicts(t *testing.T) {
	dir := t.TempDir()
	base := bytes.Repeat([]byte{0xFF}, imageSize)
	base[0x10] = 0xAA
	basePath := filepath.Join(dir, "base.bin")
	mustWrite(t, basePath, base)

	busPath := filepath.Join(dir, "ft891_key_bus.patch.json")
	writeTestPatch(t, busPath, PatchFile{
		Name:    "Key Bus",
		Version: "0.1",
		Targets: map[string]Target{"main": makeFlatTarget(base, 0x2F100, []byte{0x54, 0x70})},
	})

	favPath := filepath.Join(dir, "menu_favorites.patch.json")
	writeTestPatch(t, favPath, PatchFile{
		ID:       "menu-favorites",
		Name:     "Menu Favorites",
		Version:  "0.2",
		Requires: []string{"key-bus"},
		Targets:  map[string]Target{"main": makeFlatTarget(base, 0x2F200, []byte{0x01, 0x02})},
	})

	altPath := filepath.Join(dir, "alt_favorites.patch.json")
	writeTestPatch(t, altPath, PatchFile{
		ID:        "alt-favorites",
		Name:      "Alt Favorites",
		Version:   "0.1",
		Requires:  []string{"key-bus"},
		Conflicts: []string{"menu-favorites"},
		Targets:   map[string]Target{"main": makeFlatTarget(base, 0x2F300, []byte{0x03, 0x04})},
	})

	// Missing required patch fails before writing output.
	outMissing := filepath.Join(dir, "out_missing.bin")
	err := cmdPatch([]string{"-in", basePath, "-patch", favPath, "-out", outMissing})
	if err == nil || !strings.Contains(err.Error(), `requires patch "key-bus"`) {
		t.Fatalf("expected missing-requires error, got %v", err)
	}
	if _, statErr := os.Stat(outMissing); !os.IsNotExist(statErr) {
		t.Fatalf("output file should not be written when dependency check fails")
	}

	// Satisfied requires succeeds in EITHER flag order (using filename-derived ID for key-bus).
	for i, order := range [][]string{{busPath, favPath}, {favPath, busPath}} {
		outPath := filepath.Join(dir, "out_ok_"+string(rune('a'+i))+".bin")
		args := []string{"-in", basePath, "-patch", order[0], "-patch", order[1], "-out", outPath}
		if err := cmdPatch(args); err != nil {
			t.Fatalf("order %d failed: %v", i, err)
		}
		got, err := os.ReadFile(outPath)
		if err != nil {
			t.Fatal(err)
		}
		if got[0x2F100] != 0x54 || got[0x2F200] != 0x01 {
			t.Fatalf("order %d did not apply both patches", i)
		}
	}

	// One-sided conflicts declaration still rejects stacking in either order.
	for _, order := range [][]string{{busPath, favPath, altPath}, {busPath, altPath, favPath}} {
		outConflict := filepath.Join(dir, "out_conflict.bin")
		args := []string{"-in", basePath, "-patch", order[0], "-patch", order[1], "-patch", order[2], "-out", outConflict}
		err := cmdPatch(args)
		if err == nil || !strings.Contains(err.Error(), "conflicts with") {
			t.Fatalf("expected conflict error, got %v", err)
		}
	}

	// Non-target patch (panel-only) is skipped cleanly when patching main.
	panelOnlyPath := filepath.Join(dir, "panel_only.patch.json")
	writeTestPatch(t, panelOnlyPath, PatchFile{
		ID:       "panel-mod",
		Name:     "Panel Mod",
		Requires: []string{"panel-base"},
		Targets:  map[string]Target{"panel": makeFlatTarget(base, 0x10000, []byte{0x99})},
	})
	outSkip := filepath.Join(dir, "out_skip.bin")
	if err := cmdPatch([]string{"-in", basePath, "-patch", busPath, "-patch", panelOnlyPath, "-out", outSkip}); err != nil {
		t.Fatalf("non-target patch should be skipped cleanly: %v", err)
	}

	// A main-only prerequisite still satisfies the requires of a multi-board patch
	// when applying that patch's panel target: the prerequisite is skipped for panel
	// (no panel target) but is part of the declared build set.
	panelBase := bytes.Repeat([]byte{0xFF}, imageSize)
	panelBase[0x20] = 0xBB
	panelBasePath := filepath.Join(dir, "panel_base.bin")
	mustWrite(t, panelBasePath, panelBase)
	prereqPath := filepath.Join(dir, "ft891_keyhook_chain.patch.json")
	writeTestPatch(t, prereqPath, PatchFile{
		ID:      "keyhook-chain",
		Name:    "Key Hook Chain",
		Targets: map[string]Target{"main": makeFlatTarget(base, 0x2F500, []byte{0x5A})},
	})
	multiPath := filepath.Join(dir, "ft891_feature.patch.json")
	writeTestPatch(t, multiPath, PatchFile{
		ID:       "feature",
		Name:     "Multi-board Feature",
		Requires: []string{"keyhook-chain"},
		Targets: map[string]Target{
			"main":  makeFlatTarget(base, 0x2F600, []byte{0x11}),
			"panel": makeFlatTarget(panelBase, 0x2F700, []byte{0x22}),
		},
	})
	// panel target applies when the main-only prerequisite is present in the set.
	outPanel := filepath.Join(dir, "out_panel.bin")
	if err := cmdPatch([]string{"-in", panelBasePath, "-patch", prereqPath, "-patch", multiPath, "-target", "panel", "-out", outPanel}); err != nil {
		t.Fatalf("panel target with main-only prerequisite in set should apply: %v", err)
	}
	// ...but is still rejected when the prerequisite is omitted entirely.
	err = cmdPatch([]string{"-in", panelBasePath, "-patch", multiPath, "-target", "panel", "-out", filepath.Join(dir, "out_panel_bad.bin")})
	if err == nil || !strings.Contains(err.Error(), `requires patch "keyhook-chain"`) {
		t.Fatalf("panel target without prerequisite should be rejected, got %v", err)
	}
}

func TestParseDSPMalformed(t *testing.T) {
	valid := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: []byte{1, 2, 3, 4, 5, 6, 7, 8}},
	})
	if _, err := parseDSP(valid); err != nil {
		t.Fatalf("valid DSP rejected: %v", err)
	}

	put := binary.LittleEndian.PutUint32
	rehash := func(b []byte) []byte {
		put(b[0:4], uint32(len(b)))
		put(b[4:8], imageSum(b[8:]))
		return b
	}

	cases := map[string][]byte{
		"empty": nil,
		"short": valid[:12],
		"bad length": func() []byte {
			b := append([]byte(nil), valid...)
			put(b[0:4], uint32(len(b)-1))
			return b
		}(),
		"bad checksum": func() []byte {
			b := append([]byte(nil), valid...)
			b[4] ^= 0xff
			return b
		}(),
		"entry zero": func() []byte {
			b := append([]byte(nil), valid...)
			put(b[8:12], 0)
			return rehash(b)
		}(),
		"entry outside sections": func() []byte {
			b := append([]byte(nil), valid...)
			put(b[8:12], 0x11803000)
			return rehash(b)
		}(),
		"trailing bytes after terminator": func() []byte {
			b := append(append([]byte(nil), valid...), 0, 0, 0, 0)
			return rehash(b)
		}(),
		"missing terminator": func() []byte {
			b := append([]byte(nil), valid[:len(valid)-4]...)
			return rehash(b)
		}(),
		"unaligned addr": func() []byte {
			b := append([]byte(nil), valid...)
			put(b[8:12], 0x11802002)
			put(b[16:20], 0x11802002)
			return rehash(b)
		}(),
		"unaligned size": func() []byte {
			b := make([]byte, 12+8+6+4)
			put(b[8:12], 0x11802000)
			put(b[12:16], 6)
			put(b[16:20], 0x11802000)
			return rehash(b)
		}(),
		"below L2": func() []byte {
			b := append([]byte(nil), valid...)
			put(b[8:12], 0x117ffffc)
			put(b[16:20], 0x117ffffc)
			return rehash(b)
		}(),
		"above L2": func() []byte {
			b := append([]byte(nil), valid...)
			put(b[8:12], 0x1183fffc)
			put(b[16:20], 0x1183fffc)
			return rehash(b)
		}(),
		"l2_unloaded_low start": makeSyntheticDSP(0x11802000, []dspSection{
			{addr: 0x11800000, data: make([]byte, 4)},
			{addr: 0x11802000, data: make([]byte, 8)},
		}),
		"l2_unloaded_low end": makeSyntheticDSP(0x11802000, []dspSection{
			{addr: 0x11801ffc, data: make([]byte, 4)},
			{addr: 0x11802000, data: make([]byte, 8)},
		}),
		"overlapping sections": makeSyntheticDSP(0x11802000, []dspSection{
			{addr: 0x11802000, data: make([]byte, 16)},
			{addr: 0x11802008, data: make([]byte, 16)},
		}),
	}
	for name, data := range cases {
		if _, err := parseDSP(data); err == nil {
			t.Errorf("parseDSP accepted malformed case %q", name)
		}
	}
}

func TestDatL2SoloAndStacking(t *testing.T) {
	dir := t.TempDir()
	sec0 := bytes.Repeat([]byte{0x11}, 64)
	sec1 := bytes.Repeat([]byte{0x22}, 32)
	stock := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: sec0},
		{addr: 0x11810000, data: sec1},
	})
	stockPath := filepath.Join(dir, "stock.dat")
	mustWrite(t, stockPath, stock)
	stockHash := sha256hex(stock)

	// Expected solo output for patch A.
	sec0A := append([]byte(nil), sec0...)
	copy(sec0A[0x10:], []byte{0xaa, 0xbb, 0xcc})
	caveA := bytes.Repeat([]byte{0xa1}, 16)
	wantSoloA := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: sec0A},
		{addr: 0x11810000, data: sec1},
		{addr: 0x1183e000, data: caveA},
	})

	patchAPath := filepath.Join(dir, "mod_a.patch.json")
	writeTestPatch(t, patchAPath, PatchFile{
		ID:            "mod-a",
		Name:          "Mod A",
		Version:       "1.0",
		DSPRelease:    json.RawMessage(`"02-05"`),
		HardwareGuard: json.RawMessage(`{"min_dsp":"02-05"}`),
		Targets: map[string]Target{
			"dsp": {
				Format:        "dat-l2",
				BaseName:      "stock.dat",
				BaseSize:      len(stock),
				BaseSHA256:    stockHash,
				ResultSHA256:  sha256hex(wantSoloA),
				DSPRelease:    json.RawMessage(`"02-05"`),
				HardwareGuard: json.RawMessage(`{"verified":true}`),
				Sections:      []DSPSection{{Address: "0x1183e000", Hex: hex.EncodeToString(caveA)}},
				Regions:       []Region{{Offset: "0x11802010", Expect: "111111", Hex: "aabbcc"}},
			},
		},
	})

	// Verify optional metadata survives loadPatch round-trip.
	loadedA, err := loadPatch(patchAPath)
	if err != nil {
		t.Fatalf("loadPatch A: %v", err)
	}
	var compactGuard bytes.Buffer
	if err := json.Compact(&compactGuard, loadedA.Targets["dsp"].HardwareGuard); err != nil {
		t.Fatalf("compact hardware_guard: %v", err)
	}
	if string(loadedA.DSPRelease) != `"02-05"` || compactGuard.String() != `{"verified":true}` {
		t.Fatalf("optional metadata lost: %s / %s", loadedA.DSPRelease, compactGuard.String())
	}

	// Solo dat-l2.
	outSolo := filepath.Join(dir, "solo_a.dat")
	if err := cmdPatch([]string{"-in", stockPath, "-patch", patchAPath, "-out", outSolo}); err != nil {
		t.Fatalf("solo dat-l2 failed: %v", err)
	}
	gotSolo, _ := os.ReadFile(outSolo)
	if !bytes.Equal(gotSolo, wantSoloA) {
		t.Fatalf("solo dat-l2 mismatch")
	}

	// Patch B (dat-l2) targeting sec1 and a separate L2 cave.
	caveB := bytes.Repeat([]byte{0xb2}, 12)
	patchBPath := filepath.Join(dir, "mod_b.patch.json")
	writeTestPatch(t, patchBPath, PatchFile{
		ID:      "mod-b",
		Name:    "Mod B",
		Version: "1.0",
		Targets: map[string]Target{
			"dsp": {
				Format:     "dat-l2",
				BaseName:   "stock.dat",
				BaseSize:   len(stock),
				BaseSHA256: stockHash,
				Sections:   []DSPSection{{Address: "0x1183d000", Hex: hex.EncodeToString(caveB)}},
				Regions:    []Region{{Offset: "0x11810004", Expect: "2222", Hex: "ddee"}},
			},
		},
	})

	// Stack dat-l2 + dat-l2 in BOTH orders.
	for idx, order := range [][]string{{patchAPath, patchBPath}, {patchBPath, patchAPath}} {
		outStack := filepath.Join(dir, fmt.Sprintf("stack_%d.dat", idx))
		if err := cmdPatch([]string{"-in", stockPath, "-patch", order[0], "-patch", order[1], "-out", outStack}); err != nil {
			t.Fatalf("dat-l2 stack order %d failed: %v", idx, err)
		}
		got, err := os.ReadFile(outStack)
		if err != nil {
			t.Fatal(err)
		}
		parsed, err := parseDSP(got)
		if err != nil {
			t.Fatalf("stack order %d produced invalid DSP: %v", idx, err)
		}
		if len(parsed.sections) != 4 {
			t.Fatalf("stack order %d: got %d sections, want 4", idx, len(parsed.sections))
		}
		if !bytes.Equal(parsed.sections[0].data[0x10:0x13], []byte{0xaa, 0xbb, 0xcc}) {
			t.Fatalf("stack order %d: missing mod A hook", idx)
		}
		if !bytes.Equal(parsed.sections[1].data[0x04:0x06], []byte{0xdd, 0xee}) {
			t.Fatalf("stack order %d: missing mod B hook", idx)
		}
		byAddr := map[uint32][]byte{}
		for _, s := range parsed.sections[2:] {
			byAddr[s.addr] = s.data
		}
		if !bytes.Equal(byAddr[0x1183e000], caveA) || !bytes.Equal(byAddr[0x1183d000], caveB) {
			t.Fatalf("stack order %d: cave sections mismatch", idx)
		}
	}
}

func TestDatLegacyAndDatL2StackingBothOrders(t *testing.T) {
	dir := t.TempDir()
	sec0 := bytes.Repeat([]byte{0x33}, 64)
	stock := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: sec0},
	})
	stockPath := filepath.Join(dir, "stock.dat")
	mustWrite(t, stockPath, stock)

	// Build legacy "dat" patch via cmdMake (like ft891_scope.patch.json).
	legacyModSec0 := append([]byte(nil), sec0...)
	copy(legacyModSec0[0x08:], []byte{0x13, 0x9c, 0x60})
	legacyCave := bytes.Repeat([]byte{0x5a}, 24)
	legacyMod := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: legacyModSec0},
		{addr: 0x1183f000, data: legacyCave},
	})
	legacyModPath := filepath.Join(dir, "legacy_mod.dat")
	mustWrite(t, legacyModPath, legacyMod)
	legacyPatchPath := filepath.Join(dir, "legacy.patch.json")
	if err := cmdMake([]string{"-base", stockPath, "-mod", legacyModPath, "-patch", legacyPatchPath, "-label", "dsp", "-format", "dat"}); err != nil {
		t.Fatalf("make legacy dat: %v", err)
	}

	// Build dat-l2 patch on disjoint hook + cave.
	l2Cave := bytes.Repeat([]byte{0xc3}, 16)
	l2PatchPath := filepath.Join(dir, "l2.patch.json")
	writeTestPatch(t, l2PatchPath, PatchFile{
		ID:      "l2-mod",
		Name:    "L2 Mod",
		Version: "1.0",
		Targets: map[string]Target{
			"dsp": {
				Format:     "dat-l2",
				BaseName:   "stock.dat",
				BaseSize:   len(stock),
				BaseSHA256: sha256hex(stock),
				Sections:   []DSPSection{{Address: "0x1183e000", Hex: hex.EncodeToString(l2Cave)}},
				Regions:    []Region{{Offset: "0x11802020", Expect: "3333", Hex: "7788"}},
			},
		},
	})

	// Stack in BOTH orders: [legacy, l2] and [l2, legacy].
	for idx, order := range [][]string{{legacyPatchPath, l2PatchPath}, {l2PatchPath, legacyPatchPath}} {
		outPath := filepath.Join(dir, fmt.Sprintf("mixed_%d.dat", idx))
		if err := cmdPatch([]string{"-in", stockPath, "-patch", order[0], "-patch", order[1], "-out", outPath}); err != nil {
			t.Fatalf("mixed order %d failed: %v", idx, err)
		}
		got, _ := os.ReadFile(outPath)
		parsed, err := parseDSP(got)
		if err != nil {
			t.Fatalf("mixed order %d invalid DSP: %v", idx, err)
		}
		if len(parsed.sections) != 3 {
			t.Fatalf("mixed order %d: got %d sections, want 3", idx, len(parsed.sections))
		}
		if !bytes.Equal(parsed.sections[0].data[0x08:0x0b], []byte{0x13, 0x9c, 0x60}) {
			t.Fatalf("mixed order %d: missing legacy hook", idx)
		}
		if !bytes.Equal(parsed.sections[0].data[0x20:0x22], []byte{0x77, 0x88}) {
			t.Fatalf("mixed order %d: missing dat-l2 hook", idx)
		}
		byAddr := map[uint32][]byte{}
		for _, s := range parsed.sections[1:] {
			byAddr[s.addr] = s.data
		}
		if !bytes.Equal(byAddr[0x1183f000], legacyCave) || !bytes.Equal(byAddr[0x1183e000], l2Cave) {
			t.Fatalf("mixed order %d: cave sections mismatch", idx)
		}
	}

	// Legacy dat patch missing expect on its in-place hook must fail when stacked second.
	pfLegacyNoExp, _ := loadPatch(legacyPatchPath)
	tgt := pfLegacyNoExp.Targets["dsp"]
	for i := range tgt.Regions {
		tgt.Regions[i].Expect = ""
	}
	pfLegacyNoExp.Targets["dsp"] = tgt
	noExpPath := filepath.Join(dir, "legacy_noexp.patch.json")
	writeTestPatch(t, noExpPath, *pfLegacyNoExp)

	// Succeeds first, fails second.
	if err := cmdPatch([]string{"-in", stockPath, "-patch", noExpPath, "-patch", l2PatchPath, "-out", filepath.Join(dir, "ok_first.dat")}); err != nil {
		t.Fatalf("legacy without expect first should succeed: %v", err)
	}
	err := cmdPatch([]string{"-in", stockPath, "-patch", l2PatchPath, "-patch", noExpPath, "-out", filepath.Join(dir, "fail_second.dat")})
	if err == nil || !strings.Contains(err.Error(), `no "expect" bytes`) {
		t.Fatalf("expected missing expect error when legacy dat without expect is stacked second, got: %v", err)
	}
}

func TestDatL2ConflictsAndCeiling(t *testing.T) {
	dir := t.TempDir()
	sec0 := bytes.Repeat([]byte{0x44}, 64)
	stock := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: sec0},
	})
	stockPath := filepath.Join(dir, "stock.dat")
	mustWrite(t, stockPath, stock)
	stockHash := sha256hex(stock)

	mkPatch := func(name, id string, sections []DSPSection, regions []Region) string {
		p := filepath.Join(dir, name)
		writeTestPatch(t, p, PatchFile{
			ID:      id,
			Name:    id,
			Version: "1.0",
			Targets: map[string]Target{
				"dsp": {
					Format:     "dat-l2",
					BaseName:   "stock.dat",
					BaseSize:   len(stock),
					BaseSHA256: stockHash,
					Sections:   sections,
					Regions:    regions,
				},
			},
		})
		return p
	}

	// Hook overlap error (even when first patch writes the same byte value as stock).
	pHook1 := mkPatch("h1.json", "h1", nil, []Region{{Offset: "0x11802010", Expect: "4444", Hex: "4455"}})
	pHook2 := mkPatch("h2.json", "h2", nil, []Region{{Offset: "0x11802010", Expect: "44", Hex: "66"}})
	if err := cmdPatch([]string{"-in", stockPath, "-patch", pHook1, "-patch", pHook2, "-out", filepath.Join(dir, "hook_ov.dat")}); err == nil || !strings.Contains(err.Error(), "overlaps") {
		t.Fatalf("expected L2 hook overlap error, got: %v", err)
	}

	// Cave section overlap error.
	pCave1 := mkPatch("c1.json", "c1", []DSPSection{{Address: "0x1183e000", Hex: hex.EncodeToString(make([]byte, 16))}}, nil)
	pCave2 := mkPatch("c2.json", "c2", []DSPSection{{Address: "0x1183e008", Hex: hex.EncodeToString(make([]byte, 16))}}, nil)
	if err := cmdPatch([]string{"-in", stockPath, "-patch", pCave1, "-patch", pCave2, "-out", filepath.Join(dir, "cave_ov.dat")}); err == nil || !strings.Contains(err.Error(), "overlaps") {
		t.Fatalf("expected L2 cave overlap error, got: %v", err)
	}

	// Section targeting reserved l2_unloaded_low [0x11800000, 0x11802000).
	pLow := mkPatch("low.json", "low", []DSPSection{{Address: "0x11800020", Hex: hex.EncodeToString(make([]byte, 8))}}, nil)
	if err := cmdPatch([]string{"-in", stockPath, "-patch", pLow, "-out", filepath.Join(dir, "low.dat")}); err == nil || !strings.Contains(err.Error(), "l2_unloaded_low") {
		t.Fatalf("expected l2_unloaded_low error, got: %v", err)
	}

	// Section overlapping stock section.
	pStockOv := mkPatch("sov.json", "sov", []DSPSection{{Address: "0x11802020", Hex: hex.EncodeToString(make([]byte, 8))}}, nil)
	if err := cmdPatch([]string{"-in", stockPath, "-patch", pStockOv, "-out", filepath.Join(dir, "sov.dat")}); err == nil || !strings.Contains(err.Error(), "overlaps stock") {
		t.Fatalf("expected stock section overlap error, got: %v", err)
	}

	// Region outside stock sections.
	pOutReg := mkPatch("oreg.json", "oreg", nil, []Region{{Offset: "0x11830000", Expect: "00", Hex: "01"}})
	if err := cmdPatch([]string{"-in", stockPath, "-patch", pOutReg, "-out", filepath.Join(dir, "oreg.dat")}); err == nil || !strings.Contains(err.Error(), "stock DSP section") {
		t.Fatalf("expected region-outside-stock error, got: %v", err)
	}

	// EQ-sized (144,628 B) image stays inside the 192 KiB (3-sector) default ceiling.
	eqSizedStock := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: make([]byte, 124236)},
	})
	eqStockPath := filepath.Join(dir, "eq_stock.dat")
	mustWrite(t, eqStockPath, eqSizedStock)
	pEqLike := filepath.Join(dir, "eq_like.json")
	writeTestPatch(t, pEqLike, PatchFile{
		ID:      "eq-like",
		Name:    "EQ-like 3-sector DSP",
		Version: "1.0",
		Targets: map[string]Target{
			"dsp": {
				Format:     "dat-l2",
				BaseName:   "eq_stock.dat",
				BaseSize:   len(eqSizedStock),
				BaseSHA256: sha256hex(eqSizedStock),
				Sections: []DSPSection{
					{Address: "0x1183a000", Hex: hex.EncodeToString(make([]byte, 17312))},
					{Address: "0x1183f000", Hex: hex.EncodeToString(make([]byte, 1248))},
				},
			},
		},
	})
	outEqLike := filepath.Join(dir, "eq_like_out.dat")
	if err := cmdPatch([]string{"-in", eqStockPath, "-patch", pEqLike, "-out", outEqLike}); err != nil {
		t.Fatalf("expected 3-sector (~143 KiB) DSP patch to succeed by default, got: %v", err)
	}

	// 192 KiB (0x30000) ceiling enforced by default, overridable with -allow-oversize-dsp.
	bigStock := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: make([]byte, 0x2f000)},
	})
	bigStockPath := filepath.Join(dir, "big_stock.dat")
	mustWrite(t, bigStockPath, bigStock)
	pBigCave := filepath.Join(dir, "big_cave.json")
	writeTestPatch(t, pBigCave, PatchFile{
		ID:      "big-cave",
		Name:    "Big Cave",
		Version: "1.0",
		Targets: map[string]Target{
			"dsp": {
				Format:     "dat-l2",
				BaseName:   "big_stock.dat",
				BaseSize:   len(bigStock),
				BaseSHA256: sha256hex(bigStock),
				Sections:   []DSPSection{{Address: "0x11834000", Hex: hex.EncodeToString(make([]byte, 0x2000))}},
			},
		},
	})
	outBig := filepath.Join(dir, "big_out.dat")
	if err := cmdPatch([]string{"-in", bigStockPath, "-patch", pBigCave, "-out", outBig}); err == nil || !strings.Contains(err.Error(), "192 KiB") {
		t.Fatalf("expected 192 KiB ceiling error, got: %v", err)
	}
	if err := cmdPatch([]string{"-in", bigStockPath, "-patch", pBigCave, "-allow-oversize-dsp", "-out", outBig}); err != nil {
		t.Fatalf("expected -allow-oversize-dsp to succeed, got: %v", err)
	}
}

func TestMakeDatL2RoundTrip(t *testing.T) {
	dir := t.TempDir()
	sec0 := make([]byte, 64)
	for i := range sec0 {
		sec0[i] = byte(i + 0x10)
	}
	base := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: sec0},
	})
	modSec0 := append([]byte(nil), sec0...)
	modSec0[0x14] = 0xde
	modSec0[0x15] = 0xad
	cave := []byte{0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08}
	mod := makeSyntheticDSP(0x11802000, []dspSection{
		{addr: 0x11802000, data: modSec0},
		{addr: 0x1183e000, data: cave},
	})

	basePath := filepath.Join(dir, "base.dat")
	modPath := filepath.Join(dir, "mod.dat")
	patchPath := filepath.Join(dir, "mod.patch.json")
	outPath := filepath.Join(dir, "out.dat")
	mustWrite(t, basePath, base)
	mustWrite(t, modPath, mod)

	if err := cmdMake([]string{"-base", basePath, "-mod", modPath, "-patch", patchPath, "-label", "dsp", "-format", "dat-l2"}); err != nil {
		t.Fatalf("make -format dat-l2: %v", err)
	}
	pf, err := loadPatch(patchPath)
	if err != nil {
		t.Fatal(err)
	}
	tgt := pf.Targets["dsp"]
	if tgt.Format != "dat-l2" {
		t.Fatalf("format = %q, want dat-l2", tgt.Format)
	}
	if tgt.ResultSize != 0 {
		t.Fatalf("dat-l2 should omit result_size, got %d", tgt.ResultSize)
	}
	if len(tgt.Sections) != 1 || tgt.Sections[0].Address != "0x1183e000" {
		t.Fatalf("unexpected sections: %+v", tgt.Sections)
	}
	if len(tgt.Regions) != 1 || tgt.Regions[0].Offset != "0x11802014" || tgt.Regions[0].Hex != "dead" || tgt.Regions[0].Expect != "2425" {
		t.Fatalf("unexpected regions: %+v", tgt.Regions)
	}
	if err := cmdPatch([]string{"-in", basePath, "-patch", patchPath, "-out", outPath}); err != nil {
		t.Fatalf("patch dat-l2: %v", err)
	}
	got, _ := os.ReadFile(outPath)
	if !bytes.Equal(got, mod) {
		t.Fatalf("make -format dat-l2 round-trip mismatch")
	}

	// Malformed base .dat rejected by make -format dat-l2.
	badBasePath := filepath.Join(dir, "bad.dat")
	mustWrite(t, badBasePath, []byte("not-a-valid-dsp-dat"))
	if err := cmdMake([]string{"-base", badBasePath, "-mod", modPath, "-patch", filepath.Join(dir, "bad.json"), "-label", "dsp", "-format", "dat-l2"}); err == nil {
		t.Fatalf("expected make -format dat-l2 to reject malformed base .dat")
	}
}
