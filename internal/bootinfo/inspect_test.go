package bootinfo

import (
	"bytes"
	"encoding/binary"
	"testing"
	"time"

	"go.bug.st/serial"
)

// One byte per Read to exercise fragmented replies without any serial devices.
type port struct {
	serial.Port
	commands []byte
	*bytes.Reader
}

func (p *port) Write(b []byte) (int, error) {
	p.commands = append(p.commands, b...)
	return len(b), nil
}
func (p *port) Read(b []byte) (int, error) {
	if p.Reader.Len() == 0 {
		return 0, nil
	}
	return p.Reader.Read(b[:1])
}
func (*port) ResetInputBuffer() error { return nil }
func (*port) Drain() error            { return nil }
func (*port) SetReadTimeout(d time.Duration) error {
	if d <= 0 || d > time.Second {
		panic("unbounded read")
	}
	return nil
}
func packet(data ...byte) []byte { return append(data, -sum(data)) }
func blockPacket(width, n int) []byte {
	b := make([]byte, width+1)
	b[0] = 0x36
	b[width] = byte(n*8 + 1)
	b = append(b, byte(n))
	for i := 0; i < n; i++ {
		lo, hi := i*4096, (i+1)*4096-1
		if i == 8 {
			hi = 65535
		}
		if i > 8 {
			lo, hi = (i-8)*65536, (i-7)*65536-1
		}
		b = binary.BigEndian.AppendUint32(b, uint32(lo))
		b = binary.BigEndian.AppendUint32(b, uint32(hi))
	}
	return packet(b...)
}
func transcript() []byte {
	b := packet(append([]byte{0x30, 15, 1, 13}, "4C03R5F61653R"...)...)
	b = append(b, packet(0x37, 2, 0, 128)...)
	return append(b, packet(0x35, 9, 1, 0, 0, 0, 0, 0, 5, 255, 255)...)
}
func TestInquiryOnly(t *testing.T) {
	for width := 1; width <= 3; width++ {
		in := append([]byte{0, 0xe6}, transcript()...)
		p := &port{Reader: bytes.NewReader(append(in, blockPacket(width, 14)...))}
		if err := Sync(p); err != nil {
			t.Fatal(err)
		}
		info, err := Inspect(p)
		if err != nil || info.Device != "4C03R5F61653R" || info.UnitBytes != 128 || info.UserMAT.Last != 0x5ffff || info.BlockLengthBytes != width || len(info.EraseBlocks) != 14 || p.Reader.Len() != 0 {
			t.Fatalf("%+v: %v", info, err)
		}
		if !bytes.Equal(p.commands, []byte{0, 0x55, 0x20, 0x27, 0x25, 0x26}) {
			t.Fatalf("unexpected commands: %x", p.commands)
		}
	}
	for n := 0; n < 256; n++ {
		if bytes.Contains([]byte{0, 0x55, 0x20, 0x27, 0x25, 0x26}, []byte{byte(n)}) {
			continue
		}
		p := &port{}
		if send(p, byte(n)) == nil || len(p.commands) != 0 {
			t.Fatalf("allowed %02x", n)
		}
	}
}
func TestSyncStops(t *testing.T) {
	for _, tc := range []struct{ in, want []byte }{
		{nil, make([]byte, 20)}, {[]byte{1}, []byte{0}}, {[]byte{0, 0xff}, []byte{0, 0x55}},
	} {
		p := &port{Reader: bytes.NewReader(tc.in)}
		if Sync(p) == nil || !bytes.Equal(p.commands, tc.want) {
			t.Fatalf("sync: %x", p.commands)
		}
	}
}
func TestBadDeviceAndUnit(t *testing.T) {
	for _, tc := range []struct {
		index  int
		value  byte
		repair bool
		want   []byte
	}{
		{2, 2, true, []byte{0x20}}, {3, 4, true, []byte{0x20}}, {16, 0, true, []byte{0x20}},
		{7, '4', true, []byte{0x20}}, {15, '4', true, []byte{0x20}}, {17, 0, false, []byte{0x20}},
		{22, 0, false, []byte{0x20, 0x27}}, {21, 64, true, []byte{0x20, 0x27}},
	} {
		b := transcript()
		b[tc.index] = tc.value
		if tc.repair {
			if tc.index < 18 {
				b[17] = -sum(b[:17])
			} else {
				b[22] = -sum(b[18:22])
			}
		}
		p := &port{Reader: bytes.NewReader(b)}
		if _, err := Inspect(p); err == nil || !bytes.Equal(p.commands, tc.want) {
			t.Fatalf("unexpected continuation %x", p.commands)
		}
	}
}
func TestBlockInquiryStops(t *testing.T) {
	good := blockPacket(2, 14)
	bad := bytes.Clone(good)
	bad[len(bad)-1]++
	count := bytes.Clone(good)
	count[3]++
	count[len(count)-1]--
	gap := bytes.Clone(good)
	gap[7]++
	gap[len(gap)-1]--
	for _, b := range [][]byte{nil, {0x80, 0x26}, {0x36, 0, 0, 0}, {0x36, 0xff}, {0x36, 0, 112}, good[:len(good)-1], bad, count, gap, blockPacket(2, 16)} {
		p := &port{Reader: bytes.NewReader(append(transcript(), b...))}
		info, err := Inspect(p)
		if err == nil || info.UserMAT == nil || info.UserMAT.Last != 0x5ffff || !bytes.Equal(p.commands, []byte{0x20, 0x27, 0x25, 0x26}) {
			t.Fatalf("lost bounds or failed to stop: %v, %x", err, p.commands)
		}
	}
}
