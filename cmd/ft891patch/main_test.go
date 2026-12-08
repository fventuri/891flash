package main

import (
	"bytes"
	"os"
	"path/filepath"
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
