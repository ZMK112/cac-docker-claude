package main

import (
	"bytes"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"math"
	"slices"
	"strconv"
	"strings"
	"sync"

	"golang.org/x/image/draw"
)

const (
	// DefaultCompressThresholdBytes (1 MiB) triggers adaptive client-side PNG compression
	// when a normalized clipboard/file/stdin PNG exceeds this size. Set 0 to disable.
	DefaultCompressThresholdBytes = 1024 * 1024
	DefaultCompressThresholdSpec  = "1MB"
)

// ParseByteSize parses a human-readable byte threshold such as "1MB", "1.5m", "512KB", "1048576", or "0"/"off".
func ParseByteSize(spec string) (int, error) {
	s := strings.TrimSpace(spec)
	if s == "" {
		return DefaultCompressThresholdBytes, nil
	}
	lower := strings.ToLower(s)
	switch lower {
	case "0", "off", "none", "false", "disabled":
		return 0, nil
	}

	numEnd := 0
	for numEnd < len(lower) {
		ch := lower[numEnd]
		if (ch >= '0' && ch <= '9') || ch == '.' {
			numEnd++
			continue
		}
		break
	}
	if numEnd == 0 {
		return 0, fmt.Errorf("invalid byte size %q", spec)
	}
	numStr := lower[:numEnd]
	unit := strings.TrimSpace(lower[numEnd:])

	var mult float64
	switch unit {
	case "", "b":
		mult = 1
	case "k", "kb", "kib":
		mult = 1024
	case "m", "mb", "mib":
		mult = 1024 * 1024
	default:
		return 0, fmt.Errorf("unsupported size unit in %q (use B, KB, or MB, or 0 to disable)", spec)
	}

	val, err := strconv.ParseFloat(numStr, 64)
	if err != nil || math.IsNaN(val) || math.IsInf(val, 0) || val < 0 {
		return 0, fmt.Errorf("invalid byte size %q", spec)
	}
	bytesFloat := math.Round(val * mult)
	if bytesFloat > float64(MaxHardRawInputBytes) {
		return 0, fmt.Errorf("byte size %q exceeds hard limit (%d bytes)", spec, MaxHardRawInputBytes)
	}
	return int(bytesFloat), nil
}

