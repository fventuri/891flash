// ft891patch - apply a JSON firmware patch to a Yaesu FT-891 firmware image,
// working directly on either a raw decoded .bin (what the mod author uses) or an
// official Yaesu .SFL file (what most people flash with YFSW023 on Windows).
//
// The JSON patch contains ONLY the mod author's own bytes (code-cave routines +
// redirect bytes) plus offsets and SHA-256 hashes - no Yaesu firmware is
// redistributed. You apply it to your own official firmware.
//
// Commands:
//
//	patch    apply a patch to a .bin or .SFL, producing a patched file of the same type
//	decode   convert a .SFL to a raw .bin
//	encode   convert a raw .bin to a .SFL
//	make     build/update a patch JSON from a baseline .bin and a modified .bin
//
// The SFL container format and its stream cipher were reverse-engineered from
// YFSW023.exe; see decode_sfl.py / encode_sfl.py for the annotated reference.
package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

func newFlags(name string) *flag.FlagSet {
	return flag.NewFlagSet(name, flag.ContinueOnError)
}

// stringList collects a repeatable string flag (e.g. -patch a.json -patch b.json).
type stringList []string

func (s *stringList) String() string { return strings.Join(*s, ",") }
func (s *stringList) Set(v string) error {
	*s = append(*s, v)
	return nil
}

func today() string { return time.Now().Format("2006/01/02") }

const imageSize = 0x60000 // 384 KB flash address space (0xFF = erased)

// 43-byte stream-cipher table (VA 0x496c28 in YFSW023.exe).
var cipherTable = []byte{
	0x1e, 0x27, 0x1b, 0x12, 0x11, 0x16, 0x19, 0x17,
	0x24, 0x25, 0x29, 0x1c, 0x0d, 0x0b, 0x06, 0x04,
	0x03, 0x01, 0x02, 0x05, 0x07, 0x0c, 0x0e, 0x0f,
	0x18, 0x1d, 0x20, 0x22, 0x2a, 0x2b, 0x08, 0x09,
	0x0a, 0x10, 0x13, 0x14, 0x15, 0x1a, 0x1f, 0x21,
	0x28, 0x23, 0x26,
}

// ---------------------------------------------------------------------------
// Patch file schema (matches cave/ft891_voltmeter.patch.json)
// ---------------------------------------------------------------------------

type Region struct {
	Offset string `json:"offset"`           // e.g. "0x1c883"
	Hex    string `json:"hex"`              // replacement bytes, lowercase hex
	Expect string `json:"expect,omitempty"` // original bytes this overwrites (optional)
}

type Target struct {
	BaseName     string `json:"base_name"`
	BaseSize     int    `json:"base_size"`
	BaseSHA256   string `json:"base_sha256"`
	ResultSHA256 string `json:"result_sha256"`
	// Format selects the image container:
	//   "" / "flat" — a fixed 0x60000 MAIN/PANEL flash image (.bin or .SFL).
	//   "dat"       — a variable-length TI DSP boot table (AH065_V0205.dat) that a
	//                 patch may GROW. Its length+checksum header bytes (offsets
	//                 0x00/0x04) are carried as ordinary regions, and any bytes
	//                 appended past base_size live in a single region at
	//                 offset==base_size — so the tool needs no DSP-checksum logic.
	Format     string    `json:"format,omitempty"`
	ResultSize int       `json:"result_size,omitempty"` // dat only: file length after patching
	Requires   *[]string `json:"requires,omitempty"`    // optional per-target override (nil inherits patch.requires; [] means none)
	Regions    []Region  `json:"regions"`
}

type PatchFile struct {
	ID        string            `json:"id,omitempty"`
	Name      string            `json:"name"`
	Version   string            `json:"version"`
	Note      string            `json:"note"`
	Requires  []string          `json:"requires,omitempty"`
	Conflicts []string          `json:"conflicts,omitempty"`
	Targets   map[string]Target `json:"targets"`
}

// ---------------------------------------------------------------------------
// SFL cipher + Motorola S-record helpers
// ---------------------------------------------------------------------------

// cipherEncode returns (plain + table[ctr]) & 0xFF for each byte, advancing ctr.
func cipherEncode(s []byte, ctr int) ([]byte, int) {
	out := make([]byte, len(s))
	for i, b := range s {
		out[i] = byte(int(b)+int(cipherTable[ctr])) & 0xFF
		ctr = (ctr + 1) % len(cipherTable)
	}
	return out, ctr
}

