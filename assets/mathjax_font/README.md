# MathJax's font parts

Letters and signs the formula renderer (`flutter_tex`'s MathJax 4.1.1) doesn't
hold itself: ℝ, ℓ, 𝔤, ✓, arrows and others. `assets/flutter_tex.js` reads a part
from here when a formula first needs it.

Copied unchanged from npm's `@mathjax/mathjax-newcm-font` 4.1.1
(`package/svg/dynamic/`), Apache-2.0 (`LICENSE`, MathJax's own). Tarball
integrity, checked against the npm registry when they were added:
`sha512-LeV5AWzoR7k/k2tg5mW0Ad3Jr9oK9guW/zBUIP8aoiIZcZIhvAV9dlbtUSqSe1wgEBUP1KOcJXcrE/NxOqkxlQ==`.

SHA-256 of each file, which a test holds (`formula_script_test.dart`):

- `arrows.js`: `7c6460b18fe14219b4029d8585e0a14780caccfa1228f0230d98384c37435216`
- `calligraphic.js`: `12ba1bb3ebc809a760f6a660674d012b701c9049132bb2664a111b4206a67ed5`
- `double-struck.js`: `0e2ad8caa3a98fd6b92abe899aa3e7eb7ba51949bc41f674ecf16d76131902ea`
- `fraktur.js`: `d52e7e2227687374522cfc45a41fea0cba9af7df7fade65347deb43f9ef110c9`
- `math.js`: `001d6ffb4741a316ecd04e7f49bb037a1d04743460510b9f684d9f69415a5d4b`
- `monospace.js`: `cbb8915c0c35895adc7b30dab1824e67b677c455d3f1657bb6dbbfbcbbbd19bc`
- `sans-serif.js`: `8ebfb36c6ba729391c4aa89107e6bb8a3de60781f2ced9612016761209db6585`
- `script.js`: `dc23849ff5354ed2dc154e2514b6bc4bc9b0490513141c29e4381e89358a8f57`
- `shapes.js`: `28dade5e7092782bedd5b4434fffbd4e6da8beb47c6dad017c6c1cccb48ce0b6`
- `symbols-b-i.js`: `c0843d37c9d6f8a19a890a9a45d7f80cf10cabef79762c1f77921c09e100003d`
- `symbols.js`: `0bc34d6d0a2642d63539aeca47f572fb4a6e1b326a6ec87623cb7eda42bfb72c`

The package's version is that of the MathJax in `flutter_tex`: an update of one
takes the other along. A part that isn't here (accented Latin, Greek beyond the
alphabet, Cyrillic and more, 8 MB) leaves its letters written as text.