// CompressPNGIfNeeded keeps PNG payloads <= thresholdBytes untouched, and progressively
// compresses larger PNG payloads while keeping canonical image/png output for X11 CLIPBOARD consumers.
// If thresholdBytes <= 0, compression is disabled and pngBytes is returned unchanged.
// It never returns an output larger than pngBytes.
func CompressPNGIfNeeded(pngBytes []byte, thresholdBytes int, maxBytes int) ([]byte, bool, error) {
	effLimit := effectiveMaxPNGBytes(maxBytes)
	if thresholdBytes <= 0 {
		if len(pngBytes) > effLimit {
			return nil, false, fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, len(pngBytes), effLimit)
		}
		return pngBytes, false, nil
	}
	targetThreshold := thresholdBytes
	if targetThreshold > effLimit {
		targetThreshold = effLimit
	}
	if len(pngBytes) <= targetThreshold {
		return pngBytes, false, nil
	}

	cfg, err := png.DecodeConfig(bytes.NewReader(pngBytes))
	if err != nil {
		return nil, false, fmt.Errorf("%w: invalid png header", ErrNoImage)
	}
	if err := validateImageDimensions(cfg.Width, cfg.Height); err != nil {
		return nil, false, err
	}

	srcImg, err := png.Decode(bytes.NewReader(pngBytes))
	if err != nil {
		return nil, false, fmt.Errorf("%w: %v", ErrNoImage, err)
	}
	bounds := srcImg.Bounds()
	if err := validateImageDimensions(bounds.Dx(), bounds.Dy()); err != nil {
		return nil, false, err
	}

	best := pngBytes
	hasAlpha := imageHasTransparency(srcImg)

	type stage struct {
		maxLongEdge int
		bitMask     uint8 // 0xff = full 8-bit, 0xf8 = 5-bit/ch, 0 = 256-color indexed PNG8
		level       png.CompressionLevel
	}

	stages := []stage{
		{maxLongEdge: 2048, bitMask: 0xff, level: png.DefaultCompression},
		{maxLongEdge: 1600, bitMask: 0xf8, level: png.DefaultCompression},
		{maxLongEdge: 1600, bitMask: 0x00, level: png.DefaultCompression},
		{maxLongEdge: 1280, bitMask: 0x00, level: png.DefaultCompression},
	}
	if targetThreshold < 400*1024 {
		stages = append(stages, stage{maxLongEdge: 960, bitMask: 0x00, level: png.DefaultCompression})
	}

	var (
		cachedEdge        int
		cachedImg         *image.NRGBA
		cachedPalettedW   int
		cachedPalettedH   int
		cachedPalettedImg *image.Paletted
		skip24BitSub      bool
	)
	type stageKey struct {
		w, h    int
		bitMask uint8
	}
	triedStages := make(map[stageKey]bool, len(stages))

	getScaled := func(maxEdge int) *image.NRGBA {
		w, h := bounds.Dx(), bounds.Dy()
		tw, th := scaledDimensions(w, h, maxEdge)
		if cachedImg != nil && cachedEdge == maxEdge {
			return cachedImg
		}
		if cachedImg != nil && cachedImg.Bounds().Dx() == tw && cachedImg.Bounds().Dy() == th {
			cachedEdge = maxEdge
			return cachedImg
		}
		// Downscale progressively from cachedImg when cachedImg is already larger than target.
		scaleSrc := srcImg
		if cachedImg != nil && cachedImg.Bounds().Dx() >= tw && cachedImg.Bounds().Dy() >= th {
			scaleSrc = cachedImg
		}
		cachedImg = resizeToNRGBA(scaleSrc, tw, th)
		cachedEdge = maxEdge
		return cachedImg
	}

	for i, st := range stages {
		if skip24BitSub && st.bitMask != 0x00 {
			continue
		}
		base := getScaled(st.maxLongEdge)
		bw, bh := base.Bounds().Dx(), base.Bounds().Dy()
		isLastStage := i == len(stages)-1
		sk := stageKey{w: bw, h: bh, bitMask: st.bitMask}
		if triedStages[sk] && !isLastStage {
			continue
		}
		triedStages[sk] = true

		var candidateImg image.Image
		switch st.bitMask {
		case 0xff:
			if !hasAlpha {
				candidateImg = nrgbaAsOpaqueRGBAInPlace(base)
			} else {
				candidateImg = base
			}
		case 0x00:
			if cachedPalettedImg != nil && cachedPalettedW == bw && cachedPalettedH == bh {
				candidateImg = cachedPalettedImg
			} else {
				cachedPalettedImg = quantizeNRGBAToPaletted(base, hasAlpha)
				cachedPalettedW, cachedPalettedH = bw, bh
				candidateImg = cachedPalettedImg
			}
		default:
			candidateImg = maskNRGBABits(base, st.bitMask, hasAlpha)
		}

		// Bound candidate encoding tightly by the best result found so far so we never spend
		// CPU/memory encoding bytes that cannot beat `best`.
		// On Stage 0 keep enough ceiling for the `> targetThreshold*2` skip-to-PNG8 heuristic.
		// On subsequent stages keep at least 1.5*targetThreshold so BestSpeed does not prematurely
		// reject candidates that DefaultCompression can still bring under targetThreshold.
		candLimit := effLimit
		if len(best) > 1 && len(best)-1 < candLimit {
			candLimit = len(best) - 1
		}
		probeLimit := candLimit
		if i == 0 {
			heurFloor := targetThreshold*2 + 1
			if heurFloor > probeLimit && heurFloor <= effLimit {
				probeLimit = heurFloor
			}
		} else {
			tryDefFloor := (targetThreshold * 3) / 2
			if tryDefFloor > probeLimit && tryDefFloor <= effLimit {
				probeLimit = tryDefFloor
			}
		}

		// Probe with fast zlib (BestSpeed) first: it is ~4x faster than DefaultCompression.
		encoded, encErr := encodePNGBounded(candidateImg, png.BestSpeed, probeLimit)
		isLimitOverflow := encErr != nil && (errors.Is(encErr, ErrOutputOverflow) || errors.Is(encErr, ErrImageTooLarge))
		if encErr == nil {
			if len(encoded) < len(best) {
				best = encoded
			}
			if len(best) <= targetThreshold {
				return best, len(best) < len(pngBytes), nil
			}
			if i == 0 && len(encoded) > targetThreshold*2 {
				skip24BitSub = true
				continue
			}
		} else if i == 0 && isLimitOverflow && probeLimit >= targetThreshold*2+1 {
			skip24BitSub = true
			continue
		}

		if (encErr != nil && !isLimitOverflow) || (encErr == nil && len(encoded) <= (targetThreshold*3)/2) || isLastStage {
			defLimit := effLimit
			if len(best) > 1 && len(best)-1 < defLimit {
				defLimit = len(best) - 1
			}
			defEncoded, defErr := encodePNGBounded(candidateImg, st.level, defLimit)
			if defErr == nil {
				if len(defEncoded) < len(best) {
					best = defEncoded
				}
				if len(best) <= targetThreshold {
					return best, len(best) < len(pngBytes), nil
				}
				if i == 0 && len(defEncoded) > targetThreshold*2 {
					skip24BitSub = true
				}
			}
		}
	}

	if len(best) > effLimit {
		return nil, false, fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, len(best), effLimit)
	}
	return best, len(best) < len(pngBytes), nil
}

