# krom.raw

The Kanji ROM font `Krom2RawAdd` (B 51h) points into: 16x15 glyphs of 30 bytes,
in the order of the retail BIOS ROM (Shift-JIS 8140h-84BEh, then 889Fh-9872h
at 3D68h). None of it comes from a BIOS. The glyphs are the Shinonome 14-dot
Gothic font for JIS X 0208 by Yasuyuki Furukawa and /efont/, which is in the
public domain, taken from OpenBIOS (`openbios/charset` in pcsx-redux/nugget).
