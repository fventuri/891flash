// ft891flash - Yaesu FT-891 firmware writer for Linux, Windows and macOS.
//
// A Go port of ft891_flash.py. Writes the MAIN, front-panel, or DSP firmware
// over the radio's serial programming interface. Protocol reverse-engineered
// from YFSW023.exe; see the Python reference and PROTOCOL.md for details.
//
// Usage:
//
//	ft891flash --main --readback /dev/ttyUSB0 AH065_M_V0110.bin
//	ft891flash --panel --readback /dev/ttyUSB0 AH065_P_V0101.bin
//	ft891flash --dsp --installed-version 02-05 /dev/ttyUSB0 AH065_V0205.dat
//	ft891flash --check-versions /dev/ttyUSB0     (normal-mode CAT version check)
//	ft891flash --main --dry-run /dev/ttyUSB0     (read-only handshake, no write)
//	ft891flash --list                            (list serial ports)
//
// On Windows the port is a COM name, e.g.  ft891flash --main --readback COM5 fw.bin
//
// Entry (physical, done before running):
//
//	MAIN  - rear PGM slide switch LEFT, then power on (blank display).
//	PANEL - slide switch RIGHT (normal); hold [PWR/LOCK]+[BAND]+[FAST] at
//	        power-on (TX/BUSY LED glows orange).
//	DSP   - slide switch RIGHT (normal); hold [PWR/LOCK]+[F]+[C] at
//	        power-on (display reads "DSP WRITE MODE").
//
// WARNING: Experimental. Post-write readback has only been tested in simulation.
// Use at your own risk and keep the original updater available.
package main

import (
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"os"
	"strings"
	"syscall"
	"time"

	"github.com/fventuri/891flash/internal/bootinfo"
	"go.bug.st/serial"
)

const (
	firmwareSize = 0x60000 // 384 KB (same for MAIN and PANEL)
	blockSize    = 128     // bytes per data block

	xferCmd = 0x50 // data-transfer command byte (0x496c14)
	xferAck = 0x06 // data-transfer ACK byte     (0x496c54)

	dspBaud  = 38400
	dspSync  = 0x07
	dspBlock = 1024
	dspAck   = 0x06
)

// Post-handshake program baud (step 6). MAIN switches up to 57600; PANEL stays
// at 19200 (YFSW023 FUN_0048e7e8: 0xe100 vs 0x4b00, per target flag @+0x3cc).
var programBaud = map[string]int{"main": 57600, "panel": 19200}

// Line format: 8-N-2 (TWO stop bits) for every target. YFSW023 sets this
// unconditionally (FUN_0048ddcc); a USB capture confirms CP210x
// SET_LINE_CTL=0x0802. It matters for PANEL: that CPU is flashed by the MAIN
// relaying each byte to it over SSI, and the extra stop bit's idle time lets the
// relay keep up with a 134-byte block sent back-to-back. MAIN tolerates 8-N-1
// but we match the official updater anyway.
const stopBits = serial.TwoStopBits

// Step 3: 7-byte model-echo packet  [cmd] [len] ["4C03"] [cksum]
var packetEchoModel = []byte{0x10, 0x04, 0x34, 0x43, 0x30, 0x33, 0x12}

// Step 4: 4-byte segment-select packet  [cmd] [0x01] [0x00] [cksum]
var packetSegmentSel = []byte{0x11, 0x01, 0x00, 0xEE}

// Step 5: 10-byte memory/baud config packet - differs by target (YFSW023
// FUN_0048e6b4, tables at 0x953f0 / 0x953fc). Byte 9 is the checksum.
var packetConfig = map[string][]byte{
	"main":  {0x3F, 0x07, 0x02, 0x40, 0x04, 0x56, 0x02, 0x04, 0x02, 0x16},
	"panel": {0x3F, 0x07, 0x00, 0xC0, 0x04, 0x56, 0x02, 0x04, 0x02, 0x98},
}

// ---------------------------------------------------------------------------
// Low-level serial helpers
// ---------------------------------------------------------------------------