// cipherDecode returns (enc - table[ctr]) & 0xFF for each byte, advancing ctr.
func cipherDecode(s []byte, ctr int) ([]byte, int) {
	out := make([]byte, len(s))
	for i, b := range s {
		out[i] = byte(int(b)-int(cipherTable[ctr])) & 0xFF
		ctr = (ctr + 1) % len(cipherTable)
	}
	return out, ctr
}

// buildSrec builds an uppercase-hex Motorola S-record with checksum.
func buildSrec(rtype byte, addr int, data []byte) string {
	var addrBytes []byte
	switch rtype {
	case '0', '1', '9':
		addrBytes = []byte{byte(addr >> 8), byte(addr)}
	case '2':
		addrBytes = []byte{byte(addr >> 16), byte(addr >> 8), byte(addr)}
	default:
		panic("unsupported record type")
	}
	count := len(addrBytes) + len(data) + 1
	body := append(append([]byte{}, addrBytes...), data...)
	sum := count
	for _, b := range body {
		sum += int(b)
	}
	chk := ^sum & 0xFF
	var sb strings.Builder
	sb.WriteByte('S')
	sb.WriteByte(rtype)
	fmt.Fprintf(&sb, "%02X", count)
	for _, b := range body {
		fmt.Fprintf(&sb, "%02X", b)
	}
	fmt.Fprintf(&sb, "%02X", chk)
	return sb.String()
}

// ---------------------------------------------------------------------------
// SFL decode / encode
// ---------------------------------------------------------------------------

var reCheckSum = regexp.MustCompile(`(\[CHECK SUM\]\s*)([0-9A-Fa-f]{8})\(`)

// Preserve the literal header for re-encoding. Split on LF without converting
// cipher bytes to text or advancing the cipher across line endings.
func decodeSFL(data []byte) (image []byte, header [][]byte, err error) {
	image = bytes.Repeat([]byte{0xff}, imageSize)
	ctr, written := 0, 0
	var expected *uint32
	started, ended := false, false
	for i, line := range bytes.Split(data, []byte{'\n'}) {
		line = bytes.TrimSuffix(line, []byte{'\r'})
		if !started && !bytes.HasPrefix(line, []byte("VS")) {
			header = append(header, line)
			if bytes.Contains(line, []byte("[CHECK SUM]")) {
				fields := reCheckSum.FindSubmatch(line)
				if fields == nil || expected != nil {
					return nil, nil, fmt.Errorf("invalid SFL [CHECK SUM] header")
				}
				n, _ := strconv.ParseUint(string(fields[2]), 16, 32)
				value := uint32(n)
				expected = &value
			}
			continue
		}
		if len(line) == 0 || line[0] == ';' {
			continue
		}
		if ended {
			return nil, nil, fmt.Errorf("unexpected data after SFL end record")
		}
		prefix := ""
		if !started {
			started = true
			prefix = "S0"
			line = line[2:]
		}
		dec, next := cipherDecode(line, ctr)
		ctr = next
		kind, addr, payload, err := parseSrec(prefix + string(dec))
		if err != nil {
			return nil, nil, fmt.Errorf("SFL line %d: %w", i+1, err)
		}
		switch kind {
		case "end":
			ended = true
		case "data":
			copy(image[addr:], payload)
			written += len(payload)
		}
	}
	if !started || written == 0 || !ended {
		return nil, nil, fmt.Errorf("incomplete SFL: need VS, data and end record")
	}
	if expected == nil || imageSum(image) != *expected {
		return nil, nil, fmt.Errorf("missing or mismatched SFL [CHECK SUM]")
	}
	return image, header, nil
}

func imageSum(image []byte) uint32 {
	var sum uint32
	for _, b := range image {
		sum += uint32(b)
	}
	return sum
}

func parseSrec(rec string) (kind string, addr int, data []byte, err error) {
	if len(rec) < 4 || rec[0] != 'S' {
		return "", 0, nil, fmt.Errorf("not an S-record")
	}
	raw, err := hex.DecodeString(rec[2:])
	if err != nil || len(raw) != int(raw[0])+1 {
		return "", 0, nil, fmt.Errorf("invalid S-record hex or count")
	}
	var sum byte
	for _, b := range raw {
		sum += b
	}
	if sum != 0xff {
		return "", 0, nil, fmt.Errorf("bad S-record checksum")
	}
	var width int
	switch rec[1] {
	case '0', '1', '9':
		width = 2
	case '2', '8':
		width = 3
	case '3', '7':
		width = 4
	default:
		return "", 0, nil, fmt.Errorf("unsupported S-record type")
	}
	if len(raw) < width+2 {
		return "", 0, nil, fmt.Errorf("short S-record address")
	}
	data = raw[1+width : len(raw)-1]
	if rec[1] == '0' {
		return "skip", 0, nil, nil
	}
	if rec[1] >= '7' {
		if len(data) != 0 {
			return "", 0, nil, fmt.Errorf("invalid S-record terminator")
		}
		return "end", 0, nil, nil
	}
	var address uint32
	for _, b := range raw[1 : 1+width] {
		address = address<<8 | uint32(b)
	}
	if address >= imageSize || len(data) > imageSize-int(address) {
		return "", 0, nil, fmt.Errorf("S-record outside image at 0x%x", address)
	}
	return "data", int(address), data, nil
}

