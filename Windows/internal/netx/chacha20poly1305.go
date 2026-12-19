package netx

import (
	"crypto/cipher"
	"crypto/subtle"
	"encoding/binary"
	"errors"
	"math/bits"
)

// Pure-Go RFC 8439 ChaCha20-IETF-Poly1305 AEAD implementation so Windows builds
// require zero external module downloads (matching Leapin's zero-dependency rule).

type chacha20Poly1305 struct {
	key [32]byte
}

func newChaCha20Poly1305(key []byte) (cipher.AEAD, error) {
	if len(key) != 32 {
		return nil, errors.New("chacha20poly1305: bad key length")
	}
	var c chacha20Poly1305
	copy(c.key[:], key)
	return &c, nil
}

func (c *chacha20Poly1305) NonceSize() int { return 12 }
func (c *chacha20Poly1305) Overhead() int  { return 16 }

func (c *chacha20Poly1305) Seal(dst, nonce, plaintext, additionalData []byte) []byte {
	if len(nonce) != 12 {
		panic("chacha20poly1305: bad nonce length")
	}
	ret, out := sliceForAppend(dst, len(plaintext)+16)
	ct := out[:len(plaintext)]
	tag := out[len(plaintext):]

	var polyKey [64]byte
	chacha20Block(&polyKey, &c.key, nonce, 0)
	chacha20XOR(ct, plaintext, &c.key, nonce, 1)

	mac := poly1305AEADTag(polyKey[:32], additionalData, ct)
	copy(tag, mac[:])
	return ret
}

func (c *chacha20Poly1305) Open(dst, nonce, ciphertext, additionalData []byte) ([]byte, error) {
	if len(nonce) != 12 {
		return nil, errors.New("chacha20poly1305: bad nonce length")
	}
	if len(ciphertext) < 16 {
		return nil, errors.New("chacha20poly1305: message authentication failed")
	}
	ct := ciphertext[:len(ciphertext)-16]
	tag := ciphertext[len(ciphertext)-16:]

	var polyKey [64]byte
	chacha20Block(&polyKey, &c.key, nonce, 0)
	expected := poly1305AEADTag(polyKey[:32], additionalData, ct)
	if subtle.ConstantTimeCompare(expected[:], tag) != 1 {
		return nil, errors.New("chacha20poly1305: message authentication failed")
	}
	ret, out := sliceForAppend(dst, len(ct))
	chacha20XOR(out, ct, &c.key, nonce, 1)
	return ret, nil
}

func sliceForAppend(in []byte, n int) (head, tail []byte) {
	if total := len(in) + n; cap(in) >= total {
		head = in[:total]
	} else {
		head = make([]byte, total)
		copy(head, in)
	}
	tail = head[len(in):]
	return
}

func quarterRound(s *[16]uint32, a, b, c, d int) {
	s[a] += s[b]
	s[d] = bits.RotateLeft32(s[d]^s[a], 16)
	s[c] += s[d]
	s[b] = bits.RotateLeft32(s[b]^s[c], 12)
	s[a] += s[b]
	s[d] = bits.RotateLeft32(s[d]^s[a], 8)
	s[c] += s[d]
	s[b] = bits.RotateLeft32(s[b]^s[c], 7)
}

func chacha20Block(out *[64]byte, key *[32]byte, nonce []byte, counter uint32) {
	var state [16]uint32
	state[0] = 0x61707865
	state[1] = 0x3320646e
	state[2] = 0x79622d32
	state[3] = 0x6b206574
	for i := 0; i < 8; i++ {
		state[4+i] = binary.LittleEndian.Uint32(key[4*i:])
	}
	state[12] = counter
	state[13] = binary.LittleEndian.Uint32(nonce[0:4])
	state[14] = binary.LittleEndian.Uint32(nonce[4:8])
	state[15] = binary.LittleEndian.Uint32(nonce[8:12])

	working := state
	for i := 0; i < 10; i++ {
		quarterRound(&working, 0, 4, 8, 12)
		quarterRound(&working, 1, 5, 9, 13)
		quarterRound(&working, 2, 6, 10, 14)
		quarterRound(&working, 3, 7, 11, 15)
		quarterRound(&working, 0, 5, 10, 15)
		quarterRound(&working, 1, 6, 11, 12)
		quarterRound(&working, 2, 7, 8, 13)
		quarterRound(&working, 3, 4, 9, 14)
	}
	for i := 0; i < 16; i++ {
		binary.LittleEndian.PutUint32(out[4*i:], working[i]+state[i])
	}
}