func openPort(name string, baud int) (serial.Port, error) {
	mode := lineMode(baud)
	if baud != dspBaud {
		mode.InitialStatusBits = &serial.ModemOutputBits{}
	}
	return serial.Open(name, mode)
}

func lineMode(baud int) *serial.Mode {
	return &serial.Mode{BaudRate: baud, DataBits: 8, Parity: serial.NoParity,
		StopBits: stopBits}
}

// isEINTR reports whether err is (or wraps) an "interrupted system call". Go's
// scheduler delivers SIGURG for async goroutine preemption, which interrupts
// blocking syscalls. go.bug.st/serial retries EINTR inside Read but NOT inside
// Write or Drain, so we handle those here (as CPython/pyserial do transparently).
func isEINTR(err error) bool {
	return errors.Is(err, syscall.EINTR) ||
		strings.Contains(err.Error(), "interrupted system call")
}

func send(p serial.Port, data ...byte) error {
	// Write everything, retrying on EINTR and advancing past partial writes.
	// write(2) reports EINTR only when zero bytes were written, so retrying the
	// remaining slice never re-sends bytes the radio already received.
	for len(data) > 0 {
		n, err := p.Write(data)
		data = data[n:]
		if err != nil {
			if isEINTR(err) {
				continue
			}
			return err
		}
	}
	// Drain (tcdrain) waits until fully transmitted (pyserial flush()); it too
	// can be interrupted by a signal.
	for {
		err := p.Drain()
		if err == nil {
			return nil
		}
		if !isEINTR(err) {
			return err
		}
	}
}

// recv reads exactly n bytes within the timeout. It returns (nil, nil) on
// timeout (the Python None), and a non-nil error only for real I/O errors.
func recv(p serial.Port, n int, timeout time.Duration) ([]byte, error) {
	deadline := time.Now().Add(timeout)
	buf := make([]byte, 0, n)
	for len(buf) < n {
		rem := time.Until(deadline)
		if rem <= 0 {
			break
		}
		if err := p.SetReadTimeout(rem); err != nil {
			return nil, err
		}
		tmp := make([]byte, n-len(buf))
		m, err := p.Read(tmp)
		if err != nil {
			return nil, err
		}
		if m == 0 {
			break // timeout
		}
		buf = append(buf, tmp[:m]...)
	}
	if len(buf) != n {
		return nil, nil
	}
	return buf, nil
}

// drainTail reads up to max bytes with a short timeout, for diagnostics.
func drainTail(p serial.Port, max int, timeout time.Duration) []byte {
	_ = p.SetReadTimeout(timeout)
	buf := make([]byte, max)
	n, err := p.Read(buf)
	if err != nil || n <= 0 {
		return nil
	}
	return buf[:n]
}

func expectAck(p serial.Port, context string, timeout time.Duration) error {
	resp, err := recv(p, 1, timeout)
	if err != nil {
		return err
	}
	if resp == nil {
		return fmt.Errorf("%s: timeout waiting for ACK", context)
	}
	if resp[0] != 0x06 {
		return fmt.Errorf("%s: expected 0x06, got 0x%02X", context, resp[0])
	}
	return nil
}

func hexSpace(b []byte) string {
	parts := make([]string, len(b))
	for i, v := range b {
		parts[i] = fmt.Sprintf("%02x", v)
	}
	return strings.Join(parts, " ")
}

// ---------------------------------------------------------------------------
// Protocol steps (MAIN / PANEL)
// ---------------------------------------------------------------------------

// A Renesas reply contains a marker, payload length, payload and checksum.
func checkReply(resp []byte, marker byte, label string) error {
	if len(resp) < 3 || resp[0] != marker || int(resp[1]) != len(resp)-3 || checksum(resp) != 0 {
		return fmt.Errorf("%s: invalid reply header or checksum: %x", label, resp)
	}
	return nil
}

func sendPacketExpectAck(port serial.Port, packet []byte, context string) error {
	time.Sleep(10 * time.Millisecond)
	if err := send(port, packet...); err != nil {
		return err
	}
	time.Sleep(2 * time.Millisecond)
	if err := expectAck(port, context, 500*time.Millisecond); err != nil {
		return err
	}
	fmt.Println("  ACK")
	return nil
}

