# Third-party notices

## Percepisco

`get_ui_tree`'s compact format (`src/axtext.zig`, `src/axtext_tree.zig`,
`src/axtext_diff.zig`, `src/axtext_shape.zig`, `src/mac/ax_compact.zig`,
`src/mac/ax_read.zig`) is compatible with the accessibility text format of
[Percepisco](https://github.com/julianschiavo/Percepisco). Its rules are
re-implemented in Zig from Percepisco's documentation and tests; no Percepisco
code is included. Some of its test examples are reproduced as fixtures in
`src/axtext_tests.zig`.

```
MIT License

Copyright (c) 2026 Julian

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
