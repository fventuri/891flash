package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"path/filepath"
	"testing"
)

func TestSFLValidation(t *testing.T) {
	image := bytes.Repeat([]byte{255}, imageSize)
	image[0] = 1
	image[0x10000] = 2
	raw := encodeSFL(image, nil, headerMeta{})
	for _, sep := range []string{"\r\n", "\n"} {
		got, header, err := decodeSFL(bytes.ReplaceAll(raw, []byte("\r\n"), []byte(sep)))
		if err != nil || !bytes.Equal(got, image) {
			t.Fatalf("separator %q: %v", sep, err)
		}
		got[0]++
		if _, _, err := decodeSFL(encodeSFL(got, header, headerMeta{})); err != nil {
			t.Fatalf("refresh header: %v", err)
		}
	}
	checksum := []byte(fmt.Sprintf("%08X(", imageSum(image)))
	start := bytes.Index(raw, []byte("VS"))
	lines := bytes.Split(raw[start:], []byte("\r\n"))
	bad := bytes.Clone(raw)
	bad[start+2+len(lines[0])+len(lines[1])-1]++
	for name, in := range map[string][]byte{
		"empty": nil, "no VS": raw[:start], "only VS": raw[:start+len(lines[0])],
		"bad record": bad, "missing end": raw[:len(raw)-len(lines[len(lines)-2])-2],
		"header sum":       bytes.Replace(raw, checksum, []byte("00000000("), 1),
		"malformed header": bytes.Replace(raw, checksum, []byte("foo("), 1),
		"no header":        raw[start:], "trailing data": append(bytes.Clone(raw), 'x'),
	} {
		if _, _, err := decodeSFL(in); err == nil {
			t.Errorf("accepted %s", name)
		}
	}
}

func TestSRecordBoundsAndChecksum(t *testing.T) {
	for _, rec := range []string{"", "S1", "S1zz", "S100", "S101FE", "S1030000FE", "S1030000FC00", "S0030000FB", "S9030000FB", buildSrec('2', imageSize, []byte{1}), buildSrec('2', imageSize-1, []byte{1, 2}), "S306FFFFFFFF00FD"} {
		if _, _, _, err := parseSrec(rec); err == nil {
			t.Errorf("accepted %q", rec)
		}
	}
	if _, a, d, err := parseSrec(buildSrec('2', imageSize-1, []byte{1})); err != nil || a != imageSize-1 || len(d) != 1 {
		t.Fatalf("last byte: %v", err)
	}
}

func TestExplicitTargetAndStack(t *testing.T) {
	dir := t.TempDir()
	base := make([]byte, imageSize)
	in := filepath.Join(dir, "in.bin")
	mustWrite(t, in, base)
	patch := func(name, hash string, size int, offset string) string {
		p := PatchFile{Targets: map[string]Target{"main": {BaseSHA256: hash, BaseSize: size, Regions: []Region{{Offset: offset, Hex: "01", Expect: "00"}}}}}
		data, err := json.Marshal(p)
		if err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(dir, name)
		mustWrite(t, path, data)
		return path
	}
	run := func(paths ...string) error {
		args := []string{"-in", in, "-out", filepath.Join(dir, "out.bin"), "-target", "main"}
		for _, p := range paths {
			args = append(args, "-patch", p)
		}
		return cmdPatch(args)
	}
	hash := sha256hex(base)
	a := patch("a", hash, imageSize, "0x0")
	b := patch("b", hash, imageSize, "0x1")
	if err := run(a, b); err != nil {
		t.Fatal(err)
	}
	for _, p := range []string{patch("hash", "bad", imageSize, "0x1"), patch("empty", "", imageSize, "0x1"), patch("size", hash, imageSize-1, "0x1"), patch("ambiguous", hash, imageSize, "10"), patch("overflow", hash, imageSize, "0x7fffffffffffffff")} {
		if run(p) == nil || run(a, p) == nil {
			t.Errorf("accepted %s", p)
		}
	}
	// A truncated file must not pass just because its missing tail was erased.
	base[len(base)-1] = 0xff
	mustWrite(t, in, base[:len(base)-1])
	if run(patch("short", sha256hex(base), imageSize, "0x0")) == nil {
		t.Fatal("accepted short BIN after implicit padding")
	}
}