func chacha20XOR(dst, src []byte, key *[32]byte, nonce []byte, counter uint32) {
	var block [64]byte
	for len(src) > 0 {
		chacha20Block(&block, key, nonce, counter)
		counter++
		n := len(src)
		if n > 64 {
			n = 64
		}
		for i := 0; i < n; i++ {
			dst[i] = src[i] ^ block[i]
		}
		dst = dst[n:]
		src = src[n:]
	}
}

func poly1305AEADTag(key32, aad, ct []byte) [16]byte {
	var st poly1305State
	st.init(key32)
	st.writePadded(aad)
	st.writePadded(ct)
	var lens [16]byte
	binary.LittleEndian.PutUint64(lens[0:8], uint64(len(aad)))
	binary.LittleEndian.PutUint64(lens[8:16], uint64(len(ct)))
	st.write(lens[:])
	return st.sum()
}

// 26-bit limb Poly1305 (RFC 8439 / Donna reference).
type poly1305State struct {
	r   [5]uint32
	h   [5]uint32
	pad [4]uint32
	buf [16]byte
	n   int
}

func (p *poly1305State) init(key []byte) {
	t0 := binary.LittleEndian.Uint32(key[0:4])
	t1 := binary.LittleEndian.Uint32(key[4:8])
	t2 := binary.LittleEndian.Uint32(key[8:12])
	t3 := binary.LittleEndian.Uint32(key[12:16])

	p.r[0] = t0 & 0x3ffffff
	p.r[1] = ((t0 >> 26) | (t1 << 6)) & 0x3ffff03
	p.r[2] = ((t1 >> 20) | (t2 << 12)) & 0x3ffc0ff
	p.r[3] = ((t2 >> 14) | (t3 << 18)) & 0x3f03fff
	p.r[4] = (t3 >> 8) & 0x00fffff

	p.pad[0] = binary.LittleEndian.Uint32(key[16:20])
	p.pad[1] = binary.LittleEndian.Uint32(key[20:24])
	p.pad[2] = binary.LittleEndian.Uint32(key[24:28])
	p.pad[3] = binary.LittleEndian.Uint32(key[28:32])
}

func (p *poly1305State) writePadded(data []byte) {
	if len(data) == 0 {
		return
	}
	p.write(data)
	if rem := len(data) % 16; rem != 0 {
		var zeros [16]byte
		p.write(zeros[:16-rem])
	}
}

func (p *poly1305State) write(data []byte) {
	if p.n > 0 {
		want := 16 - p.n
		if len(data) < want {
			copy(p.buf[p.n:], data)
			p.n += len(data)
			return
		}
		copy(p.buf[p.n:], data[:want])
		p.block(p.buf[:], false)
		data = data[want:]
		p.n = 0
	}
	for len(data) >= 16 {
		p.block(data[:16], false)
		data = data[16:]
	}
	if len(data) > 0 {
		copy(p.buf[:], data)
		p.n = len(data)
	}
}