// encodeSFL encodes a 0x60000 image into SFL bytes. If header is non-nil those
// literal comment lines are reused (with the [CHECK SUM] value refreshed);
// otherwise a fresh header is generated from meta.
func encodeSFL(image []byte, header [][]byte, meta headerMeta) []byte {
	checksum := imageSum(image)

	// Store address 0 up to the last non-0xFF byte.
	end := 0
	for i := len(image) - 1; i >= 0; i-- {
		if image[i] != 0xFF {
			end = i + 1
			break
		}
	}

	// Header lines (literal, not ciphered).
	var lines [][]byte
	if header != nil {
		for _, h := range header {
			if bytes.Contains(h, []byte("[CHECK SUM]")) {
				h = reCheckSum.ReplaceAll(h, []byte(fmt.Sprintf("${1}%08X(", checksum)))
			}
			lines = append(lines, append([]byte{}, h...))
		}
	} else {
		for _, s := range buildHeader(meta, checksum) {
			lines = append(lines, []byte(s))
		}
	}

	// Ciphered records; the counter runs continuously across all of them.
	ctr := 0

	// S0 "HEW     mot": the literal "VS" replaces the leading "S0".
	s0 := buildSrec('0', 0, []byte("HEW     mot"))
	enc, nctr := cipherEncode([]byte(s0[2:]), ctr)
	ctr = nctr
	lines = append(lines, append([]byte("VS"), enc...))

	// Data records: 16 bytes each; S1 below 0x10000, S2 at/above.
	for addr := 0; addr < end; addr += 16 {
		hi := addr + 16
		if hi > end {
			hi = end
		}
		rtype := byte('1')
		if addr >= 0x10000 {
			rtype = '2'
		}
		rec := buildSrec(rtype, addr, image[addr:hi])
		enc, nctr := cipherEncode([]byte(rec), ctr)
		ctr = nctr
		lines = append(lines, enc)
	}

	// S9 end record.
	end9 := buildSrec('9', 0, nil)
	enc9, _ := cipherEncode([]byte(end9), ctr)
	lines = append(lines, enc9)

	return append(bytes.Join(lines, []byte("\r\n")), '\r', '\n')
}

type headerMeta struct {
	filename    string
	firmVersion string
	rCode       string
	date        string
}

func buildHeader(m headerMeta, checksum uint32) []string {
	line := func(label, value string) string {
		inner := fmt.Sprintf("%-15s%s", label, value)
		return fmt.Sprintf("; ** %-36s **", inner)
	}
	stars := "; " + strings.Repeat("*", 42)
	rCode := m.rCode
	if rCode == "" {
		rCode = "YR"
	}
	return []string{
		stars,
		line("[FILENAME]", m.filename),
		line("[DATE]", m.date),
		line("[CPU]", "R5F61653RN50FPV"),
		line("[PRODUCT NAME]", "FT-891"),
		line("[FIRM Version]", m.firmVersion),
		line("[R code]", rCode),
		line("[CHECK SUM]", fmt.Sprintf("%08X(00000-5FFFF)", checksum)),
		stars,
		"", // blank separator before the VS record
	}
}

// ---------------------------------------------------------------------------
// Image helpers
// ---------------------------------------------------------------------------

func padImage(b []byte) ([]byte, error) {
	if len(b) > imageSize {
		return nil, fmt.Errorf("image is 0x%X bytes, larger than the 0x%X address space", len(b), imageSize)
	}
	img := make([]byte, imageSize)
	for i := range img {
		img[i] = 0xFF
	}
	copy(img, b)
	return img, nil
}