type pngEncoderBufferPool struct {
	pool sync.Pool
}

func (p *pngEncoderBufferPool) Get() *png.EncoderBuffer {
	if v := p.pool.Get(); v != nil {
		return v.(*png.EncoderBuffer)
	}
	return nil
}

func (p *pngEncoderBufferPool) Put(b *png.EncoderBuffer) {
	if b != nil {
		p.pool.Put(b)
	}
}

var sharedPNGEncoderPool pngEncoderBufferPool

// boundedBytesWriter is a single-goroutine bounded io.Writer for PNG encoding
// that returns its backing slice directly without a mutex or duplicate copy.
type boundedBytesWriter struct {
	buf        []byte
	limit      int
	overflowed bool
}

func (w *boundedBytesWriter) Write(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if w.overflowed || len(w.buf)+len(p) > w.limit {
		w.overflowed = true
		return 0, ErrOutputOverflow
	}
	w.buf = append(w.buf, p...)
	return len(p), nil
}

func encodePNGBounded(img image.Image, level png.CompressionLevel, maxBytes int) ([]byte, error) {
	if maxBytes <= 0 {
		maxBytes = MaxImageBytes
	}
	initCap := 64 * 1024
	if b := img.Bounds(); b.Dx() > 0 && b.Dy() > 0 {
		est := b.Dx() * b.Dy() / 2
		if est > initCap {
			initCap = est
		}
	}
	if initCap > maxBytes {
		initCap = maxBytes
	}
	if initCap > 4*1024*1024 {
		initCap = 4 * 1024 * 1024
	}
	encBuf := &boundedBytesWriter{
		buf:   make([]byte, 0, initCap),
		limit: maxBytes,
	}
	enc := png.Encoder{
		CompressionLevel: level,
		BufferPool:       &sharedPNGEncoderPool,
	}
	if err := enc.Encode(encBuf, img); err != nil {
		if encBuf.overflowed || errors.Is(err, ErrOutputOverflow) {
			return nil, fmt.Errorf("%w (> %d bytes)", ErrImageTooLarge, maxBytes)
		}
		return nil, err
	}
	out := encBuf.buf
	if len(out) > maxBytes {
		return nil, fmt.Errorf("%w (%d > %d bytes)", ErrImageTooLarge, len(out), maxBytes)
	}
	return out, nil
}

func scaledDimensions(w, h, maxLongEdge int) (int, int) {
	if maxLongEdge <= 0 || (w <= maxLongEdge && h <= maxLongEdge) {
		return w, h
	}
	if w >= h {
		nh := int(math.Round(float64(h) * float64(maxLongEdge) / float64(w)))
		if nh < 1 {
			nh = 1
		}
		return maxLongEdge, nh
	}
	nw := int(math.Round(float64(w) * float64(maxLongEdge) / float64(h)))
	if nw < 1 {
		nw = 1
	}
	return nw, maxLongEdge
}

func resizeToNRGBA(src image.Image, tw, th int) *image.NRGBA {
	sb := src.Bounds()
	dst := image.NewNRGBA(image.Rect(0, 0, tw, th))
	if sb.Dx() == tw && sb.Dy() == th {
		draw.Copy(dst, image.Point{}, src, sb, draw.Src, nil)
		return dst
	}
	draw.BiLinear.Scale(dst, dst.Bounds(), src, sb, draw.Src, nil)
	return dst
}

func imageHasTransparency(img image.Image) bool {
	if op, ok := img.(interface{ Opaque() bool }); ok {
		return !op.Opaque()
	}
	b := img.Bounds()
	for y := b.Min.Y; y < b.Max.Y; y++ {
		for x := b.Min.X; x < b.Max.X; x++ {
			_, _, _, a := img.At(x, y).RGBA()
			if a != 0xffff {
				return true
			}
		}
	}
	return false
}