func step6BaudSwitch(port serial.Port, target string) error {
	// Keep the exact handle that passed the inquiries. A path could be
	// reassigned to another device between Close and Open.
	pb := programBaud[target]
	time.Sleep(50 * time.Millisecond)
	if err := port.SetMode(lineMode(pb)); err != nil {
		return err
	}
	time.Sleep(50 * time.Millisecond)
	if err := send(port, 0x06); err != nil {
		return err
	}
	time.Sleep(2 * time.Millisecond)
	if err := expectAck(port, "Baud-rate echo", 500*time.Millisecond); err != nil {
		return err
	}
	fmt.Printf("  Now at %d baud\n", pb)
	return nil
}

// REJ09B0413-0200, Table 29.14: up to 9 s for 384 KiB at 25 C.
// The ACK comes after erase. Allow additional time for the serial relay.
const eraseTimeout = 15 * time.Second

func uncertainErase(err error) error {
	return fmt.Errorf("erase completion unknown (%w). Keep power on; do not retry while erase may be active. Once idle, follow Yaesu's recovery procedure for this board", err)
}

func step7Erase(port serial.Port) error {
	fmt.Printf("  Erasing flash (waiting up to %s for ACK; keep power on) ... ", eraseTimeout)
	if err := send(port, 0x40); err != nil {
		return uncertainErase(err)
	}
	time.Sleep(2 * time.Millisecond)
	resp, err := recv(port, 1, eraseTimeout)
	if err != nil {
		return uncertainErase(err)
	}
	if resp == nil {
		return uncertainErase(errors.New("ACK timeout"))
	}
	switch resp[0] {
	case 0x06:
		fmt.Println("OK")
		return nil
	case 0x15, 0x80:
		return fmt.Errorf("erase command rejected (0x%02X)", resp[0])
	case 0xc0:
		return fmt.Errorf("radio reported an erase error (0xC0); once idle, follow Yaesu's recovery procedure for this board")
	default:
		return uncertainErase(fmt.Errorf("unexpected reply 0x%02X", resp[0]))
	}
}

func (r *mcuReport) stepPollStatus(port serial.Port, label string) error {
	r.Phase = "status"
	time.Sleep(10 * time.Millisecond)
	if err := send(port, 0x4F); err != nil {
		return err
	}
	time.Sleep(2 * time.Millisecond)
	resp, err := recv(port, 5, 500*time.Millisecond)
	if err != nil {
		return err
	}
	if resp == nil {
		return fmt.Errorf("status poll %s: timeout", label)
	}
	if err := checkReply(resp, 0x5f, "status poll "+label); err != nil {
		return err
	}
	r.Status = append(r.Status, statusPoll{State: resp[2], Error: resp[3]})
	if resp[3] != 0x00 {
		return fmt.Errorf("status poll %s: error code 0x%02X", label, resp[3])
	}
	fmt.Printf("  OK (%x)\n", resp)
	return nil
}

// stepRedirectable handles 0x4C/0x4D which reply 0x06, or 0xCC/0xCD + a byte.
func stepRedirectable(port serial.Port, cmd, redirect byte, context string) error {
	time.Sleep(10 * time.Millisecond)
	if err := send(port, cmd); err != nil {
		return err
	}
	time.Sleep(2 * time.Millisecond)
	resp, err := recv(port, 1, 500*time.Millisecond)
	if err != nil {
		return err
	}
	if resp == nil {
		return fmt.Errorf("%s: timeout", context)
	}
	if resp[0] == redirect {
		sub, _ := recv(port, 1, 100*time.Millisecond)
		subStr := "??"
		if sub != nil {
			subStr = fmt.Sprintf("%02X", sub[0])
		}
		return fmt.Errorf("%s: redirect 0x%02X n=0x%s", context, redirect, subStr)
	}
	if resp[0] != 0x06 {
		return fmt.Errorf("%s: unexpected 0x%02X", context, resp[0])
	}
	fmt.Println("  ACK")
	return nil
}

