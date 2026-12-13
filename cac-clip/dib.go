package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"image"
	"image/png"
	"math/bits"
)

const (
	dibCompressionRGB       = 0
	dibCompressionBitfields = 3
)

// DecodeDIBToPNG converts Windows CF_DIB / CF_DIBV5 clipboard bytes (24-bit BGR
// or 32-bit BGRA / BI_BITFIELDS, top-down or bottom-up) into canonical PNG bytes.
func DecodeDIBToPNG(dib []byte) ([]byte, error) {
	return DecodeDIBToPNGWithLimit(dib, MaxImageBytes)
}

// DecodeDIBToPNGWithLimit converts DIB bytes into canonical PNG bytes while
// bounding the encoded output buffer to effectiveMaxPNGBytes(maxBytes).
func DecodeDIBToPNGWithLimit(dib []byte, maxBytes int) ([]byte, error) {
	if len(dib) < 40 {
		return nil, fmt.Errorf("%w: dib header too short (%d bytes)", ErrNoImage, len(dib))
	}

	biSize := binary.LittleEndian.Uint32(dib[0:4])
	if biSize < 40 || uint64(biSize) > uint64(len(dib)) {
		return nil, fmt.Errorf("%w: invalid dib header size %d", ErrNoImage, biSize)
	}

	width := int32(binary.LittleEndian.Uint32(dib[4:8]))
	heightRaw := int32(binary.LittleEndian.Uint32(dib[8:12]))
	planes := binary.LittleEndian.Uint16(dib[12:14])
	bitCount := binary.LittleEndian.Uint16(dib[14:16])
	compression := binary.LittleEndian.Uint32(dib[16:20])
	clrUsed := binary.LittleEndian.Uint32(dib[32:36])

	if planes == 0 || width <= 0 || heightRaw == 0 {
		return nil, fmt.Errorf("%w: invalid dib geometry %dx%d", ErrNoImage, width, heightRaw)
	}
	topDown := heightRaw < 0
	absHeight := int64(heightRaw)
	if topDown {
		absHeight = -absHeight
	}
	if int64(width) > MaxImageDim || absHeight > MaxImageDim || int64(width)*absHeight > MaxImagePixels {
		return nil, fmt.Errorf("%w: dib dimensions too large (%dx%d)", ErrImageDimensions, width, absHeight)
	}
	w, h := int(width), int(absHeight)

	if bitCount != 24 && bitCount != 32 {
		return nil, fmt.Errorf("%w: unsupported dib bit depth %d", ErrNoImage, bitCount)
	}
	if compression != dibCompressionRGB && compression != dibCompressionBitfields {
		return nil, fmt.Errorf("%w: unsupported dib compression %d", ErrNoImage, compression)
	}
	if bitCount == 24 && compression != dibCompressionRGB {
		return nil, fmt.Errorf("%w: 24-bit dib must use BI_RGB", ErrNoImage)
	}
	if clrUsed > 4096 {
		return nil, fmt.Errorf("%w: invalid color table count %d", ErrNoImage, clrUsed)
	}

	pixelOffset := int(biSize)
	var rMask, gMask, bMask, aMask uint32
	if bitCount == 32 {
		switch compression {
		case dibCompressionRGB:
			rMask = 0x00FF0000
			gMask = 0x0000FF00
			bMask = 0x000000FF
			aMask = 0xFF000000
		case dibCompressionBitfields:
			if biSize == 40 {
				if len(dib) < 52 {
					return nil, fmt.Errorf("%w: truncated BI_BITFIELDS masks", ErrNoImage)
				}
				rMask = binary.LittleEndian.Uint32(dib[40:44])
				gMask = binary.LittleEndian.Uint32(dib[44:48])
				bMask = binary.LittleEndian.Uint32(dib[48:52])
				pixelOffset = 52
			} else if biSize >= 52 {
				rMask = binary.LittleEndian.Uint32(dib[40:44])
				gMask = binary.LittleEndian.Uint32(dib[44:48])
				bMask = binary.LittleEndian.Uint32(dib[48:52])
				if biSize >= 56 {
					aMask = binary.LittleEndian.Uint32(dib[52:56])
				}
			} else {
				return nil, fmt.Errorf("%w: unexpected header size %d for BI_BITFIELDS", ErrNoImage, biSize)
			}
		}
	}
	pixelOffset += int(clrUsed) * 4

	stride := ((w*int(bitCount) + 31) / 32) * 4
	needed := pixelOffset + stride*h
	if pixelOffset < 40 || stride <= 0 || needed > len(dib) {
		return nil, fmt.Errorf("%w: truncated dib pixel buffer (need %d, got %d)", ErrNoImage, needed, len(dib))
	}

	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	anyNonZeroAlpha := false

	for y := 0; y < h; y++ {
		srcY := h - 1 - y
		if topDown {
			srcY = y
		}
		rowStart := pixelOffset + srcY*stride
		dstStart := y * img.Stride

		if bitCount == 24 {
			for x := 0; x < w; x++ {
				sp := rowStart + x*3
				dp := dstStart + x*4
				img.Pix[dp+0] = dib[sp+2] // R
				img.Pix[dp+1] = dib[sp+1] // G
				img.Pix[dp+2] = dib[sp+0] // B
				img.Pix[dp+3] = 0xFF      // A
			}
			continue
		}

		for x := 0; x < w; x++ {
			sp := rowStart + x*4
			dp := dstStart + x*4
			v := binary.LittleEndian.Uint32(dib[sp : sp+4])
			r := extractMaskByte(v, rMask)
			g := extractMaskByte(v, gMask)
			b := extractMaskByte(v, bMask)
			a := byte(0xFF)
			if aMask != 0 {
				a = extractMaskByte(v, aMask)
				if a != 0 {
					anyNonZeroAlpha = true
				}
			}
			img.Pix[dp+0] = r
			img.Pix[dp+1] = g
			img.Pix[dp+2] = b
			img.Pix[dp+3] = a
		}
	}

	// Windows GDI screenshots written as 32-bit CF_DIB frequently leave all
	// alpha bytes set to 0x00 even when opaque; normalize to 0xFF in that case.
	if bitCount == 32 && aMask != 0 && !anyNonZeroAlpha {
		for y := 0; y < h; y++ {
			dstStart := y * img.Stride
			for x := 0; x < w; x++ {
				img.Pix[dstStart+x*4+3] = 0xFF
			}
		}
	}

	effLimit := effectiveMaxPNGBytes(maxBytes)
	encBuf := newLimitedBuffer(effLimit, nil)
	if err := png.Encode(encBuf, img); err != nil {
		if encBuf.Overflowed() || errors.Is(err, ErrOutputOverflow) {
			return nil, fmt.Errorf("%w (> %d bytes)", ErrImageTooLarge, effLimit)
		}
		return nil, errors.Join(ErrNoImage, err)
	}
	return encBuf.Bytes(), nil
}

func extractMaskByte(val, mask uint32) byte {
	if mask == 0 {
		return 0
	}
	shift := bits.TrailingZeros32(mask)
	raw := (val & mask) >> shift
	maxVal := mask >> shift
	if maxVal == 0 {
		return 0
	}
	if maxVal == 0xFF {
		return byte(raw)
	}
	return byte((uint64(raw)*255 + uint64(maxVal)/2) / uint64(maxVal))
}
