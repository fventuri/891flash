package main

import (
	"bytes"
	"strings"
	"testing"
	"time"

	"go.bug.st/serial"
)

type catPort struct {
	serial.Port
	replies map[string]string
	in      bytes.Buffer
	out     bytes.Buffer
	closed  bool
}

func (p *catPort) Write(b []byte) (int, error) {
	p.out.Write(b)
	if reply, ok := p.replies[string(b)]; ok {
		p.in.WriteString(reply)
	}
	return len(b), nil
}

func (p *catPort) Read(b []byte) (int, error) {
	if p.in.Len() == 0 {
		return 0, nil
	}
	return p.in.Read(b)
}

func (*catPort) ResetInputBuffer() error             { return nil }
func (*catPort) SetReadTimeout(time.Duration) error  { return nil }
func (*catPort) Drain() error                        { return nil }
func (p *catPort) Close() error                      { p.closed = true; return nil }

func TestParseAndCompareBoardVersions(t *testing.T) {
	for _, tc := range []struct {
		in    string
		canon string
		ok    bool
	}{
		{"02-05", "02-05", true},
		{"V02-05", "02-05", true},
		{"v02-08", "02-08", true},
		{" 01-10 ", "01-10", true},
		{"", "", false},
		{"2-5", "", false},
		{"0205", "", false},
		{"V02-0X", "", false},
		{"02-05-01", "", false},
	} {
		_, _, canon, err := parseBoardVersion(tc.in)
		if (err == nil) != tc.ok || canon != tc.canon {
			t.Errorf("parseBoardVersion(%q) = (%q, %v), want (%q, ok=%t)", tc.in, canon, err, tc.canon, tc.ok)
		}
	}

	for _, tc := range []struct {
		a, b string
		want int
	}{
		{"02-05", "02-05", 0},
		{"02-04", "02-05", -1},
		{"02-06", "02-05", 1},
		{"02-08", "02-05", 1},
		{"03-00", "02-08", 1},
		{"01-10", "01-11", -1},
	} {
		got, err := compareBoardVersions(tc.a, tc.b)
		if err != nil || got != tc.want {
			t.Errorf("compareBoardVersions(%q, %q) = (%d, %v), want %d", tc.a, tc.b, got, err, tc.want)
		}
	}
}

func TestParseVerReply(t *testing.T) {
	for _, tc := range []struct {
		raw       string
		main, dsp, panel string
		ok        bool
	}{
		{"VER MV01-10 DSP02-05 LCD01-01;", "01-10", "02-05", "01-01", true},
		{"VER MV01-10 DSP02-08 LCD01-01;", "01-10", "02-08", "01-01", true},
		{"ver mv01-10 dsp02-06 lcd01-01", "01-10", "02-06", "01-01", true},
		{"?;", "", "", "", false},
		{"VER MV01-10 DSP02-05;", "", "", "", false},
		{"VER MV01-10 XXX02-05 LCD01-01;", "", "", "", false},
	} {
		got, err := parseVerReply(tc.raw)
		if (err == nil) != tc.ok {
			t.Fatalf("parseVerReply(%q): err=%v, want ok=%t", tc.raw, err, tc.ok)
		}
		if tc.ok && (got.Main != tc.main || got.DSP != tc.dsp || got.Panel != tc.panel) {
			t.Errorf("parseVerReply(%q) = %+v", tc.raw, got)
		}
	}
}

