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

const (
	MaxImageBytes  = 25 * 1024 * 1024
	MaxImageDim    = 16384
	MaxImagePixels = 64 * 1024 * 1024
)

var (
	ErrNoImage         = errors.New("clipboard does not contain an image")
	ErrImageTooLarge   = errors.New("image exceeds maximum allowed size")
	ErrImageDimensions = errors.New("image dimensions exceed safety limits")
	pngSignature       = []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'}
)

func validateImageDimensions(w, h int) error {
	if w <= 0 || h <= 0 {
		return fmt.Errorf("%w: invalid image geometry %dx%d", ErrNoImage, w, h)
	}
	if w > MaxImageDim || h > MaxImageDim || int64(w)*int64(h) > MaxImagePixels {
		return fmt.Errorf("%w (%dx%d)", ErrImageDimensions, w, h)
	}
	return nil
}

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

	effLimit := effectiveMaxPNGBytes(maxBytes)

	if bytes.HasPrefix(raw, pngSignature) {
		trimmed, err := trimPNGToIEND(raw)
		if err != nil {
			return nil, fmt.Errorf("%w: invalid png: %v", ErrNoImage, err)
		}
		if len(trimmed) > effLimit {
			return nil, fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, len(trimmed), effLimit)
		}
		cfg, err := png.DecodeConfig(bytes.NewReader(trimmed))
		if err != nil {
			return nil, fmt.Errorf("%w: invalid png header", ErrNoImage)
		}
		if err := validateImageDimensions(cfg.Width, cfg.Height); err != nil {
			return nil, err
		}
		out := make([]byte, len(trimmed))
		copy(out, trimmed)
		return out, nil
	}

	// Enforce dimension bounds via DecodeConfig BEFORE full pixel allocation in image.Decode.
	cfg, _, err := image.DecodeConfig(bytes.NewReader(raw))
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrNoImage, err)
	}
	if err := validateImageDimensions(cfg.Width, cfg.Height); err != nil {
		return nil, err
	}

	img, _, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrNoImage, err)
	}
	b := img.Bounds()
	if err := validateImageDimensions(b.Dx(), b.Dy()); err != nil {
		return nil, err
	}

	encBuf := newLimitedBuffer(effLimit, nil)
	if err := png.Encode(encBuf, img); err != nil {
		if encBuf.Overflowed() || errors.Is(err, ErrOutputOverflow) {
			return nil, fmt.Errorf("%w (> %d bytes)", ErrImageTooLarge, effLimit)
		}
		return nil, fmt.Errorf("encode png: %w", err)
	}
	out := encBuf.Bytes()
	if len(out) > effLimit {
		return nil, fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, len(out), effLimit)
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
			if chunkLen != 0 {
				return nil, errors.New("invalid non-empty PNG IEND chunk")
			}
			crc := binary.BigEndian.Uint32(raw[off+8 : off+12])
			if crc != 0xAE426082 {
				return nil, errors.New("invalid PNG IEND CRC")
			}
			return raw[:end], nil
		}
		off = end
	}
	return nil, errors.New("missing PNG IEND chunk")
}