func stepWriteConfirm(port serial.Port) error {
	time.Sleep(10 * time.Millisecond)
	if err := send(port, 0x43); err != nil {
		return err
	}
	time.Sleep(2 * time.Millisecond)
	if err := expectAck(port, "Write confirm", 500*time.Millisecond); err != nil {
		return err
	}
	fmt.Println("  ACK")
	return nil
}

func (r *mcuReport) stepTransfer(port serial.Port, firmware []byte) error {
	r.Phase = "transfer"
	start := time.Now()
	defer func() { r.TransferMS = time.Since(start).Milliseconds() }()
	total := len(firmware) / blockSize
	fmt.Printf("  Sending %d × %d B blocks:\n", total, blockSize)
	for i := 0; i < total; i++ {
		addr := i * blockSize
		block := firmware[addr : addr+blockSize]
		body := make([]byte, 0, 5+blockSize)
		body = append(body, xferCmd)
		body = append(body, byte(addr>>24), byte(addr>>16), byte(addr>>8), byte(addr))
		body = append(body, block...) // 133 bytes so far
		cks := checksum(body)
		if err := send(port, append(body, cks)...); err != nil { // 134 bytes
			return err
		}
		resp, err := recv(port, 1, 10000*time.Millisecond)
		if err != nil {
			return err
		}
		if resp == nil || resp[0] != xferAck {
			got := "timeout"
			if resp != nil {
				got = fmt.Sprintf("0x%02X", resp[0])
			}
			tail := drainTail(port, 16, 200*time.Millisecond)
			hint := "; nothing further"
			if len(tail) > 0 {
				hint = "; late bytes: " + hexSpace(tail)
			}
			return fmt.Errorf("block %d/%d (addr 0x%05X): no ACK (%s)%s", i+1, total, addr, got, hint)
		}
		r.BlockACKs++
		if (i+1)%256 == 0 || i == total-1 {
			pct := (i + 1) * 100 / total
			fmt.Printf("    %3d%%  addr 0x%05X\n", pct, addr+blockSize)
		}
	}

	// End-of-transfer marker: address 0xFFFFFFFF, no data.
	r.Phase = "end-marker"
	end := []byte{xferCmd, 0xFF, 0xFF, 0xFF, 0xFF}
	if err := send(port, append(end, checksum(end))...); err != nil {
		return err
	}
	if err := expectAck(port, "end-of-transfer", 10*time.Second); err != nil {
		return err
	}
	r.EndACK = true
	return nil
}

func stepCompletion(port serial.Port) (uint32, error) {
	time.Sleep(10 * time.Millisecond)
	if err := send(port, 0x4B); err != nil {
		return 0, err
	}
	time.Sleep(2 * time.Millisecond)
	resp, err := recv(port, 7, 500*time.Millisecond)
	if err != nil {
		return 0, err
	}
	if resp == nil {
		return 0, fmt.Errorf("completion poll: timeout or truncated reply")
	}
	if err := checkReply(resp, 0x5b, "User MAT sum check"); err != nil {
		return 0, err
	}
	return binary.BigEndian.Uint32(resp[2:6]), nil
}

// checksum is the two's-complement sum-to-zero over body: (-sum) & 0xFF.
func checksum(body []byte) byte {
	var sum int
	for _, b := range body {
		sum += int(b)
	}
	return byte(-sum)
}

// ---------------------------------------------------------------------------
// DSP write path
// ---------------------------------------------------------------------------

func dspSyncStep(portName string) (serial.Port, error) {
	fmt.Printf("  Syncing at %d baud ... ", dspBaud)
	port, err := openPort(portName, dspBaud)
	if err != nil {
		return nil, err
	}
	_ = port.ResetInputBuffer()
	got := "timeout"
	for attempt := 0; attempt < 3; attempt++ {
		if err := send(port, dspSync); err != nil {
			port.Close()
			return nil, err
		}
		resp, err := recv(port, 1, 3000*time.Millisecond)
		if err != nil {
			port.Close()
			return nil, err
		}
		if resp != nil && resp[0] == dspAck {
			fmt.Printf("OK (0x%02X)\n", dspAck)
			return port, nil
		}
		if resp != nil {
			got = fmt.Sprintf("0x%02X", resp[0])
		} else {
			got = "timeout"
		}
		if attempt < 2 {
			fmt.Printf("retry (%s) ... ", got)
			_ = port.ResetInputBuffer()
		}
	}
	port.Close()
	return nil, fmt.Errorf(
		"DSP sync failed: sent 0x%02X, expected 0x%02X, got %s. "+
			"Enter DSP WRITE MODE (PGM switch RIGHT; hold [PWR/LOCK]+[F]+[C] at power-on) and retry",
		dspSync, dspAck, got)
}

