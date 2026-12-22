package main

import (
	"bufio"
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"sync"
)

const (
	// MaxRemoteOutputBytes caps stdout/stderr buffered from remote SSH or docker exec commands (M3).
	MaxRemoteOutputBytes = 64 * 1024
	// MaxHardRawInputBytes is the non-disableable ceiling for raw uncompressed clipboard/file/stdin reads (M2).
	MaxHardRawInputBytes = 128 * 1024 * 1024
	// MaxIPCLineBytes caps single-line IPC command headers and replies on the local Unix socket (M1).
	MaxIPCLineBytes = 4096
	// MaxConcurrentIPCConns caps concurrent Unix socket connections handled simultaneously (M1).
	MaxConcurrentIPCConns = 8
)

var (
	ErrOutputOverflow = errors.New("command output exceeded safety limit")
	ErrIPCLineTooLong = errors.New("IPC line exceeded maximum length")
)

func effectiveMaxPNGBytes(maxBytes int) int {
	if maxBytes <= 0 || maxBytes > MaxHardRawInputBytes {
		return MaxImageBytes
	}
	return maxBytes
}

func rawInputCapBytes(maxBytes int) int64 {
	eff := int64(effectiveMaxPNGBytes(maxBytes))
	rawCap := eff*4 + 64*1024
	if rawCap <= 0 || rawCap > MaxHardRawInputBytes {
		rawCap = MaxHardRawInputBytes
	}
	return rawCap
}

// limitedBuffer is a thread-safe bounded io.Writer that aborts once limit bytes are exceeded.
type limitedBuffer struct {
	mu         sync.Mutex
	buf        bytes.Buffer
	limit      int
	overflowed bool
	onOverflow func()
}

func newLimitedBuffer(limit int, onOverflow func()) *limitedBuffer {
	if limit <= 0 {
		limit = MaxRemoteOutputBytes
	}
	return &limitedBuffer{
		limit:      limit,
		onOverflow: onOverflow,
	}
}

func (b *limitedBuffer) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	b.mu.Lock()
	if b.overflowed {
		b.mu.Unlock()
		return 0, ErrOutputOverflow
	}
	rem := b.limit - b.buf.Len()
	if len(p) <= rem {
		n, err := b.buf.Write(p)
		b.mu.Unlock()
		return n, err
	}
	if rem > 0 {
		_, _ = b.buf.Write(p[:rem])
	}
	b.overflowed = true
	cb := b.onOverflow
	b.onOverflow = nil
	b.mu.Unlock()

	if cb != nil {
		cb()
	}
	return rem, ErrOutputOverflow
}

func (b *limitedBuffer) Overflowed() bool {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.overflowed
}

func (b *limitedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func (b *limitedBuffer) Bytes() []byte {
	b.mu.Lock()
	defer b.mu.Unlock()
	out := make([]byte, b.buf.Len())
	copy(out, b.buf.Bytes())
	return out
}

// TakeBytes returns the accumulated bytes without copying and detaches the internal buffer.
// Callers must ensure no further writes can occur on b after calling TakeBytes.
func (b *limitedBuffer) TakeBytes() []byte {
	b.mu.Lock()
	defer b.mu.Unlock()
	out := b.buf.Bytes()
	b.buf = bytes.Buffer{}
	return out
}

func readAllBoundedWithHint(r io.Reader, maxBytes int64, sizeHint int64) ([]byte, error) {
	if maxBytes <= 0 || maxBytes > MaxHardRawInputBytes {
		maxBytes = MaxHardRawInputBytes
	}
	if sizeHint > 0 && sizeHint <= maxBytes {
		// Exact-size allocation path for known regular files avoids bytes.Buffer.ReadFrom's
		// extra ~2x reallocation when probing for EOF on a nearly-full buffer.
		data := make([]byte, sizeHint)
		n, err := io.ReadFull(r, data)
		if err == io.EOF || err == io.ErrUnexpectedEOF {
			return data[:n], nil
		}
		if err != nil {
			return nil, err
		}
		// Probe 1 extra byte to detect whether the file grew while reading.
		var extra [1]byte
		en, eerr := r.Read(extra[:])
		if en == 0 && eerr == io.EOF {
			return data, nil
		}
		if eerr != nil && eerr != io.EOF {
			return nil, eerr
		}
		if en > 0 {
			if sizeHint+1 > maxBytes {
				return nil, fmt.Errorf("%w (exceeds %d bytes)", ErrImageTooLarge, maxBytes)
			}
			var tail bytes.Buffer
			tail.Write(data)
			tail.Write(extra[:en])
			rem := maxBytes - int64(tail.Len())
			copied, cerr := io.Copy(&tail, io.LimitReader(r, rem+1))
			if cerr != nil {
				return nil, cerr
			}
			if copied > rem {
				return nil, fmt.Errorf("%w (exceeds %d bytes)", ErrImageTooLarge, maxBytes)
			}
			return tail.Bytes(), nil
		}
		return data, nil
	}
	var buf bytes.Buffer
	n, err := io.Copy(&buf, io.LimitReader(r, maxBytes+1))
	if err != nil {
		return nil, err
	}
	if n > maxBytes {
		return nil, fmt.Errorf("%w (exceeds %d bytes)", ErrImageTooLarge, maxBytes)
	}
	return buf.Bytes(), nil
}

func readAllBounded(r io.Reader, maxBytes int64) ([]byte, error) {
	return readAllBoundedWithHint(r, maxBytes, 0)
}

func readFileBounded(path string, maxBytes int64) ([]byte, error) {
	if maxBytes <= 0 || maxBytes > MaxHardRawInputBytes {
		maxBytes = MaxHardRawInputBytes
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	var sizeHint int64
	if info, serr := f.Stat(); serr == nil && info.Mode().IsRegular() {
		if info.Size() > maxBytes {
			return nil, fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, info.Size(), maxBytes)
		}
		sizeHint = info.Size()
	}
	return readAllBoundedWithHint(f, maxBytes, sizeHint)
}

func readBoundedLine(r *bufio.Reader, maxLen int) (string, error) {
	if maxLen <= 0 {
		maxLen = MaxIPCLineBytes
	}
	var line []byte
	for {
		b, err := r.ReadByte()
		if err != nil {
			if errors.Is(err, io.EOF) && len(line) > 0 {
				return string(line), nil
			}
			return "", err
		}
		if len(line)+1 > maxLen {
			return "", ErrIPCLineTooLong
		}
		line = append(line, b)
		if b == '\n' {
			return string(line), nil
		}
	}
}