func sha256hex(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

// byteRange is a half-open [start, end) span of image bytes written by a patch.
type byteRange struct{ start, end int }

// applyRegions overwrites image in place with each region's bytes.
//
// If written != nil it is used to chain patches: a region overlapping a range
// already in *written is a conflict (two patches collide) and errors; each
// region's span is appended. When requireExpect is true (stacking onto an
// already-modified image, where the whole-image base hash no longer vouches for
// it) every region must carry `expect`, which is verified against the current
// bytes. A region's `expect` is always verified when present. label names the
// patch in error messages.
func applyRegions(image []byte, regions []Region, written *[]byteRange, requireExpect bool, label string) error {
	pre := ""
	if label != "" {
		pre = label + ": "
	}
	for _, r := range regions {
		// Unprefixed offsets used to mean decimal here but hex in the browser.
		if !strings.HasPrefix(r.Offset, "0x") && !strings.HasPrefix(r.Offset, "0X") {
			return fmt.Errorf("%soffset %q must use 0x-prefixed hex", pre, r.Offset)
		}
		off, err := strconv.ParseUint(r.Offset[2:], 16, 63)
		if err != nil {
			return fmt.Errorf("%sbad offset %q: %w", pre, r.Offset, err)
		}
		data, err := hex.DecodeString(strings.TrimSpace(r.Hex))
		if err != nil {
			return fmt.Errorf("%sbad hex at %s: %w", pre, r.Offset, err)
		}
		if len(data) == 0 || off > uint64(len(image)) || len(data) > len(image)-int(off) {
			return fmt.Errorf("%sregion at %s (%d bytes) is out of range", pre, r.Offset, len(data))
		}
		start, end := int(off), int(off)+len(data)
		if r.Expect != "" {
			exp, err := hex.DecodeString(strings.TrimSpace(r.Expect))
			if err != nil {
				return fmt.Errorf("%sbad expect hex at %s: %w", pre, r.Offset, err)
			}
			if len(exp) != len(data) {
				return fmt.Errorf("%sregion at %s: expect is %d bytes but hex is %d", pre, r.Offset, len(exp), len(data))
			}
			for i := range exp {
				if image[start+i] != exp[i] {
					return fmt.Errorf("%sregion at %s byte +%d: image has 0x%02x, patch expected 0x%02x "+
						"(wrong firmware version, or a conflicting patch already wrote here)", pre, r.Offset, i, image[start+i], exp[i])
				}
			}
		} else if requireExpect {
			return fmt.Errorf("%sregion at %s has no \"expect\" bytes, so it can't be safely stacked onto an already-patched image", pre, r.Offset)
		}
		if written != nil {
			for _, w := range *written {
				if start < w.end && end > w.start {
					return fmt.Errorf("%sregion at %s (…0x%x) overlaps a range already patched (0x%x…0x%x) — these patches conflict",
						pre, r.Offset, end, w.start, w.end)
				}
			}
			*written = append(*written, byteRange{start, end})
		}
		copy(image[off:], data)
	}
	return nil
}

// A growing DSP patch must supply at least as many bytes as it appends.
// Bound allocation by the supplied data, not an untrusted result_size.
func regionBytes(regions []Region) int {
	total := 0
	for _, r := range regions {
		total += len(r.Hex) / 2
	}
	return total
}

// selectTarget picks the patch target whose base_sha256 matches the image.
func selectTarget(pf *PatchFile, baseHash, override string) (string, *Target, error) {
	if override != "" {
		t, ok := pf.Targets[override]
		if !ok {
			return "", nil, fmt.Errorf("no target %q in patch (have %s)", override, targetNames(pf))
		}
		if t.BaseSHA256 != baseHash {
			return "", nil, fmt.Errorf("input does not match target %q:\n  expected base %s\n  got          %s",
				override, t.BaseSHA256, baseHash)
		}
		return override, &t, nil
	}
	for name, t := range pf.Targets {
		if t.BaseSHA256 == baseHash {
			return name, &t, nil
		}
	}
	return "", nil, fmt.Errorf("input image does not match any target in this patch\n  its SHA-256 is %s\n  patch targets: %s\n  (wrong firmware version, or already patched?)",
		baseHash, targetNames(pf))
}

func targetNames(pf *PatchFile) string {
	var n []string
	for k := range pf.Targets {
		n = append(n, k)
	}
	sort.Strings(n)
	return strings.Join(n, ", ")
}

func loadPatch(path string) (*PatchFile, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var pf PatchFile
	if err := json.Unmarshal(raw, &pf); err != nil {
		return nil, fmt.Errorf("parsing %s: %w", path, err)
	}
	return &pf, nil
}

func detectType(path, override string) (string, error) {
	if override != "" {
		switch strings.ToLower(override) {
		case "bin", "sfl", "dat":
			return strings.ToLower(override), nil
		}
		return "", fmt.Errorf("-type must be bin, sfl or dat")
	}
	switch strings.ToLower(filepath.Ext(path)) {
	case ".sfl":
		return "sfl", nil
	case ".bin":
		return "bin", nil
	case ".dat":
		return "dat", nil
	}
	return "", fmt.Errorf("cannot tell file type of %q from its extension; pass -type bin|sfl|dat", path)
}

// ---------------------------------------------------------------------------
// Commands
// ---------------------------------------------------------------------------

func cmdPatch(args []string) error {
	var inPath, outPath, typeOverride, targetOverride string
	var patchPaths stringList
	fs := newFlags("patch")
	fs.StringVar(&inPath, "in", "", "input firmware file (.bin or .SFL)")
	fs.Var(&patchPaths, "patch", "patch JSON file (repeat -patch to stack several)")
	fs.StringVar(&outPath, "out", "", "output file (defaults next to input with _patched suffix)")
	fs.StringVar(&typeOverride, "type", "", "force input type: bin|sfl")
	fs.StringVar(&targetOverride, "target", "", "select patch target (e.g. main|panel); default: auto by hash")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if inPath == "" || len(patchPaths) == 0 {
		return fmt.Errorf("patch requires -in and -patch")
	}
	ftype, err := detectType(inPath, typeOverride)
	if err != nil {
		return err
	}
	raw, err := os.ReadFile(inPath)
	if err != nil {
		return err
	}

	var image []byte
	var header [][]byte
	switch ftype {
	case "sfl":
		image, header, err = decodeSFL(raw)
		if err != nil {
			return err
		}
	case "dat":
		// DSP boot table: use the bytes exactly as they are — no 0x60000 padding.
		image = append([]byte(nil), raw...)
	default:
		if len(raw) != imageSize {
			return fmt.Errorf("expected %d-byte BIN, got %d bytes", imageSize, len(raw))
		}
		image = raw
	}

	baseHash := sha256hex(image)

	// Select and validate against the original image, then check dependencies
	// across the selected board before applying any regions.
	type loadedPatch struct {
		path, label string
		target      *Target
	}
	var loaded []loadedPatch
	var deps []patchDepEntry
	baseSize := len(image)
	tgt := targetOverride
	for _, pp := range patchPaths {
		pf, err := loadPatch(pp)
		if err != nil {
			return err
		}
		if tgt != "" && len(patchPaths) > 1 {
			if _, ok := pf.Targets[tgt]; !ok {
				fmt.Printf("  skipping %s: no target %q (has %s)\n", filepath.Base(pp), tgt, targetNames(pf))
				// Still record it as part of the declared build set so requires/conflicts
				// are honored on every board (e.g. a main-only prerequisite of a patch whose
				// panel/dsp targets are being applied here).
				deps = append(deps, patchDepEntry{
					id: patchID(pf, pp), label: patchLabel(pf, pp),
					requires: pf.Requires, conflicts: pf.Conflicts, skipped: true,
				})
				continue
			}
		}
		name, t, err := selectTarget(pf, baseHash, tgt)
		if err != nil {
			return err
		}
		tgt = name
		if t.BaseSize != baseSize {
			return fmt.Errorf("target %q: expected base size %d, got %d", name, t.BaseSize, baseSize)
		}
		if (ftype == "dat") != (t.Format == "dat") || (t.Format != "" && t.Format != "dat") {
			return fmt.Errorf("invalid patch format %q for %s", t.Format, ftype)
		}
		label := patchLabel(pf, pp)
		loaded = append(loaded, loadedPatch{path: pp, label: label, target: t})
		requires := pf.Requires
		if t.Requires != nil {
			requires = *t.Requires
		}
		deps = append(deps, patchDepEntry{
			id: patchID(pf, pp), label: label,
			requires: requires, conflicts: pf.Conflicts,
		})
	}
	if len(loaded) == 0 {
		return fmt.Errorf("no patches for target %q", tgt)
	}
	if err := validatePatchDeps(deps); err != nil {
		return err
	}

	var written []byteRange
	var resultHash string
	for i, lp := range loaded {
		t := lp.target
		if t.Format == "dat" {
			if i != 0 {
				return fmt.Errorf("cannot stack DSP patches")
			}
			if t.ResultSize != 0 && t.ResultSize != baseSize {
				if t.ResultSize < baseSize || t.ResultSize-baseSize > regionBytes(t.Regions) {
					return fmt.Errorf("invalid DSP result size %d", t.ResultSize)
				}
				image = append(image, make([]byte, t.ResultSize-baseSize)...)
			}
		}
		if err := applyRegions(image, t.Regions, &written, i > 0, lp.label); err != nil {
			return err
		}
		resultHash = sha256hex(image)
		// Skipped boards do not turn a single applied patch into a stack.
		if len(loaded) == 1 && t.ResultSHA256 != "" && t.ResultSHA256 != resultHash {
			return fmt.Errorf("post-patch checksum mismatch for target %q: expected %s, got %s", tgt, t.ResultSHA256, resultHash)
		}
		fmt.Printf("  applied %-28s target %q  -> %s\n", filepath.Base(lp.path), tgt, resultHash[:16]+"…")
	}

	if outPath == "" {
		outPath = defaultOut(inPath, ftype)
	}

	var outData []byte
	if ftype == "sfl" {
		outData = encodeSFL(image, header, headerMeta{})
		// Safety: the re-encoded SFL must decode back to the patched image.
		if chk, _, derr := decodeSFL(outData); derr != nil || sha256hex(chk) != resultHash {
			return fmt.Errorf("internal error: re-encoded SFL does not round-trip")
		}
	} else {
		outData = image
	}
	if err := os.WriteFile(outPath, outData, 0644); err != nil {
		return err
	}

	fmt.Printf("Done: %d patch(es) on target %q (%s)\n", len(loaded), tgt, ftype)
	fmt.Printf("  base   SHA-256 %s\n", baseHash)
	fmt.Printf("  result SHA-256 %s\n", resultHash)
	fmt.Printf("  wrote %s\n", outPath)
	return nil
}

// patchLabel names a patch in messages: its "name" field, else the file's base name.
func patchLabel(pf *PatchFile, path string) string {
	if pf.Name != "" {
		return pf.Name
	}
	return filepath.Base(path)
}

// normalizePatchID canonicalizes a patch ID (lowercase, underscores -> hyphens).
func normalizePatchID(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	return strings.ReplaceAll(s, "_", "-")
}

// patchID returns a patch's canonical identifier: its explicit "id" field if
// present, otherwise the normalized filename stem (stripping .patch.json/.json
// and an optional leading ft891_/ft891- prefix).
func patchID(pf *PatchFile, path string) string {
	if pf != nil && strings.TrimSpace(pf.ID) != "" {
		return normalizePatchID(pf.ID)
	}
	stem := strings.ToLower(filepath.Base(path))
	switch {
	case strings.HasSuffix(stem, ".patch.json"):
		stem = strings.TrimSuffix(stem, ".patch.json")
	case strings.HasSuffix(stem, ".json"):
		stem = strings.TrimSuffix(stem, ".json")
	}
	stem = strings.TrimPrefix(stem, "ft891_")
	stem = strings.TrimPrefix(stem, "ft891-")
	return normalizePatchID(stem)
}

type patchDepEntry struct {
	id        string
	label     string
	requires  []string
	conflicts []string
	// skipped marks a patch that is part of the invocation's build set but has no
	// target for the board being written. It still counts as "present" so it can
	// satisfy another patch's requires, but its own requires/conflicts are not
	// enforced here (it applies nothing to this board).
	skipped bool
}

// validatePatchDeps enforces declared requires/conflicts across the set of
// patches targeting the same firmware image, independent of apply order.
func validatePatchDeps(entries []patchDepEntry) error {
	present := make(map[string]patchDepEntry, len(entries))
	for _, e := range entries {
		if e.id == "" {
			continue
		}
		if prev, dup := present[e.id]; dup {
			return fmt.Errorf("duplicate patch id %q (%s and %s)", e.id, prev.label, e.label)
		}
		present[e.id] = e
	}
	for _, e := range entries {
		if e.skipped {
			// Present for others' requires, but not applied to this board, so its
			// own requires/conflicts are out of scope here.
			continue
		}
		for _, req := range e.requires {
			reqID := normalizePatchID(req)
			if reqID == "" {
				return fmt.Errorf("%s: empty entry in requires", e.label)
			}
			if reqID == e.id {
				return fmt.Errorf("%s: patch %q cannot require itself", e.label, e.id)
			}
			if _, ok := present[reqID]; !ok {
				return fmt.Errorf("%s requires patch %q (include it with -patch)", e.label, req)
			}
		}
		for _, conf := range e.conflicts {
			confID := normalizePatchID(conf)
			if confID == "" {
				return fmt.Errorf("%s: empty entry in conflicts", e.label)
			}
			if confID == e.id {
				return fmt.Errorf("%s: patch %q cannot conflict with itself", e.label, e.id)
			}
			if other, ok := present[confID]; ok {
				return fmt.Errorf("%s conflicts with %s (%q) — these patches cannot be stacked together",
					e.label, other.label, conf)
			}
		}
	}
	return nil
}

func cmdDecode(args []string) error {
	var inPath, outPath string
	fs := newFlags("decode")
	fs.StringVar(&inPath, "in", "", "input .SFL")
	fs.StringVar(&outPath, "out", "", "output .bin")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if inPath == "" {
		return fmt.Errorf("decode requires -in")
	}
	raw, err := os.ReadFile(inPath)
	if err != nil {
		return err
	}
	image, _, err := decodeSFL(raw)
	if err != nil {
		return err
	}
	if outPath == "" {
		outPath = strings.TrimSuffix(inPath, filepath.Ext(inPath)) + ".bin"
	}
	if err := os.WriteFile(outPath, image, 0644); err != nil {
		return err
	}
	fmt.Printf("Decoded %s -> %s (0x%X bytes, SHA-256 %s)\n", inPath, outPath, len(image), sha256hex(image))
	return nil
}

func cmdEncode(args []string) error {
	var inPath, outPath, firm, rcode, date string
	fs := newFlags("encode")
	fs.StringVar(&inPath, "in", "", "input .bin")
	fs.StringVar(&outPath, "out", "", "output .SFL")
	fs.StringVar(&firm, "firm", "", "[FIRM Version] header field, e.g. V0110")
	fs.StringVar(&rcode, "rcode", "YR", "[R code] header field")
	fs.StringVar(&date, "date", "", "[DATE] header field (default: today)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if inPath == "" {
		return fmt.Errorf("encode requires -in")
	}
	raw, err := os.ReadFile(inPath)
	if err != nil {
		return err
	}
	image, err := padImage(raw)
	if err != nil {
		return err
	}
	if outPath == "" {
		outPath = strings.TrimSuffix(inPath, filepath.Ext(inPath)) + ".SFL"
	}
	if date == "" {
		date = today()
	}
	meta := headerMeta{filename: filepath.Base(outPath), firmVersion: firm, rCode: rcode, date: date}
	out := encodeSFL(image, nil, meta)
	if err := os.WriteFile(outPath, out, 0644); err != nil {
		return err
	}
	fmt.Printf("Encoded %s -> %s\n", inPath, outPath)
	return nil
}

// diffRegions returns the contiguous runs where mod differs from base over the
// common prefix min(len(base), len(mod)). Each run records the original bytes as
// `expect`, keeping the patch stackable. Bytes of mod beyond len(base) are an
// append and are handled by the caller (a region at offset==len(base)).
func diffRegions(base, mod []byte) []Region {
	n := len(base)
	if len(mod) < n {
		n = len(mod)
	}
	var regions []Region
	i := 0
	for i < n {
		if base[i] != mod[i] {
			j := i
			for j < n && base[j] != mod[j] {
				j++
			}
			regions = append(regions, Region{
				Offset: fmt.Sprintf("0x%x", i),
				Expect: hex.EncodeToString(base[i:j]), // original bytes → keeps the patch stackable
				Hex:    hex.EncodeToString(mod[i:j]),
			})
			i = j
		} else {
			i++
		}
	}
	return regions
}

func cmdMake(args []string) error {
	var basePath, modPath, outPath, label, baseName, format string
	fs := newFlags("make")
	fs.StringVar(&basePath, "base", "", "baseline (original) image")
	fs.StringVar(&modPath, "mod", "", "modified image")
	fs.StringVar(&outPath, "patch", "", "patch JSON to create or update")
	fs.StringVar(&label, "label", "", "target label, e.g. main|panel|dsp")
	fs.StringVar(&baseName, "base-name", "", "base_name field (default: baseline filename)")
	fs.StringVar(&format, "format", "", "image format: flat (0x60000 .bin/.SFL, default) or dat (variable-length DSP .dat)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if basePath == "" || modPath == "" || outPath == "" || label == "" {
		return fmt.Errorf("make requires -base, -mod, -patch and -label")
	}
	baseRaw, err := os.ReadFile(basePath)
	if err != nil {
		return err
	}
	modRaw, err := os.ReadFile(modPath)
	if err != nil {
		return err
	}
	if format == "" {
		if strings.EqualFold(filepath.Ext(basePath), ".dat") || strings.EqualFold(filepath.Ext(modPath), ".dat") {
			format = "dat"
		} else {
			format = "flat"
		}
	}
	if baseName == "" {
		baseName = filepath.Base(basePath)
	}

	var target Target
	switch format {
	case "dat":
		// Variable-length DSP boot table: diff the common prefix in place, and
		// carry any growth as a single append region at offset==len(base). The new
		// length/checksum header (offsets 0x00/0x04) falls out of the prefix diff.
		regions := diffRegions(baseRaw, modRaw)
		if len(modRaw) > len(baseRaw) {
			regions = append(regions, Region{
				Offset: fmt.Sprintf("0x%x", len(baseRaw)),
				Hex:    hex.EncodeToString(modRaw[len(baseRaw):]), // appended tail: nothing in base to expect
			})
		} else if len(modRaw) < len(baseRaw) {
			return fmt.Errorf("dat patch shrinks the image (%d -> %d); not supported", len(baseRaw), len(modRaw))
		}
		target = Target{
			BaseName:     baseName,
			BaseSize:     len(baseRaw),
			BaseSHA256:   sha256hex(baseRaw),
			ResultSHA256: sha256hex(modRaw),
			Format:       "dat",
			ResultSize:   len(modRaw),
			Regions:      regions,
		}
	case "flat":
		base, err := padImage(baseRaw)
		if err != nil {
			return err
		}
		mod, err := padImage(modRaw)
		if err != nil {
			return err
		}
		target = Target{
			BaseName:     baseName,
			BaseSize:     imageSize,
			BaseSHA256:   sha256hex(base),
			ResultSHA256: sha256hex(mod),
			Regions:      diffRegions(base, mod),
		}
	default:
		return fmt.Errorf("-format must be flat or dat")
	}

	// Load or start the patch file, preserving any other target.
	pf := &PatchFile{
		Name:    "FT-891 firmware patch",
		Version: "1.0",
		Note:    "Contains ONLY the mod author's bytes (code-cave routines + redirect bytes). No Yaesu firmware. Apply to your own official firmware.",
		Targets: map[string]Target{},
	}
	if existing, err := loadPatch(outPath); err == nil {
		pf = existing
		if pf.Targets == nil {
			pf.Targets = map[string]Target{}
		}
	}
	pf.Targets[label] = target

	buf, err := json.MarshalIndent(pf, "", "  ")
	if err != nil {
		return err
	}
	if err := os.WriteFile(outPath, append(buf, '\n'), 0644); err != nil {
		return err
	}
	nb := 0
	for _, r := range target.Regions {
		nb += len(r.Hex) / 2
	}
	fmt.Printf("Wrote target %q (%s) to %s: %d regions, %d bytes changed\n", label, format, outPath, len(target.Regions), nb)
	return nil
}

// ---------------------------------------------------------------------------
// plumbing
// ---------------------------------------------------------------------------

func defaultOut(inPath, ftype string) string {
	ext := filepath.Ext(inPath)
	stem := strings.TrimSuffix(inPath, ext)
	switch ftype {
	case "sfl":
		return stem + "_patched.SFL"
	case "dat":
		return stem + "_patched.dat"
	}
	return stem + "_patched.bin"
}

func okword(ok bool) string {
	if ok {
		return "OK"
	}
	return "MISMATCH"
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}
	var err error
	switch os.Args[1] {
	case "patch":
		err = cmdPatch(os.Args[2:])
	case "decode":
		err = cmdDecode(os.Args[2:])
	case "encode":
		err = cmdEncode(os.Args[2:])
	case "make":
		err = cmdMake(os.Args[2:])
	case "-h", "--help", "help":
		usage()
		return
	default:
		fmt.Fprintf(os.Stderr, "unknown command %q\n\n", os.Args[1])
		usage()
		os.Exit(2)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "error: "+err.Error())
		os.Exit(1)
	}
}