func dspTransfer(port serial.Port, data []byte) error {
	if pad := (-len(data)) % dspBlock; pad != 0 {
		pad = (pad + dspBlock) % dspBlock
		data = append(append([]byte{}, data...), make([]byte, pad)...)
	}
	total := len(data) / dspBlock
	fmt.Printf("  Sending %d × %d B blocks:\n", total, dspBlock)
	for i := 0; i < total; i++ {
		block := data[i*dspBlock : (i+1)*dspBlock]
		if err := send(port, block...); err != nil {
			return err
		}
		resp, err := recv(port, 1, 3000*time.Millisecond)
		if err != nil {
			return err
		}
		if resp == nil || resp[0] != dspAck {
			got := "timeout"
			if resp != nil {
				got = fmt.Sprintf("0x%02X", resp[0])
			}
			tail := drainTail(port, 16, 200*time.Millisecond)
			hint := "; nothing further"
			if len(tail) > 0 {
				hint = "; late bytes: " + hexSpace(tail)
			}
			return fmt.Errorf("block %d/%d: no ACK (%s)%s", i+1, total, got, hint)
		}
		if (i+1)%16 == 0 || i == total-1 {
			fmt.Printf("    %3d%%  block %d/%d\n", (i+1)*100/total, i+1, total)
		}
	}
	return nil
}

func writeDSP(portName, firmwarePath string, firmware []byte, dryRun bool) error {
	fmt.Println("FT-891 DSP firmware writer  —  DSP WRITE MODE")
	if dryRun {
		fmt.Printf("Port: %s   *** DRY RUN: sync only, no data written ***\n", portName)
	} else {
		fmt.Printf("Port: %s   Firmware: %s  (%d bytes)\n", portName, firmwarePath, len(firmware))
	}
	fmt.Println()

	fmt.Println("Step 0: DSP sync")
	port, err := dspSyncStep(portName)
	if err != nil {
		return err
	}
	defer port.Close()

	if dryRun {
		fmt.Println()
		fmt.Println(strings.Repeat("=", 50))
		fmt.Println("DRY RUN OK — radio answered the DSP sync (0x07 -> 0x06). No data")
		fmt.Println("was written. Power-cycle back to normal use, or re-run without")
		fmt.Println("--dry-run to perform the real write.")
		return nil
	}

	fmt.Println("Step 1: Firmware data transfer")
	if err := dspTransfer(port, firmware); err != nil {
		return err
	}
	fmt.Println("  Transfer complete")

	fmt.Println()
	fmt.Println(strings.Repeat("=", 50))
	fmt.Println("DSP firmware written successfully.")
	fmt.Println()
	fmt.Println("Next steps:")
	fmt.Println("  1. Turn the power supply OFF, then disconnect USB.")
	fmt.Println("  2. Power-cycle normally and confirm via Menu 18-02 [DSP VERSION].")
	return nil
}

// ---------------------------------------------------------------------------
// MAIN / PANEL write path
// ---------------------------------------------------------------------------

