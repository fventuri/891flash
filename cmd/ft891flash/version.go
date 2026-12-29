package main

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"time"

	"go.bug.st/serial"
)

// Latest public Yaesu FT-891 firmware versions (December 2022 package).
// Late-production radios can ship with newer factory firmware — such as DSP
// V02-08 — which has no public download and locks up if downgraded to V02-05.
var publicBoardVersions = map[string]string{
	"main":  "01-10",
	"panel": "01-01",
	"dsp":   "02-05",
}

// Known SHA-256 digests of DSP V02-05 images (stock AH065_V0205.dat and the
// bundled V02-05 DSP-FFT scope and RX audio EQ images). Refused whenever
// installed DSP > 02-05, even if --image-version claims a newer release.
var knownDSPV0205Digests = map[string]string{
	"c5ca7361d8baa5891994c54baf94b1f879a7e504bc2a3f8f3e4181c7f7d53600": "stock AH065_V0205.dat (V02-05)",
	"ecb7f23e335c3759a2c8b412ec23c0ea8de595b3d982d13f5e6a5894388ccf80": "bundled DSP-FFT scope image (V02-05)",
	"be98a47aab00d5243cad5b03e97bdfcd8c87c8edef91ef6c318f0ccce43ee65b": "bundled RX audio EQ v1.0 image (V02-05)",
	"f27b34af250a2be1715b70860aa2f60ae27ad8a4cbc8d1b5062e7fdcf877d0ab": "bundled RX audio EQ v2.0 image (V02-05)",
}

var catProbeBauds = []int{38400, 19200, 9600, 4800}

const (
	catIDCommand  = "ID;"
	catIDExpected = "ID0650;"
	catVerCommand = "VERAH065H;"
	catMaxReply   = 128
	catTimeout    = 600 * time.Millisecond
)

type boardVersions struct {
	Main  string
	DSP   string
	Panel string
	Raw   string
}

func (v boardVersions) forTarget(target string) string {
	switch target {
	case "main":
		return v.Main
	case "panel":
		return v.Panel
	case "dsp":
		return v.DSP
	default:
		return ""
	}
}

// parseBoardVersion parses a Yaesu board version string such as "02-05" or
// "V02-05" and returns its numeric components and canonical "VV-RR" form.
func parseBoardVersion(raw string) (major, minor int, canonical string, err error) {
	s := strings.TrimSpace(raw)
	if len(s) > 0 && (s[0] == 'V' || s[0] == 'v') {
		s = s[1:]
	}
	if len(s) != 5 || s[2] != '-' {
		return 0, 0, "", fmt.Errorf("invalid board version %q (expected VV-RR, e.g. 02-05)", raw)
	}
	for _, i := range []int{0, 1, 3, 4} {
		if s[i] < '0' || s[i] > '9' {
			return 0, 0, "", fmt.Errorf("invalid board version %q (expected VV-RR, e.g. 02-05)", raw)
		}
	}
	major, _ = strconv.Atoi(s[:2])
	minor, _ = strconv.Atoi(s[3:])
	return major, minor, s, nil
}

func compareBoardVersions(a, b string) (int, error) {
	aMaj, aMin, _, err := parseBoardVersion(a)
	if err != nil {
		return 0, err
	}
	bMaj, bMin, _, err := parseBoardVersion(b)
	if err != nil {
		return 0, err
	}
	if aMaj != bMaj {
		if aMaj < bMaj {
			return -1, nil
		}
		return 1, nil
	}
	if aMin != bMin {
		if aMin < bMin {
			return -1, nil
		}
		return 1, nil
	}
	return 0, nil
}

// parseVerReply parses a normal-mode FT-891 VERAH065H; reply of the form
// "VER MV01-10 DSP02-05 LCD01-01;".
func parseVerReply(raw string) (boardVersions, error) {
	trimmed := strings.TrimSpace(raw)
	body := strings.TrimSuffix(trimmed, ";")
	fields := strings.Fields(body)
	if len(fields) != 4 || !strings.EqualFold(fields[0], "VER") {
		return boardVersions{}, fmt.Errorf("unexpected VER reply %q", trimmed)
	}
	parseTagged := func(tok, prefix string) (string, error) {
		if len(tok) <= len(prefix) || !strings.EqualFold(tok[:len(prefix)], prefix) {
			return "", fmt.Errorf("unexpected VER token %q (expected %sVV-RR)", tok, prefix)
		}
		_, _, canon, err := parseBoardVersion(tok[len(prefix):])
		if err != nil {
			return "", err
		}
		return canon, nil
	}
	mainVer, err := parseTagged(fields[1], "MV")
	if err != nil {
		return boardVersions{}, err
	}
	dspVer, err := parseTagged(fields[2], "DSP")
	if err != nil {
		return boardVersions{}, err
	}
	panelVer, err := parseTagged(fields[3], "LCD")
	if err != nil {
		return boardVersions{}, err
	}
	if !strings.HasSuffix(trimmed, ";") {
		trimmed += ";"
	}
	return boardVersions{
		Main:  mainVer,
		DSP:   dspVer,
		Panel: panelVer,
		Raw:   trimmed,
	}, nil
}

