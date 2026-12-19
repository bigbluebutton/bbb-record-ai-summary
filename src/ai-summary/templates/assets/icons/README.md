# Icons

The icons of the published ai-summary page. `ai-summary.html.erb` inlines them
with the `icon(name, size)` helper (see `process/ai-summary.rb`), so the page
makes no request for them. Each file is the upstream icon with its 24x24
default size; the helper sets the size the page needs.

| File | Used for | Source | Licence |
|---|---|---|---|
| `printer.svg` | Print button | Feather 4.29.2, `printer` | MIT |
| `list.svg` | Collapse/expand transcript button | Feather 4.29.2, `list` | MIT |
| `sun.svg` | Theme button (switch to light) | Feather 4.29.2, `sun` | MIT |
| `moon.svg` | Theme button (switch to dark) | Feather 4.29.2, `moon` | MIT |
| `clipboard-list.svg` | Copy buttons | Lucide 0.469.0, `clipboard-list` | ISC |
| `clipboard-check.svg` | Copy button after copying | Lucide 0.469.0, `clipboard-check` | ISC |
| `message-square-more.svg` | Chat messages in the timeline | Lucide 0.469.0, `message-square-more` | ISC |

Feather: https://github.com/feathericons/feather
Lucide: https://github.com/lucide-icons/lucide

To add an icon, take it from one of these two sets, save it here unchanged
apart from removing the `class` attribute, and add a row above.

## Feather licence

```
The MIT License (MIT)

Copyright (c) 2013-2023 Cole Bemis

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

## Lucide licence

```
ISC License

Copyright (c) for portions of Lucide are held by Cole Bemis 2013-2022 as part of Feather (MIT). All other copyright (c) for Lucide are held by Lucide Contributors 2022.

Permission to use, copy, modify, and/or distribute this software for any
purpose with or without fee is hereby granted, provided that the above
copyright notice and this permission notice appear in all copies.

THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
```