func (r *mcuReport) writeFirmware(portName string, firmware []byte) error {
	target, dryRun := r.Target, r.DryRun
	if target != "main" && target != "panel" {
		return fmt.Errorf("expected MAIN or PANEL")
	}
	if !dryRun || firmware != nil {
		if err := validateImage(firmware, target); err != nil {
			return err
		}
	}
	if !dryRun && !r.Readback {
		return fmt.Errorf("%s requires --readback; stopped before connecting", strings.ToUpper(target))
	}
	modeDesc := map[string]string{"main": "PGM SW mode", "panel": "[BAND]+[FAST] mode"}[target]
	fmt.Printf("FT-891 %s firmware writer  —  %s\n", strings.ToUpper(target), modeDesc)
	if dryRun {
		fmt.Println("*** DRY RUN: read-only handshake, no erase/write ***")
	} else {
		fmt.Printf("Firmware: %d KiB\n", len(firmware)/1024)
	}
	fmt.Println()

	r.Phase = "sync"
	fmt.Println("Step 0: Sync at 19200 baud")
	port, err := openPort(portName, bootinfo.Baud)
	if err != nil {
		return err
	}
	defer port.Close()
	if err := bootinfo.Sync(port); err != nil {
		return fmt.Errorf("initial sync: %w", err)
	}
	r.Baud = bootinfo.Baud
	if err := r.handshakeAndErase(port); err != nil || dryRun {
		return err
	}

	fmt.Println("Step 8a: Status poll #1")
	if err := r.stepPollStatus(port, "#1"); err != nil {
		return err
	}

	fmt.Println("Step 8b: Status poll #2")
	if err := r.stepPollStatus(port, "#2"); err != nil {
		return err
	}

	r.Phase = "prepare-transfer"
	fmt.Println("Step 9: Sector write command")
	if err := stepRedirectable(port, 0x4C, 0xCC, "Sector write"); err != nil {
		return err
	}

	fmt.Println("Step 10: Page finalise")
	if err := stepRedirectable(port, 0x4D, 0xCD, "Page finalise"); err != nil {
		return err
	}

	fmt.Println("Step 8c: Status poll #3")
	if err := r.stepPollStatus(port, "#3"); err != nil {
		return err
	}

	r.Phase = "prepare-transfer"
	fmt.Println("Step 11: Write confirmation")
	if err := stepWriteConfirm(port); err != nil {
		return err
	}

	fmt.Println("Step 12: Firmware data transfer")
	if err := r.stepTransfer(port, firmware); err != nil {
		return err
	}
	fmt.Printf("  ACKs: %d blocks + end marker in %d ms\n", r.BlockACKs, r.TransferMS)

	fmt.Println("Step 13: Completion poll")
	if err := r.verifyProgrammed(port, firmware); err != nil {
		return err
	}

	fmt.Println()
	fmt.Println(strings.Repeat("=", 50))
	fmt.Println("Firmware written successfully.")
	fmt.Println()
	fmt.Println("Next steps:")
	fmt.Println("  1. Turn the power supply OFF and remove DC.")
	if target == "main" {
		fmt.Println("  2. Slide the rear PGM switch back to the RIGHT.")
	}
	fmt.Println("  Then disconnect the USB cable and power-cycle normally.")
	return nil
}

// Never continue to programming without a validated geometry and an erase ACK.
func (r *mcuReport) handshakeAndErase(port serial.Port) error {
	target := r.Target
	fmt.Println("Steps 1-2: boot device, unit and flash geometry")
	info, err := bootinfo.Inspect(port)
	r.Info = info
	r.Phase = info.LastInquiry
	info.Print(os.Stdout)
	if err != nil {
		return fmt.Errorf("stopped before erase: %w", err)
	}

	if r.DryRun {
		fmt.Println()
		fmt.Println(strings.Repeat("=", 50))
		fmt.Println("DRY RUN OK — boot inquiries only. No erase or write was sent.")
		fmt.Println("This does not verify the User MAT sum or flash contents.")
		return nil
	}

	r.Phase = "selection"
	fmt.Println("Step 3: Echo model code")
	if err := sendPacketExpectAck(port, packetEchoModel, "Echo model"); err != nil {
		return err
	}

	fmt.Println("Step 4: Segment select")
	if err := sendPacketExpectAck(port, packetSegmentSel, "Segment select"); err != nil {
		return err
	}

	fmt.Println("Step 5: Memory/baud config")
	if err := sendPacketExpectAck(port, packetConfig[target], "Config"); err != nil {
		return err
	}

	fmt.Printf("Step 6: Switch to %d baud\n", programBaud[target])
	r.Phase = "baud-switch"
	err = step6BaudSwitch(port, target)
	if err != nil {
		return err
	}

	r.Baud = programBaud[target]
	r.Phase = "erase"
	fmt.Println("Step 7: Trigger flash erase")
	start := time.Now()
	r.EraseAttempted = true
	err = step7Erase(port)
	r.EraseACK = err == nil
	r.EraseWaitMS = time.Since(start).Milliseconds()
	fmt.Printf("  Erase wait: %d ms\n", r.EraseWaitMS)
	return err
}

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

