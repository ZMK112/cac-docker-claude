package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	_ "image/gif"
	_ "image/jpeg"
	"image/png"

	_ "golang.org/x/image/bmp"
	_ "golang.org/x/image/tiff"
	_ "golang.org/x/image/webp"
)

const MaxImageBytes = 25 * 1024 * 1024

var (
	ErrNoImage       = errors.New("clipboard does not contain an image")
	ErrImageTooLarge = errors.New("image exceeds maximum allowed size")
	pngSignature     = []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}
)

// NormalizeToPNG validates an image payload and returns canonical PNG bytes.
// For raw PNG inputs (such as Windows HGLOBAL buffers padded with trailing zeros),
// it slices at the exact end of the IEND chunk without re-encoding.
func NormalizeToPNG(raw []byte) ([]byte, error) {
	return NormalizeToPNGWithLimit(raw, MaxImageBytes)
}

// NormalizeToPNGWithLimit behaves like NormalizeToPNG while enforcing maxBytes when > 0.
func NormalizeToPNGWithLimit(raw []byte, maxBytes int) ([]byte, error) {
	if len(raw) == 0 {
		return nil, ErrNoImage
	}

	if bytes.HasPrefix(raw, pngSignature) {
		trimmed, err := trimPNGToIEND(raw)
		if err != nil {
			return nil, fmt.Errorf("%w: invalid png: %v", ErrNoImage, err)
		}
		if maxBytes > 0 && len(trimmed) > maxBytes {
			return nil, fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, len(trimmed), maxBytes)
		}
		cfg, err := png.DecodeConfig(bytes.NewReader(trimmed))
		if err != nil || cfg.Width <= 0 || cfg.Height <= 0 {
			return nil, fmt.Errorf("%w: invalid png header", ErrNoImage)
		}
		out := make([]byte, len(trimmed))
		copy(out, trimmed)
		return out, nil
	}

	img, _, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrNoImage, err)
	}
	b := img.Bounds()
	if b.Dx() <= 0 || b.Dy() <= 0 {
		return nil, ErrNoImage
	}

	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		return nil, fmt.Errorf("encode png: %w", err)
	}
	out := buf.Bytes()
	if maxBytes > 0 && len(out) > maxBytes {
		return nil, fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, len(out), maxBytes)
	}
	return out, nil
}

func trimPNGToIEND(raw []byte) ([]byte, error) {
	if len(raw) < len(pngSignature)+12 || !bytes.HasPrefix(raw, pngSignature) {
		return nil, errors.New("missing PNG signature")
	}
	off := len(pngSignature)
	for off+12 <= len(raw) {
		chunkLen := binary.BigEndian.Uint32(raw[off : off+4])
		if uint64(chunkLen) > uint64(len(raw)-off-12) {
			return nil, errors.New("truncated PNG chunk")
		}
		chunkType := string(raw[off+4 : off+8])
		end := off + 12 + int(chunkLen)
		if chunkType == "IEND" {
			return raw[:end], nil
		}
		off = end
	}
	return nil, errors.New("missing PNG IEND chunk")
}
