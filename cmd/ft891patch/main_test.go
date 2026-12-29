package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A "dat" patch must round-trip a variable-length image that GROWS: make it from a
// base/mod pair, apply it back to the base, and get the modified file byte-for-byte.
func TestDatRoundTripGrows(t *testing.T) {
	dir := t.TempDir()
	base := make([]byte, 64)
	for i := range base {
		base[i] = byte(i)
	}
	// mod: same length prefix with two in-place edits, then 20 appended bytes (a grow),
	// plus a changed "header" at the front (like the .dat length/checksum fields).
	mod := append([]byte(nil), base...)
	mod[0], mod[1] = 0xAA, 0xBB // "header" edit
	mod[40] = 0x99              // an in-place hook edit
	tail := []byte("APPENDED-CAVE-BYTES!")
	mod = append(mod, tail...) // grow 64 -> 84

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
	foundAppend := false
	for _, r := range tgt.Regions {
		if r.Offset == "0x40" {
			foundAppend = true
			if r.Expect != "" {
				t.Errorf("append region carries an expect (%q); it should not", r.Expect)
			}
		}
	}
	if !foundAppend {
		t.Errorf("no append region at 0x40")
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

func TestPerTargetRequires(t *testing.T) {
	dir := t.TempDir()
	mainBase := bytes.Repeat([]byte{0xFF}, imageSize)
	mainBase[0x10] = 0xAA
	panelBase := bytes.Repeat([]byte{0xFF}, imageSize)
	panelBase[0x10] = 0x55

	mainPath := filepath.Join(dir, "main.bin")
	panelPath := filepath.Join(dir, "panel.bin")
	mustWrite(t, mainPath, mainBase)
	mustWrite(t, panelPath, panelBase)

	busPath := filepath.Join(dir, "ft891_key_bus.patch.json")
	writeTestPatch(t, busPath, PatchFile{
		ID:      "key-bus",
		Name:    "Key Bus",
		Version: "0.1",
		Targets: map[string]Target{"main": makeFlatTarget(mainBase, 0x2F100, []byte{0x54, 0x70})},
	})

	mainReqs := []string{"key-bus"}
	panelReqs := []string{}
	ecoMain := makeFlatTarget(mainBase, 0x2F200, []byte{0x11, 0x22})
	ecoMain.Requires = &mainReqs
	ecoPanel := makeFlatTarget(panelBase, 0x10000, []byte{0x33, 0x44})
	ecoPanel.Requires = &panelReqs

	ecoPath := filepath.Join(dir, "eco_dim.patch.json")
	writeTestPatch(t, ecoPath, PatchFile{
		ID:       "eco-dim",
		Name:     "Eco Dim",
		Version:  "0.1",
		Requires: []string{"key-bus"},
		Targets: map[string]Target{
			"main":  ecoMain,
			"panel": ecoPanel,
		},
	})

	// Standalone PANEL application succeeds because targets.panel.requires is [].
	outPanel := filepath.Join(dir, "out_panel.bin")
	if err := cmdPatch([]string{"-in", panelPath, "-patch", ecoPath, "-out", outPanel}); err != nil {
		t.Fatalf("standalone PANEL patch with empty per-target requires failed: %v", err)
	}
	gotPanel, err := os.ReadFile(outPanel)
	if err != nil {
		t.Fatal(err)
	}
	if gotPanel[0x10000] != 0x33 || gotPanel[0x10001] != 0x44 {
		t.Fatalf("PANEL patch bytes not written")
	}

	// Passing a MAIN-only dependency alongside eco-dim for PANEL skips the MAIN-only patch and succeeds.
	outPanelWithBus := filepath.Join(dir, "out_panel_with_bus.bin")
	if err := cmdPatch([]string{"-in", panelPath, "-target", "panel", "-patch", busPath, "-patch", ecoPath, "-out", outPanelWithBus}); err != nil {
		t.Fatalf("PANEL stack with skipped MAIN-only dependency failed: %v", err)
	}

	// MAIN still requires key-bus.
	outMainMissing := filepath.Join(dir, "out_main_missing.bin")
	if err := cmdPatch([]string{"-in", mainPath, "-patch", ecoPath, "-out", outMainMissing}); err == nil || !strings.Contains(err.Error(), `requires patch "key-bus"`) {
		t.Fatalf("expected missing key-bus on MAIN, got %v", err)
	}

	// MAIN succeeds when key-bus is included.
	outMainOk := filepath.Join(dir, "out_main_ok.bin")
	if err := cmdPatch([]string{"-in", mainPath, "-patch", busPath, "-patch", ecoPath, "-out", outMainOk}); err != nil {
		t.Fatalf("MAIN stack with key-bus failed: %v", err)
	}

	// Omitted per-target requires (nil) falls back to top-level requires.
	legacyPath := filepath.Join(dir, "legacy_dual.patch.json")
	writeTestPatch(t, legacyPath, PatchFile{
		ID:       "legacy-dual",
		Name:     "Legacy Dual",
		Version:  "0.1",
		Requires: []string{"key-bus"},
		Targets: map[string]Target{
			"main":  makeFlatTarget(mainBase, 0x2F300, []byte{0x55}),
			"panel": makeFlatTarget(panelBase, 0x10100, []byte{0x66}),
		},
	})
	outLegacyPanel := filepath.Join(dir, "out_legacy_panel.bin")
	if err := cmdPatch([]string{"-in", panelPath, "-patch", legacyPath, "-out", outLegacyPanel}); err == nil || !strings.Contains(err.Error(), `requires patch "key-bus"`) {
		t.Fatalf("expected legacy dual patch without target.requires to inherit top-level requires on PANEL, got %v", err)
	}

	// Target-specific dependency on PANEL is enforced when non-empty.
	panelBusPath := filepath.Join(dir, "panel_bus.patch.json")
	writeTestPatch(t, panelBusPath, PatchFile{
		ID:      "panel-bus",
		Name:    "Panel Bus",
		Version: "0.1",
		Targets: map[string]Target{"panel": makeFlatTarget(panelBase, 0x10200, []byte{0x77})},
	})
	panelBusReqs := []string{"panel-bus"}
	panelNeedsBus := makeFlatTarget(panelBase, 0x10300, []byte{0x88})
	panelNeedsBus.Requires = &panelBusReqs
	panelDepPath := filepath.Join(dir, "panel_dep.patch.json")
	writeTestPatch(t, panelDepPath, PatchFile{
		ID:       "panel-dep",
		Name:     "Panel Dep",
		Version:  "0.1",
		Requires: []string{"key-bus", "panel-bus"},
		Targets: map[string]Target{
			"main":  ecoMain,
			"panel": panelNeedsBus,
		},
	})
	outPanelDepMissing := filepath.Join(dir, "out_panel_dep_missing.bin")
	if err := cmdPatch([]string{"-in", panelPath, "-patch", panelDepPath, "-out", outPanelDepMissing}); err == nil || !strings.Contains(err.Error(), `requires patch "panel-bus"`) {
		t.Fatalf("expected missing panel-bus on PANEL, got %v", err)
	}
	outPanelDepOk := filepath.Join(dir, "out_panel_dep_ok.bin")
	if err := cmdPatch([]string{"-in", panelPath, "-patch", panelBusPath, "-patch", panelDepPath, "-out", outPanelDepOk}); err != nil {
		t.Fatalf("PANEL stack with satisfied per-target panel-bus failed: %v", err)
	}
}
