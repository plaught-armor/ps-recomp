# Fonts

| File | Font | Version | Licence | From |
|---|---|---|---|---|
| `Inter-Regular.ttf`, `Inter-Bold.ttf` | Inter | 4.000 (git a52131595) | SIL Open Font License 1.1, `OFL-Inter.txt` | `extras/ttf` in `Inter-4.0.zip`, <https://github.com/rsms/inter/releases/tag/v4.0> |
| `MPLUS1p-Regular.ttf` | M PLUS 1p | as in Google Fonts | SIL Open Font License 1.1, `OFL-MPLUS1p.txt` | <https://github.com/google/fonts/tree/main/ofl/mplus1p> |

Each is cut to the characters it is used for (`make.sh` says which, and makes
them again): Latin with accents, Greek and Cyrillic from Inter, Japanese from
M PLUS 1p. Neither font has a Reserved Font Name. The Open Font License lets a
program under the GPL carry them.

How they are used: [docs/look.md](../../docs/look.md).
