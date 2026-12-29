// Package bootinfo performs the FT-891's initial SCI sync and boot inquiries.
// It has no device/clock selection, baud switch, memory access or write path.
package bootinfo

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"syscall"
	"time"

	"go.bug.st/serial"
)

const Baud = 19200

// Both addresses are inclusive. These are reported addresses, not permissions.
type Area struct {
	First uint32 `json:"first"`
	Last  uint32 `json:"last"`
}

type Info struct {
	LastInquiry      string `json:"lastInquiry,omitempty"`
	Device           string `json:"device,omitempty"`
	UnitBytes        uint16 `json:"unitBytes,omitempty"`
	UserMAT          *Area  `json:"userMat,omitempty"`
	BlockLengthBytes int    `json:"blockLengthBytes,omitempty"`
	EraseBlocks      []Area `json:"eraseBlocks,omitempty"`
}

// A single allowlist for every byte this package can send. Never echo device
// data, retry a command on timeout, or fall through to a selection command.
func send(p serial.Port, cmd byte) error {
	switch cmd {
	case 0, 0x55, 0x20, 0x27, 0x25, 0x26:
	default:
		return fmt.Errorf("not a boot inquiry: 0x%02X", cmd)
	}
	n, err := p.Write([]byte{cmd})
	if err != nil {
		return err
	}
	if n != 1 {
		return io.ErrShortWrite
	}
	for {
		err = p.Drain()
		if !errors.Is(err, syscall.EINTR) {
			return err
		}
	}
}

// A single deadline covers the whole reply, even on fragmented input.
func read(p serial.Port, dst []byte, until time.Time) error {
	for len(dst) > 0 {
		remaining := time.Until(until)
		if remaining <= 0 {
			return io.ErrUnexpectedEOF
		}
		if err := p.SetReadTimeout(remaining); err != nil {
			return err
		}
		n, err := p.Read(dst)
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrUnexpectedEOF
		}
		dst = dst[n:]
	}
	return nil
}

// Sync is only for a fresh MAIN/PANEL boot session, not a radio in normal use.
func Sync(p serial.Port) error {
	if err := p.ResetInputBuffer(); err != nil {
		return err
	}
	var b [1]byte
	for attempt := 0; attempt < 20; attempt++ {
		if err := send(p, 0); err != nil {
			return err
		}
		err := read(p, b[:], time.Now().Add(20*time.Millisecond))
		if errors.Is(err, io.ErrUnexpectedEOF) {
			continue
		}
		if err != nil {
			return err
		}
		if b[0] != 0 {
			return fmt.Errorf("unexpected sync response")
		}
		if err := p.ResetInputBuffer(); err != nil {
			return err
		}
		time.Sleep(100 * time.Millisecond)
		if err := send(p, 0x55); err != nil {
			return err
		}
		if err := read(p, b[:], time.Now().Add(time.Second)); err != nil {
			return err
		}
		if b[0] != 0xe6 {
			return fmt.Errorf("missing boot sync confirmation")
		}
		return nil
	}
	return fmt.Errorf("no response at %d baud", Baud)
}

func inquiry(p serial.Port, cmd byte, n int) ([]byte, error) {
	time.Sleep(10 * time.Millisecond)
	if err := send(p, cmd); err != nil {
		return nil, err
	}
	r := make([]byte, n)
	if err := read(p, r, time.Now().Add(500*time.Millisecond)); err != nil {
		return nil, err
	}
	if r[0] != cmd+0x10 || int(r[1]) != n-3 || sum(r) != 0 {
		return nil, fmt.Errorf("invalid reply header or checksum")
	}
	return r[2 : n-1], nil
}

func sum(data []byte) byte {
	var v byte
	for _, b := range data {
		v += b
	}
	return v
}

func area(data []byte) Area {
	return Area{binary.BigEndian.Uint32(data[:4]), binary.BigEndian.Uint32(data[4:8])}
}