func main() {
	var (
		fMain          = flag.Bool("main", false, "Write the MAIN CPU firmware (rear PGM switch LEFT at power-on)")
		fPanel         = flag.Bool("panel", false, "Write the front-panel firmware ([PWR/LOCK]+[BAND]+[FAST] at power-on)")
		fDSP           = flag.Bool("dsp", false, "Write the DSP firmware (hold [PWR/LOCK]+[F]+[C] at power-on -> \"DSP WRITE MODE\"; firmware is the raw .dat)")
		fDry           = flag.Bool("dry-run", false, "Check supplied file and handshake; never erase or write")
		fPreflight     = flag.Bool("preflight", false, "Check a final image without a serial port")
		fReadback      = flag.Bool("readback", false, "Compare all MCU bytes after programming (required for MAIN and PANEL)")
		fCheckVersions = flag.Bool("check-versions", false, "Query installed MAIN/PANEL/DSP versions over normal-mode CAT and check for downgrade risk")
		fCatBaud       = flag.Int("cat-baud", 0, "CAT baud rate for --check-versions (0 probes 38400, 19200, 9600, 4800)")
		fInstalledVer  = flag.String("installed-version", "", "Installed board version VV-RR from Menu 18-01/18-02/18-03 or --check-versions (required for live --dsp writes)")
		fImageVer      = flag.String("image-version", "", "Target image version VV-RR (optional; defaults to Dec 2022 public version)")
		expected       string
		reportPath     = flag.String("report", "", "Save MAIN/PANEL diagnostics to a new local JSON file")
		fList          = flag.Bool("list", false, "List available serial ports and exit")
	)
	flag.Func("expect-sha256", "Trusted BOARD:SHA256 of the final image", func(value string) error {
		if value == "" || expected != "" {
			return errors.New("supply one nonempty BOARD:SHA256")
		}
		expected = value
		return nil
	})
	flag.Usage = usage
	flag.Parse()

	if *fList {
		listPorts()
		return
	}

	targets := 0
	target := ""
	if *fMain {
		targets++
		target = "main"
	}
	if *fPanel {
		targets++
		target = "panel"
	}
	if *fDSP {
		targets++
		target = "dsp"
	}

	if *fCheckVersions {
		if targets > 1 {
			fail("at most one of --main, --panel or --dsp may be combined with --check-versions")
		}
		if *fDry || *fPreflight || *fReadback || expected != "" || *reportPath != "" || *fInstalledVer != "" || *fImageVer != "" {
			fail("--check-versions cannot be combined with flash/preflight flags")
		}
		args := flag.Args()
		if len(args) != 1 {
			fail("--check-versions requires one PORT argument and no firmware file")
		}
		if err := runCheckVersions(args[0], target, *fCatBaud, openPort, os.Stdout); err != nil {
			fmt.Fprintf(os.Stderr, "\nERROR: %v\n", err)
			os.Exit(1)
		}
		return
	}
	if *fCatBaud != 0 {
		fail("--cat-baud is only valid with --check-versions")
	}

	if targets != 1 {
		fail("exactly one of --main, --panel or --dsp is required")
	}

	if *reportPath != "" && (*fPreflight || target == "dsp") {
		fail("--report requires a MAIN or PANEL handshake or write")
	}
	if *fReadback && (*fDry || *fPreflight || target == "dsp") {
		fail("--readback requires a real MAIN or PANEL write")
	}
	if *fPreflight && *fDry {
		fail("choose either --preflight or --dry-run")
	}
	args := flag.Args()
	var portName, firmwarePath string
	if *fPreflight {
		if len(args) != 1 {
			fail("--preflight requires one firmware file and no port")
		}
		firmwarePath = args[0]
	} else {
		if len(args) < 1 || len(args) > 2 {
			fail("expected PORT [firmware]; put all flags first")
		}
		portName = args[0]
		if len(args) == 2 {
			firmwarePath = args[1]
		}
	}
	var firmware []byte
	var err error
	if firmwarePath != "" {
		firmware, err = prepareImage(firmwarePath, target, expected)
		if err != nil {
			fmt.Fprintln(os.Stderr, "Preflight failed:", err)
			os.Exit(1)
		}
	} else if !*fDry || expected != "" {
		fail("firmware required except for a handshake-only dry run")
	} else {
		fmt.Println("Handshake only: no image supplied or checked.")
	}
	if err := checkWriteVersionGuard(target, *fDry, *fPreflight, *fInstalledVer, *fImageVer, sha256HexBytes(firmware)); err != nil {
		fmt.Fprintln(os.Stderr, "Preflight failed:", err)
		os.Exit(1)
	}
	if target == "dsp" && (*fDry || *fPreflight) && strings.TrimSpace(*fInstalledVer) == "" {
		fmt.Println("Note: before a live --dsp write, verify Menu 18-02 [DSP VERSION] (or run --check-versions in normal mode) and pass --installed-version VV-RR. Never flash V02-05 onto factory DSP newer than V02-05 (such as V02-08).")
	}
	if *fPreflight {
		fmt.Println("Preflight OK. No radio contacted.")
		return
	}
	if target == "dsp" {
		err = writeDSP(portName, firmwarePath, firmware, *fDry)
	} else {
		report := newReport(target, firmware, *fDry, *fReadback, expected != "")
		err = report.run(*reportPath, func() error { return report.writeFirmware(portName, firmware) })
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "\nERROR: %v\n", err)
		os.Exit(1)
	}
}

