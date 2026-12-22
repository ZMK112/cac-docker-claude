//go:build linux

package main

import (
	"bytes"
	"errors"
	"strings"
	"testing"
)

func TestReadX11PropertyLoopMultiChunkAndGuards(t *testing.T) {
	// 1. Multi-chunk property with BytesAfter > 0 is reassembled in order and deleted ONLY once at completion.
	full := bytes.Repeat([]byte("ABCD"), 1024) // 4096 bytes
	full = append(full, 'X', 'Y')              // 4098 bytes (last chunk not 4-byte aligned, allowed when BytesAfter == 0)
	const chunkSize = 1024                     // 4-byte aligned chunks
	deleteCount := 0
	var seenOffsets []uint32

	got, gotType, err := readX11PropertyLoop(
		func(offsetUnits, _ uint32) (x11PropertyChunk, error) {
			seenOffsets = append(seenOffsets, offsetUnits)
			start := int(offsetUnits) * 4
			if start >= len(full) {
				return x11PropertyChunk{Type: 42}, nil
			}
			end := start + chunkSize
			if end > len(full) {
				end = len(full)
			}
			return x11PropertyChunk{
				Type:       42,
				Value:      full[start:end],
				BytesAfter: uint32(len(full) - end),
			}, nil
		},
		func() { deleteCount++ },
		99,
		int64(len(full)+100),
		true,
	)
	if err != nil {
		t.Fatalf("readX11PropertyLoop multi-chunk failed: %v", err)
	}
	if gotType != 42 || !bytes.Equal(got, full) {
		t.Fatalf("reassembled payload mismatch: gotType=%d gotLen=%d wantLen=%d", gotType, len(got), len(full))
	}
	if deleteCount != 1 {
		t.Fatalf("expected deleteProp called exactly once after final chunk, got %d", deleteCount)
	}
	wantOffsets := []uint32{0, 256, 512, 768, 1024}
	if len(seenOffsets) != len(wantOffsets) {
		t.Fatalf("offsets = %v, want %v", seenOffsets, wantOffsets)
	}
	for i := range wantOffsets {
		if seenOffsets[i] != wantOffsets[i] {
			t.Fatalf("offset[%d] = %d, want %d", i, seenOffsets[i], wantOffsets[i])
		}
	}

	// 2. Oversize BytesAfter fails fast on the first chunk without silently truncating.
	calls := 0
	deleteCount = 0
	_, _, err = readX11PropertyLoop(
		func(_, _ uint32) (x11PropertyChunk, error) {
			calls++
			return x11PropertyChunk{
				Type:       42,
				Value:      make([]byte, 16),
				BytesAfter: 1000,
			}, nil
		},
		func() { deleteCount++ },
		99,
		512,
		true,
	)
	if !errors.Is(err, ErrImageTooLarge) || calls != 1 || deleteCount != 1 {
		t.Fatalf("expected fail-fast ErrImageTooLarge on chunk 1 with cleanup, got err=%v calls=%d delete=%d", err, calls, deleteCount)
	}

	// 3. INCR stopType returns immediately without deleting property so INCR handshake can proceed.
	deleteCount = 0
	_, incrType, err := readX11PropertyLoop(
		func(_, _ uint32) (x11PropertyChunk, error) {
			return x11PropertyChunk{Type: 99, Value: []byte{1, 2, 3, 4}}, nil
		},
		func() { deleteCount++ },
		99,
		1024,
		true,
	)
	if err != nil || incrType != 99 || deleteCount != 0 {
		t.Fatalf("expected INCR passthrough without delete, got err=%v type=%d delete=%d", err, incrType, deleteCount)
	}

	// 4. Zero-length chunk with BytesAfter > 0 errors cleanly (no infinite loop).
	_, _, err = readX11PropertyLoop(
		func(_, _ uint32) (x11PropertyChunk, error) {
			return x11PropertyChunk{Type: 42, Value: nil, BytesAfter: 64}, nil
		},
		func() {},
		0,
		1024,
		true,
	)
	if err == nil || !strings.Contains(err.Error(), "stalled") {
		t.Fatalf("expected stall error on empty chunk with BytesAfter>0, got: %v", err)
	}

	// 5. P2 #4: maxRawBytes == 0 (INCR remaining == 0) accepts empty terminating chunk
	// and immediately rejects any non-empty chunk with ErrImageTooLarge.
	emptyGot, _, err := readX11PropertyLoop(
		func(_, _ uint32) (x11PropertyChunk, error) {
			return x11PropertyChunk{Type: 42, Value: nil, BytesAfter: 0}, nil
		},
		func() {},
		0,
		0,
		true,
	)
	if err != nil || len(emptyGot) != 0 {
		t.Fatalf("expected empty terminating property to pass with maxRawBytes=0, got len=%d err=%v", len(emptyGot), err)
	}
	_, _, err = readX11PropertyLoop(
		func(_, _ uint32) (x11PropertyChunk, error) {
			return x11PropertyChunk{Type: 42, Value: []byte{1, 2, 3, 4}, BytesAfter: 0}, nil
		},
		func() {},
		0,
		0,
		true,
	)
	if !errors.Is(err, ErrImageTooLarge) {
		t.Fatalf("expected ErrImageTooLarge when maxRawBytes=0 and non-empty chunk arrives, got %v", err)
	}
}