func TestCheckWriteVersionGuard(t *testing.T) {
	const stockV0205 = "c5ca7361d8baa5891994c54baf94b1f879a7e504bc2a3f8f3e4181c7f7d53600"
	const scopeV0205 = "ecb7f23e335c3759a2c8b412ec23c0ea8de595b3d982d13f5e6a5894388ccf80"
	const eqV1V0205 = "be98a47aab00d5243cad5b03e97bdfcd8c87c8edef91ef6c318f0ccce43ee65b"
	const eqV2V0205 = "f27b34af250a2be1715b70860aa2f60ae27ad8a4cbc8d1b5062e7fdcf877d0ab"
	const otherDSP = "1111111111111111111111111111111111111111111111111111111111111111"

	cases := []struct {
		name      string
		target    string
		dry       bool
		preflight bool
		installed string
		imgVer    string
		sha       string
		wantErr   string
	}{
		{"live dsp missing installed", "dsp", false, false, "", "", stockV0205, "live DSP write blocked"},
		{"live dsp v02-05 ok", "dsp", false, false, "02-05", "", stockV0205, ""},
		{"live dsp V02-04 ok", "dsp", false, false, "V02-04", "", stockV0205, ""},
		{"live dsp v02-06 blocked", "dsp", false, false, "02-06", "", stockV0205, "refusing DSP downgrade"},
		{"live dsp v02-08 blocked", "dsp", false, false, "V02-08", "", stockV0205, "refusing DSP downgrade"},
		{"live dsp v02-08 rejects stock v02-05 even with image-version", "dsp", false, false, "02-08", "02-08", stockV0205, "matches stock AH065_V0205.dat"},
		{"live dsp v02-08 rejects scope v02-05 even with image-version", "dsp", false, false, "02-08", "02-08", scopeV0205, "bundled DSP-FFT scope image"},
		{"live dsp v02-08 rejects eq v1.0 v02-05 even with image-version", "dsp", false, false, "02-08", "02-08", eqV1V0205, "bundled RX audio EQ v1.0 image"},
		{"live dsp v02-08 rejects eq v2.0 v02-05 even with image-version", "dsp", false, false, "02-08", "02-08", eqV2V0205, "bundled RX audio EQ v2.0 image"},
		{"live dsp v02-08 allows unknown recovery dat with image-version", "dsp", false, false, "02-08", "02-08", otherDSP, ""},
		{"dry dsp without installed ok", "dsp", true, false, "", "", stockV0205, ""},
		{"dry dsp with v02-08 blocked", "dsp", true, false, "02-08", "", stockV0205, "refusing DSP downgrade"},
		{"preflight dsp without installed ok", "dsp", false, true, "", "", stockV0205, ""},
		{"preflight dsp with v02-08 blocked", "dsp", false, true, "02-08", "", stockV0205, "refusing DSP downgrade"},
		{"main without installed ok", "main", false, false, "", "", "", ""},
		{"main v01-10 ok", "main", false, false, "01-10", "", "", ""},
		{"main v01-09 ok", "main", false, false, "01-09", "", "", ""},
		{"main v01-11 blocked", "main", false, false, "01-11", "", "", "refusing MAIN downgrade"},
		{"panel v01-01 ok", "panel", false, false, "01-01", "", "", ""},
		{"panel v01-02 blocked", "panel", false, false, "01-02", "", "", "refusing PANEL downgrade"},
		{"main wrong image-version", "main", false, false, "01-10", "01-11", "", "does not match supported MAIN"},
		{"bad installed-version syntax", "dsp", false, false, "2.5", "", stockV0205, "invalid board version"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := checkWriteVersionGuard(tc.target, tc.dry, tc.preflight, tc.installed, tc.imgVer, tc.sha)
			if (err == nil) != (tc.wantErr == "") {
				t.Fatalf("got err=%v, want %q", err, tc.wantErr)
			}
			if tc.wantErr != "" && !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("err=%q does not contain %q", err.Error(), tc.wantErr)
			}
		})
	}
}

func TestRunCheckVersions(t *testing.T) {
	t.Run("probes bauds and detects factory DSP V02-08 downgrade risk", func(t *testing.T) {
		var tried []int
		opener := func(_ string, baud int) (serial.Port, error) {
			tried = append(tried, baud)
			if baud != 4800 {
				return &catPort{replies: map[string]string{}}, nil
			}
			return &catPort{replies: map[string]string{
				"ID;":        "ID0650;",
				"VERAH065H;": "VER MV01-10 DSP02-08 LCD01-01;",
			}}, nil
		}
		var out bytes.Buffer
		err := runCheckVersions("/dev/ttyUSB0", "", 0, opener, &out)
		if err == nil || !strings.Contains(err.Error(), "DSP V02-08 > V02-05") {
			t.Fatalf("got err=%v, want DSP V02-08 downgrade error", err)
		}
		if len(tried) != 4 || tried[3] != 4800 {
			t.Fatalf("tried bauds %v, want full probe ending at 4800", tried)
		}
		if !strings.Contains(out.String(), "DO NOT DOWNGRADE") || !strings.Contains(out.String(), "V02-08") {
			t.Fatalf("unexpected output:\n%s", out.String())
		}
	})

	t.Run("main target stays allowed on factory DSP V02-08 radio", func(t *testing.T) {
		opener := func(_ string, baud int) (serial.Port, error) {
			if baud != 38400 {
				t.Fatalf("unexpected baud %d", baud)
			}
			return &catPort{replies: map[string]string{
				"ID;":        "ID0650;",
				"VERAH065H;": "VER MV01-10 DSP02-08 LCD01-01;",
			}}, nil
		}
		var out bytes.Buffer
		if err := runCheckVersions("/dev/ttyUSB0", "main", 38400, opener, &out); err != nil {
			t.Fatalf("expected main target check to pass, got %v", err)
		}
	})

	t.Run("all boards at Dec 2022 versions passes and prints DSP flag hint", func(t *testing.T) {
		opener := func(_ string, _ int) (serial.Port, error) {
			return &catPort{replies: map[string]string{
				"ID;":        "ID0650;",
				"VERAH065H;": "VER MV01-10 DSP02-05 LCD01-01;",
			}}, nil
		}
		var out bytes.Buffer
		if err := runCheckVersions("/dev/ttyUSB0", "", 38400, opener, &out); err != nil {
			t.Fatalf("unexpected err: %v", err)
		}
		if !strings.Contains(out.String(), "--installed-version 02-05") {
			t.Fatalf("missing flag hint in output:\n%s", out.String())
		}
	})

	t.Run("non-FT-891 ID reply fails cleanly", func(t *testing.T) {
		opener := func(_ string, _ int) (serial.Port, error) {
			return &catPort{replies: map[string]string{
				"ID;": "ID0991;",
			}}, nil
		}
		var out bytes.Buffer
		err := runCheckVersions("/dev/ttyUSB0", "", 38400, opener, &out)
		if err == nil || !strings.Contains(err.Error(), "ID0991;") {
			t.Fatalf("got err=%v, want unexpected ID reply", err)
		}
	})
}