func sha256HexBytes(data []byte) string {
	if len(data) == 0 {
		return ""
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// checkWriteVersionGuard enforces board downgrade protection before opening a
// programming serial port. Live DSP writes always require --installed-version
// so operators on late-production radios with DSP newer than V02-05 (such as
// factory V02-08) are stopped before flashing V02-05.
func checkWriteVersionGuard(target string, dryRun, preflight bool, installedVersion, imageVersion, imageSHA256 string) error {
	pubVer, ok := publicBoardVersions[target]
	if !ok {
		return fmt.Errorf("unknown target %q", target)
	}

	effectiveImage := pubVer
	if strings.TrimSpace(imageVersion) != "" {
		_, _, canon, err := parseBoardVersion(imageVersion)
		if err != nil {
			return fmt.Errorf("--image-version: %w", err)
		}
		if target != "dsp" && canon != pubVer {
			return fmt.Errorf("--image-version V%s does not match supported %s image version V%s",
				canon, strings.ToUpper(target), pubVer)
		}
		effectiveImage = canon
	}

	if target == "dsp" && imageSHA256 != "" {
		if label, known := knownDSPV0205Digests[strings.ToLower(imageSHA256)]; known {
			cmp, err := compareBoardVersions(effectiveImage, "02-05")
			if err != nil {
				return err
			}
			if cmp > 0 {
				return fmt.Errorf("refusing --image-version V%s: supplied file matches %s, which is V02-05",
					effectiveImage, label)
			}
		}
	}

	if strings.TrimSpace(installedVersion) == "" {
		if target == "dsp" && !dryRun && !preflight {
			return errors.New("live DSP write blocked: pass --installed-version VV-RR from Menu 18-02 [DSP VERSION] " +
				"(or run 'ft891flash --check-versions PORT' in normal mode first). " +
				"Late-production FT-891 radios can ship with factory DSP newer than V02-05 (such as V02-08); " +
				"flashing V02-05 onto them locks front-panel buttons, VFO, S-meter, and RX/TX until Yaesu Technical Support " +
				"supplies a matching newer DSP image. Standard MAIN and PANEL mods never require flashing DSP")
		}
		return nil
	}

	_, _, installedCanon, err := parseBoardVersion(installedVersion)
	if err != nil {
		return fmt.Errorf("--installed-version: %w", err)
	}
	cmp, err := compareBoardVersions(installedCanon, effectiveImage)
	if err != nil {
		return err
	}
	if cmp > 0 {
		if target == "dsp" {
			return fmt.Errorf("refusing DSP downgrade: installed DSP V%s is newer than the V%s image. "+
				"Flashing DSP V02-05 onto a radio with newer factory DSP (such as V02-08) locks front-panel controls, VFO, S-meter, and RX/TX "+
				"(and Yaesu's December 2022 updater reproduces the same lockup because it also writes V02-05). "+
				"Standard MAIN and PANEL mods never touch DSP. Only if Yaesu Technical Support supplied a V%s (or newer) "+
				".dat recovery file, re-run with --image-version %s",
				installedCanon, effectiveImage, installedCanon, installedCanon)
		}
		return fmt.Errorf("refusing %s downgrade: installed firmware V%s is newer than the target V%s image",
			strings.ToUpper(target), installedCanon, effectiveImage)
	}
	return nil
}

func readCATReply(port serial.Port, timeout time.Duration) (string, error) {
	deadline := time.Now().Add(timeout)
	buf := make([]byte, 0, 48)
	for len(buf) < catMaxReply {
		rem := time.Until(deadline)
		if rem <= 0 {
			return "", nil
		}
		b, err := recv(port, 1, rem)
		if err != nil {
			return "", err
		}
		if b == nil {
			return "", nil
		}
		buf = append(buf, b[0])
		if b[0] == ';' {
			return string(buf), nil
		}
	}
	return "", fmt.Errorf("CAT reply exceeded %d bytes without ';'", catMaxReply)
}

func queryCATVersionsOnPort(port serial.Port, timeout time.Duration) (boardVersions, error) {
	_ = port.ResetInputBuffer()
	if err := send(port, []byte(catIDCommand)...); err != nil {
		return boardVersions{}, err
	}
	idReply, err := readCATReply(port, timeout)
	if err != nil {
		return boardVersions{}, err
	}
	if strings.TrimSpace(idReply) != catIDExpected {
		if idReply == "" {
			return boardVersions{}, errors.New("timeout waiting for ID; reply")
		}
		return boardVersions{}, fmt.Errorf("unexpected ID reply %q (expected %q)", strings.TrimSpace(idReply), catIDExpected)
	}

	_ = port.ResetInputBuffer()
	if err := send(port, []byte(catVerCommand)...); err != nil {
		return boardVersions{}, err
	}
	verReply, err := readCATReply(port, timeout)
	if err != nil {
		return boardVersions{}, err
	}
	if verReply == "" {
		return boardVersions{}, errors.New("timeout waiting for VERAH065H; reply")
	}
	return parseVerReply(verReply)
}

func queryCATVersions(portName string, baud int, opener func(string, int) (serial.Port, error)) (boardVersions, int, error) {
	bauds := catProbeBauds
	if baud != 0 {
		if baud < 0 {
			return boardVersions{}, 0, fmt.Errorf("invalid --cat-baud %d", baud)
		}
		bauds = []int{baud}
	}
	var lastErr error
	for _, rate := range bauds {
		port, err := opener(portName, rate)
		if err != nil {
			return boardVersions{}, 0, err
		}
		vers, qerr := queryCATVersionsOnPort(port, catTimeout)
		_ = port.Close()
		if qerr == nil {
			return vers, rate, nil
		}
		lastErr = fmt.Errorf("%d baud: %w", rate, qerr)
	}
	return boardVersions{}, 0, fmt.Errorf(
		"no FT-891 normal-mode CAT reply on %s (%v). Power the radio ON normally (not in programming mode), "+
			"connect the Enhanced CAT USB port, close other CAT software, or pass --cat-baud matching Menu 05-01",
		portName, lastErr)
}

func runCheckVersions(portName, target string, baud int, opener func(string, int) (serial.Port, error), out io.Writer) error {
	vers, rate, err := queryCATVersions(portName, baud, opener)
	if err != nil {
		return err
	}
	fmt.Fprintf(out, "FT-891 normal-mode CAT version check (%s @ %d baud)\n", portName, rate)
	fmt.Fprintf(out, "  Raw reply: %s\n\n", vers.Raw)

	boards := []string{"main", "panel", "dsp"}
	var blocked []string
	for _, b := range boards {
		inst := vers.forTarget(b)
		pub := publicBoardVersions[b]
		cmp, err := compareBoardVersions(inst, pub)
		if err != nil {
			return err
		}
		status := fmt.Sprintf("OK (compatible with Dec 2022 V%s)", pub)
		if cmp > 0 {
			status = fmt.Sprintf("NEWER THAN DEC 2022 V%s — DO NOT DOWNGRADE", pub)
			if target == "" || target == b {
				blocked = append(blocked, fmt.Sprintf("%s V%s > V%s", strings.ToUpper(b), inst, pub))
			}
		}
		fmt.Fprintf(out, "  %-5s  installed V%s  —  %s\n", strings.ToUpper(b), inst, status)
	}

	if len(blocked) > 0 {
		fmt.Fprintln(out)
		if dspCmp, _ := compareBoardVersions(vers.DSP, publicBoardVersions["dsp"]); dspCmp > 0 {
			fmt.Fprintf(out, "WARNING: This radio has factory DSP V%s (newer than public V02-05).\n", vers.DSP)
			fmt.Fprintln(out, "Do NOT flash DSP V02-05 (or Yaesu's Dec 2022 DSP package) — it locks front-panel")
			fmt.Fprintf(out, "controls, VFO, S-meter, and RX/TX until Yaesu Technical Support supplies V%s (or newer).\n", vers.DSP)
			fmt.Fprintln(out, "Standard MAIN and PANEL mods never touch DSP.")
		}
		return fmt.Errorf("downgrade risk detected (%s)", strings.Join(blocked, ", "))
	}

	fmt.Fprintln(out)
	fmt.Fprintf(out, "All checked boards are at or below Yaesu's Dec 2022 public versions.\n")
	if dspCmp, err := compareBoardVersions(vers.DSP, publicBoardVersions["dsp"]); err == nil && dspCmp <= 0 {
		fmt.Fprintf(out, "For a live DSP write, pass: --installed-version %s\n", vers.DSP)
	}
	return nil
}