// REJ09B0413-0200 pp. 1073–74, 1082. Send just the inquiry opcode.
// The general format and the 0x36 description disagree about size width.
// All 165x maps fit in one significant byte (at most 24 ranges); recognize
// up to two leading zeros without probing again. Require count, size and sum.
func blocks(p serial.Port, info *Info) error {
	time.Sleep(10 * time.Millisecond)
	if err := send(p, 0x26); err != nil {
		return err
	}
	until := time.Now().Add(500 * time.Millisecond)
	var buf [4 + 1 + 24*8 + 1]byte
	if err := read(p, buf[:2], until); err != nil {
		return err
	}
	if buf[0] != 0x36 {
		return fmt.Errorf("unexpected erase map marker 0x%02X", buf[0])
	}
	width := 1
	for buf[width] == 0 && width < 3 {
		width++
		if err := read(p, buf[width:width+1], until); err != nil {
			return err
		}
	}
	size := int(buf[width])
	if size < 9 || size > 1+24*8 || (size-1)%8 != 0 {
		return fmt.Errorf("invalid erase map length %d", size)
	}
	end := width + 1 + size + 1
	if err := read(p, buf[width+1:end], until); err != nil {
		return err
	}
	count := int(buf[width+1])
	if size != 1+count*8 || sum(buf[:end]) != 0 {
		return fmt.Errorf("invalid erase block count or checksum")
	}
	info.BlockLengthBytes = width
	for i := 0; i < count; i++ {
		info.EraseBlocks = append(info.EraseBlocks, area(buf[width+2+i*8:]))
	}
	return nil
}

// Inspect runs after sync. Return validated fields even on a later failure.
// Never let reported geometry change the length of a transfer or readback.
func Inspect(p serial.Port) (Info, error) {
	info := Info{LastInquiry: "device"}
	id, err := inquiry(p, 0x20, 18)
	if err != nil {
		return info, fmt.Errorf("device inquiry: %w", err)
	}
	if id[0] != 1 || id[1] != 13 {
		return info, fmt.Errorf("invalid device count or product length")
	}
	for _, b := range id[2:] {
		if b < 32 || b > 126 {
			return info, fmt.Errorf("invalid device product")
		}
	}
	// Do not echo arbitrary serial input or send another inquiry to an
	// unknown product, even if the four-byte code happens to match.
	if string(id[2:]) != "4C03R5F61653R" {
		return info, fmt.Errorf("unexpected boot product; expected 4C03R5F61653R")
	}
	info.Device = string(id[2:])
	info.LastInquiry = "programming-unit"
	unit, err := inquiry(p, 0x27, 5)
	if err != nil {
		return info, fmt.Errorf("programming unit: %w", err)
	}
	info.UnitBytes = binary.BigEndian.Uint16(unit)
	if info.UnitBytes != 128 {
		return info, fmt.Errorf("unsupported programming unit")
	}
	info.LastInquiry = "user-mat"
	mat, err := inquiry(p, 0x25, 12)
	if err != nil {
		return info, fmt.Errorf("User MAT: %w", err)
	}
	if mat[0] != 1 {
		return info, fmt.Errorf("expected one User MAT area")
	}
	bounds := area(mat[1:])
	info.UserMAT = &bounds
	if bounds.First != 0 || (bounds.Last != 0x5ffff && bounds.Last != 0x7ffff) {
		return info, fmt.Errorf("unsupported device or geometry")
	}
	info.LastInquiry = "erase-map"
	if err := blocks(p, &info); err != nil {
		return info, fmt.Errorf("erase map: %w", err)
	}
	// Figure 24.4(1): 8 x 4 KiB, 1 x 32 KiB, 5 x 64 KiB. A larger
	// reported MAT is useful evidence, never authority to write or read it.
	if bounds.Last != 0x5ffff || len(info.EraseBlocks) != 14 {
		return info, fmt.Errorf("unsupported User MAT or erase block count")
	}
	var next uint32
	for i, b := range info.EraseBlocks {
		size := uint32(0x10000)
		if i < 8 {
			size = 0x1000
		} else if i == 8 {
			size = 0x8000
		}
		if b.First != next || b.Last != next+size-1 {
			return info, fmt.Errorf("unsupported erase block %d", i)
		}
		next += size
	}
	return info, nil
}

func (info Info) Print(w io.Writer) {
	if info.Device != "" {
		fmt.Fprintf(w, "Device: %s\n", info.Device)
	}
	if info.UnitBytes != 0 {
		fmt.Fprintf(w, "Programming unit: %d bytes\n", info.UnitBytes)
	}
	if a := info.UserMAT; a != nil {
		fmt.Fprintf(w, "User MAT: 0x%06X..0x%06X inclusive\n", a.First, a.Last)
	}
	if info.EraseBlocks != nil {
		fmt.Fprintf(w, "Erase map: %d blocks (%d-byte length)\n", len(info.EraseBlocks), info.BlockLengthBytes)
		for i, a := range info.EraseBlocks {
			fmt.Fprintf(w, "  EB%d: 0x%06X..0x%06X inclusive\n", i, a.First, a.Last)
		}
	}
}