func listPorts() {
	ports, err := serial.GetPortsList()
	if err != nil {
		fail(err.Error())
	}
	if len(ports) == 0 {
		fmt.Println("No serial ports found.")
		return
	}
	fmt.Println("Available serial ports:")
	for _, p := range ports {
		fmt.Println("  " + p)
	}
}

func fail(msg string) {
	fmt.Fprintln(os.Stderr, "error: "+msg)
	fmt.Fprintln(os.Stderr, "")
	usage()
	os.Exit(2)
}

func usage() {
	fmt.Fprint(os.Stderr, `ft891flash - write FT-891 MAIN, panel or DSP firmware over serial

Usage:
  ft891flash --main --readback PORT firmware.bin
  ft891flash --panel --readback PORT firmware.bin
  ft891flash --dsp --installed-version 02-05 PORT firmware.dat
  ft891flash --check-versions [--cat-baud BAUD] PORT (normal-mode CAT version check)
  ft891flash --main --dry-run PORT [firmware.bin]    (handshake; check file if supplied)
  ft891flash --main --preflight firmware.bin         (offline; no port)
  ft891flash --list                                  (list serial ports)

PORT is /dev/ttyUSB0 (Linux), /dev/tty.usbserial-XXXX (macOS) or COMx (Windows).
Decode an .SFL to .bin first, or apply a patch, with ft891patch. MAIN/PANEL
firmware must be exactly 384 KB; DSP firmware is the raw .dat.

Live --dsp writes require --installed-version VV-RR from Menu 18-02 [DSP VERSION]
(or --check-versions in normal mode). Late-production FT-891 radios can ship with
factory DSP newer than V02-05 (such as V02-08); downgrading DSP to V02-05 locks
the radio until Yaesu Technical Support supplies a matching newer DSP image.
Passing --installed-version on --main or --panel also blocks board downgrades.
Use --image-version VV-RR only when flashing a newer DSP .dat from Yaesu Support.

Optional --report NEWFILE saves local JSON diagnostics for MAIN/PANEL attempts.
Optional --expect-sha256 BOARD:SHA256 pins the final image (main, panel or dsp).
--readback compares all 384 KiB after writing (required for MAIN and PANEL).
Not a backup: entering programming state erases flash. No standalone reads.
Flags must come before the PORT/firmware arguments.
`)
}