// nrgbaAsOpaqueRGBAInPlace forces A=255 in-place and aliases src.Pix as an
// *image.RGBA so Go's image/png writer emits 24-bit RGB (cbTC8) without
// allocating a second multi-megapixel pixel buffer.
func nrgbaAsOpaqueRGBAInPlace(src *image.NRGBA) *image.RGBA {
	b := src.Bounds()
	w, h := b.Dx(), b.Dy()
	for y := 0; y < h; y++ {
		row := src.Pix[y*src.Stride : y*src.Stride+w*4]
		for i := 3; i < len(row); i += 4 {
			row[i] = 0xff
		}
	}
	return &image.RGBA{
		Pix:    src.Pix,
		Stride: src.Stride,
		Rect:   src.Rect,
	}
}

func maskNRGBABits(src *image.NRGBA, mask uint8, preserveAlpha bool) image.Image {
	b := src.Bounds()
	w, h := b.Dx(), b.Dy()
	half := (^mask >> 1) & 0x7f
	clampMask := func(v uint8) uint8 {
		m := v & mask
		if int(m)+int(half) <= 255 {
			return m + half
		}
		return m
	}

	if !preserveAlpha {
		dst := image.NewRGBA(image.Rect(0, 0, w, h))
		for y := 0; y < h; y++ {
			sRow := src.Pix[y*src.Stride : y*src.Stride+w*4]
			dRow := dst.Pix[y*dst.Stride : y*dst.Stride+w*4]
			for i := 0; i < w*4; i += 4 {
				dRow[i+0] = clampMask(sRow[i+0])
				dRow[i+1] = clampMask(sRow[i+1])
				dRow[i+2] = clampMask(sRow[i+2])
				dRow[i+3] = 0xff
			}
		}
		return dst
	}

	dst := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		sRow := src.Pix[y*src.Stride : y*src.Stride+w*4]
		dRow := dst.Pix[y*dst.Stride : y*dst.Stride+w*4]
		for i := 0; i < w*4; i += 4 {
			dRow[i+0] = clampMask(sRow[i+0])
			dRow[i+1] = clampMask(sRow[i+1])
			dRow[i+2] = clampMask(sRow[i+2])
			if sRow[i+3] == 255 {
				dRow[i+3] = 255
			} else {
				dRow[i+3] = sRow[i+3] & mask
			}
		}
	}
	return dst
}

type histEntry struct {
	r5, g5, b5 uint8
	count      uint32
}

type colorBox struct {
	entries     []histEntry
	rMin, rMax  uint8
	gMin, gMax  uint8
	bMin, bMax  uint8
	totalPixels uint64
	cachedScore uint64
}

func newColorBox(entries []histEntry) colorBox {
	box := colorBox{
		entries: entries,
		rMin:    31, gMin: 31, bMin: 31,
	}
	for _, e := range entries {
		if e.r5 < box.rMin {
			box.rMin = e.r5
		}
		if e.r5 > box.rMax {
			box.rMax = e.r5
		}
		if e.g5 < box.gMin {
			box.gMin = e.g5
		}
		if e.g5 > box.gMax {
			box.gMax = e.g5
		}
		if e.b5 < box.bMin {
			box.bMin = e.b5
		}
		if e.b5 > box.bMax {
			box.bMax = e.b5
		}
		box.totalPixels += uint64(e.count)
	}
	if box.canSplit() {
		dr := uint64(box.rMax - box.rMin)
		dg := uint64(box.gMax - box.gMin)
		db := uint64(box.bMax - box.bMin)
		span := dr
		if dg > span {
			span = dg
		}
		if db > span {
			span = db
		}
		box.cachedScore = span * (1 + uint64(math.Sqrt(float64(box.totalPixels))))
	}
	return box
}

func (b colorBox) canSplit() bool {
	return len(b.entries) > 1 && (b.rMax > b.rMin || b.gMax > b.gMin || b.bMax > b.bMin)
}

func (b colorBox) score() uint64 {
	return b.cachedScore
}