func (p *poly1305State) block(msg []byte, final bool) {
	var hibit uint32 = 1 << 24
	if final {
		hibit = 0
	}
	r0, r1, r2, r3, r4 := uint64(p.r[0]), uint64(p.r[1]), uint64(p.r[2]), uint64(p.r[3]), uint64(p.r[4])
	s1, s2, s3, s4 := r1*5, r2*5, r3*5, r4*5

	h0 := uint64(p.h[0])
	h1 := uint64(p.h[1])
	h2 := uint64(p.h[2])
	h3 := uint64(p.h[3])
	h4 := uint64(p.h[4])

	t0 := binary.LittleEndian.Uint32(msg[0:4])
	t1 := binary.LittleEndian.Uint32(msg[4:8])
	t2 := binary.LittleEndian.Uint32(msg[8:12])
	t3 := binary.LittleEndian.Uint32(msg[12:16])

	h0 += uint64(t0 & 0x3ffffff)
	h1 += uint64(((t0 >> 26) | (t1 << 6)) & 0x3ffffff)
	h2 += uint64(((t1 >> 20) | (t2 << 12)) & 0x3ffffff)
	h3 += uint64(((t2 >> 14) | (t3 << 18)) & 0x3ffffff)
	h4 += uint64((t3 >> 8) | hibit)

	d0 := h0*r0 + h1*s4 + h2*s3 + h3*s2 + h4*s1
	d1 := h0*r1 + h1*r0 + h2*s4 + h3*s3 + h4*s2
	d2 := h0*r2 + h1*r1 + h2*r0 + h3*s4 + h4*s3
	d3 := h0*r3 + h1*r2 + h2*r1 + h3*r0 + h4*s4
	d4 := h0*r4 + h1*r3 + h2*r2 + h3*r1 + h4*r0

	var c uint64
	c = d0 >> 26
	h0 = d0 & 0x3ffffff
	d1 += c
	c = d1 >> 26
	h1 = d1 & 0x3ffffff
	d2 += c
	c = d2 >> 26
	h2 = d2 & 0x3ffffff
	d3 += c
	c = d3 >> 26
	h3 = d3 & 0x3ffffff
	d4 += c
	c = d4 >> 26
	h4 = d4 & 0x3ffffff
	h0 += c * 5
	c = h0 >> 26
	h0 &= 0x3ffffff
	h1 += c

	p.h[0] = uint32(h0)
	p.h[1] = uint32(h1)
	p.h[2] = uint32(h2)
	p.h[3] = uint32(h3)
	p.h[4] = uint32(h4)
}

func (p *poly1305State) sum() [16]byte {
	if p.n > 0 {
		var tmp [16]byte
		copy(tmp[:], p.buf[:p.n])
		tmp[p.n] = 1
		p.block(tmp[:], true)
	}

	h0, h1, h2, h3, h4 := p.h[0], p.h[1], p.h[2], p.h[3], p.h[4]
	var c uint32
	c = h1 >> 26
	h1 &= 0x3ffffff
	h2 += c
	c = h2 >> 26
	h2 &= 0x3ffffff
	h3 += c
	c = h3 >> 26
	h3 &= 0x3ffffff
	h4 += c
	c = h4 >> 26
	h4 &= 0x3ffffff
	h0 += c * 5
	c = h0 >> 26
	h0 &= 0x3ffffff
	h1 += c

	g0 := h0 + 5
	c = g0 >> 26
	g0 &= 0x3ffffff
	g1 := h1 + c
	c = g1 >> 26
	g1 &= 0x3ffffff
	g2 := h2 + c
	c = g2 >> 26
	g2 &= 0x3ffffff
	g3 := h3 + c
	c = g3 >> 26
	g3 &= 0x3ffffff
	g4 := h4 + c - (1 << 26)

	mask := (g4 >> 31) - 1
	g0 &= mask
	g1 &= mask
	g2 &= mask
	g3 &= mask
	g4 &= mask
	mask = ^mask
	h0 = (h0 & mask) | g0
	h1 = (h1 & mask) | g1
	h2 = (h2 & mask) | g2
	h3 = (h3 & mask) | g3
	h4 = (h4 & mask) | g4

	f0 := uint64(h0|(h1<<26)) + uint64(p.pad[0])
	f1 := uint64((h1>>6)|(h2<<20)) + uint64(p.pad[1]) + (f0 >> 32)
	f2 := uint64((h2>>12)|(h3<<14)) + uint64(p.pad[2]) + (f1 >> 32)
	f3 := uint64((h3>>18)|(h4<<8)) + uint64(p.pad[3]) + (f2 >> 32)

	var out [16]byte
	binary.LittleEndian.PutUint32(out[0:4], uint32(f0))
	binary.LittleEndian.PutUint32(out[4:8], uint32(f1))
	binary.LittleEndian.PutUint32(out[8:12], uint32(f2))
	binary.LittleEndian.PutUint32(out[12:16], uint32(f3))
	return out
}