func usage() {
	fmt.Fprint(os.Stderr, `ft891patch - apply a JSON firmware patch to an FT-891 .bin, .SFL or DSP .dat

Usage:
  ft891patch patch  -patch p.json [-patch q.json ...] -in FILE(.bin|.SFL|.dat) [-out FILE] [-target main|panel|dsp] [-type bin|sfl|dat]
  ft891patch decode -in FILE.SFL  [-out FILE.bin]
  ft891patch encode -in FILE.bin  [-out FILE.SFL] [-firm V0110] [-rcode YR] [-date YYYY/MM/DD]
  ft891patch make   -base ORIG -mod MOD -patch p.json -label main|panel|dsp [-format flat|dat] [-base-name NAME]

'patch' auto-detects the file type (.bin / .SFL / DSP .dat) and auto-selects the
matching target by the base image's SHA-256. For an .SFL it decodes, patches, and
re-encodes a valid SFL (checksum refreshed) that YFSW023 will accept. A DSP .dat
target may GROW (the FFT-scope cave is appended); its length/checksum header bytes
are carried in the patch, so no Yaesu code and no checksum math are needed. Repeat
-patch to STACK several independent flat patches onto one image (applied in order;
each is checked against the bytes it expects, and patches that touch the same bytes
are rejected as a conflict). Apply only to firmware you obtained yourself; the patch
carries no Yaesu code.
`)
}