// quantizeNRGBAToPaletted converts an *image.NRGBA into an 8-bit *image.Paletted (PNG8)
// using fast 5-bit RGB histogram median-cut and a 32768-entry O(1) per-pixel lookup table.
func quantizeNRGBAToPaletted(src *image.NRGBA, hasAlpha bool) *image.Paletted {
	const histSize = 32 * 32 * 32
	var hist [histSize]uint32

	b := src.Bounds()
	w, h := b.Dx(), b.Dy()
	hasTransparentPixel := false

	for y := 0; y < h; y++ {
		row := src.Pix[y*src.Stride : y*src.Stride+w*4]
		for i := 0; i < w*4; i += 4 {
			if hasAlpha && row[i+3] < 128 {
				hasTransparentPixel = true
				continue
			}
			idx := (int(row[i+0]>>3) << 10) | (int(row[i+1]>>3) << 5) | int(row[i+2]>>3)
			hist[idx]++
		}
	}

	entries := make([]histEntry, 0, 2048)
	for idx, cnt := range hist {
		if cnt == 0 {
			continue
		}
		entries = append(entries, histEntry{
			r5:    uint8((idx >> 10) & 31),
			g5:    uint8((idx >> 5) & 31),
			b5:    uint8(idx & 31),
			count: cnt,
		})
	}

	maxOpaqueColors := 256
	if hasTransparentPixel {
		maxOpaqueColors = 255
	}

	var palette color.Palette
	if hasTransparentPixel {
		palette = append(palette, color.NRGBA{R: 0, G: 0, B: 0, A: 0})
	}

	if len(entries) == 0 {
		if len(palette) == 0 {
			palette = append(palette, color.RGBA{R: 0, G: 0, B: 0, A: 255})
		}
		return image.NewPaletted(image.Rect(0, 0, w, h), palette)
	}

	boxes := []colorBox{newColorBox(entries)}
	for len(boxes) < maxOpaqueColors {
		bestIdx := -1
		var bestScore uint64
		for i := range boxes {
			if !boxes[i].canSplit() {
				continue
			}
			sc := boxes[i].score()
			if bestIdx == -1 || sc > bestScore {
				bestIdx = i
				bestScore = sc
			}
		}
		if bestIdx == -1 {
			break
		}

		target := boxes[bestIdx]
		dr := target.rMax - target.rMin
		dg := target.gMax - target.gMin
		db := target.bMax - target.bMin

		// Weight green slightly higher for perceptual luma sensitivity when ranges tie.
		switch {
		case dg >= dr && dg >= db:
			slices.SortFunc(target.entries, func(a, b histEntry) int { return int(a.g5) - int(b.g5) })
		case dr >= dg && dr >= db:
			slices.SortFunc(target.entries, func(a, b histEntry) int { return int(a.r5) - int(b.r5) })
		default:
			slices.SortFunc(target.entries, func(a, b histEntry) int { return int(a.b5) - int(b.b5) })
		}

		halfPixels := target.totalPixels / 2
		var acc uint64
		splitAt := 1
		for i := 0; i < len(target.entries)-1; i++ {
			acc += uint64(target.entries[i].count)
			if acc >= halfPixels {
				splitAt = i + 1
				break
			}
		}

		left := newColorBox(target.entries[:splitAt])
		right := newColorBox(target.entries[splitAt:])
		boxes[bestIdx] = left
		boxes = append(boxes, right)
	}

	baseIdx := len(palette)
	var lut [histSize]uint8

	for pIdx, box := range boxes {
		var sr, sg, sb, sw uint64
		palSlot := uint8(baseIdx + pIdx)
		for _, e := range box.entries {
			r8 := uint64((e.r5 << 3) | (e.r5 >> 2))
			g8 := uint64((e.g5 << 3) | (e.g5 >> 2))
			b8 := uint64((e.b5 << 3) | (e.b5 >> 2))
			c := uint64(e.count)
			sr += r8 * c
			sg += g8 * c
			sb += b8 * c
			sw += c
			idx := (int(e.r5) << 10) | (int(e.g5) << 5) | int(e.b5)
			lut[idx] = palSlot
		}
		if sw == 0 {
			sw = 1
		}
		rc := uint8((sr + sw/2) / sw)
		gc := uint8((sg + sw/2) / sw)
		bc := uint8((sb + sw/2) / sw)
		palette = append(palette, color.RGBA{R: rc, G: gc, B: bc, A: 255})
	}

	dst := image.NewPaletted(image.Rect(0, 0, w, h), palette)
	for y := 0; y < h; y++ {
		sRow := src.Pix[y*src.Stride : y*src.Stride+w*4]
		dRow := dst.Pix[y*dst.Stride : y*dst.Stride+w]
		for x := 0; x < w; x++ {
			si := x * 4
			if hasTransparentPixel && sRow[si+3] < 128 {
				dRow[x] = 0
				continue
			}
			idx := (int(sRow[si+0]>>3) << 10) | (int(sRow[si+1]>>3) << 5) | int(sRow[si+2]>>3)
			dRow[x] = lut[idx]
		}
	}
	return dst
}
