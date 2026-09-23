# Skill: read a PowerPoint file with a vision model

Any coding agent (not just Claude) can use this to actually *see* the
contents of a `.pptx`/`.ppt` file — for reviewing an export, checking a
generated deck rendered correctly, describing slides, extracting text that
isn't in the raw XML (e.g. text baked into images), etc.

No vision model can read PPTX/PPT directly. The file has to be rasterized to
images first, then those images are given to a vision-capable model one at a
time (or a few at a time, depending on the model's multi-image support).

## Pipeline

```
file.pptx  --[soffice]-->  file.pdf  --[pdftoppm / ImageMagick / Ghostscript]-->  slide-1.png, slide-2.png, ...
```

Two hops, not one: LibreOffice's PNG export filter only ever renders the
*first* slide of a multi-slide file, no matter what CLI flags you pass. So
always go through a PDF as the intermediate — one page per slide — and then
rasterize each PDF page separately.

### Step 1 — PPTX/PPT → PDF (LibreOffice / `soffice`, headless)

```sh
soffice --headless --norestore --convert-to pdf file.pptx
```

Produces `file.pdf` (one page per slide) in the current directory. Add
`--outdir <dir>` to control where it lands.

**In this repo**: `soffice` is provided by the nix devShell (see
`flake.nix`'s `tools/libreoffice-headless` derivation) — just run it, no
install needed: `soffice --headless --norestore --convert-to pdf file.pptx`
(prefix with `nix develop --command` if it's not already on `PATH` in your
shell).

**On a machine without this repo's devShell**: install LibreOffice
(`brew install --cask libreoffice` on macOS, `apt-get install libreoffice-impress`
on Debian/Ubuntu) and the `soffice` binary will be on `PATH` (macOS: it's
typically at `/Applications/LibreOffice.app/Contents/MacOS/soffice` if not
symlinked).

**Sandboxed / CI / first-run gotcha**: LibreOffice needs a writable `$HOME`
to create its user profile on first launch — it will hang or error in a
read-only or unset `$HOME`. Point it at a scratch dir if needed:

```sh
export HOME=/tmp/soffice-home && mkdir -p "$HOME"
soffice --headless --norestore --convert-to pdf file.pptx
```

Running multiple conversions concurrently on the same machine can collide on
the LibreOffice profile lock; give each one its own `$HOME` (or add
`-env:UserInstallation=file:///tmp/lo-profile-$$` to the command) if running
in parallel.

### Step 2 — PDF → one PNG per page

Pick whichever of these is available. They're listed in order of how
commonly they're already installed / easiest to get.

**Option A — `pdftoppm` (poppler-utils)**, the standard choice:

```sh
mkdir -p slides
pdftoppm -png -r 150 file.pdf slides/slide
# → slides/slide-1.png, slides/slide-2.png, ...
```

Install: `brew install poppler` (macOS) / `apt-get install poppler-utils`
(Debian/Ubuntu) / `nix shell nixpkgs#poppler-utils -c pdftoppm ...` (one-off,
no install — this repo's flake does *not* currently vendor poppler, so this
is the quickest way to get it here without changing `flake.nix`; note the
package is `poppler-utils` with a hyphen — `poppler_utils` with an
underscore was renamed/removed upstream).

`-r 150` sets the DPI — raise it (e.g. `-r 300`) if slide text renders too
small/blurry for the vision model to read; 150 is a good default balance of
legibility vs. file size.

**Option B — ImageMagick** (needs its Ghostscript delegate for PDF input):

```sh
mkdir -p slides
magick -density 150 file.pdf slides/slide-%02d.png
# older ImageMagick: `convert` instead of `magick`
```

**Option C — Ghostscript directly:**

```sh
mkdir -p slides
gs -q -dNOPAUSE -dBATCH -sDEVICE=png16m -r150 -sOutputFile=slides/slide-%02d.png file.pdf
```

**Option D — Python, no CLI tool install needed** (useful when you can't
install anything but do have `pip`):

```sh
pip install pymupdf
python3 - <<'EOF'
import fitz  # PyMuPDF
doc = fitz.open("file.pdf")
for i, page in enumerate(doc, start=1):
    pix = page.get_pixmap(dpi=150)
    pix.save(f"slides/slide-{i}.png")
EOF
```

### Step 3 — Feed the images to a vision model

However your agent/model normally accepts image input (a multimodal chat
message, a "read image" tool, an image content block in an API call, …),
pass it each `slides/slide-N.png` — in order, one at a time or batched
depending on what the model supports — and ask it what you actually need:
describe the slide, transcribe on-slide text, verify a chart rendered,
compare against expected content, etc.

If you're driving this from Claude Code specifically: its `Read` tool opens
image files directly (`Read({file_path: ".../slides/slide-1.png"})`) and the
image is shown to the model inline — no extra plumbing needed once the PNGs
exist on disk.

## Full example, start to finish

```sh
export HOME=/tmp/soffice-home && mkdir -p "$HOME"
soffice --headless --norestore --convert-to pdf report.pptx
mkdir -p slides
pdftoppm -png -r 150 report.pdf slides/slide
ls slides/       # slide-1.png, slide-2.png, ...
# → hand each slides/slide-N.png to your vision model
```

## Gotchas recap

- PPTX/PPT → PNG directly, in one step, does **not** work for multi-slide
  files — `soffice`'s PNG filter only ever exports slide 1. Always go
  through PDF.
- `soffice` needs a writable `$HOME` on first run in a fresh/sandboxed
  environment.
- Bump `-r`/`-density`/`dpi` if slide text is illegible to the model at the
  default resolution — that's a rendering-resolution problem, not a
  model-capability one.
- None of poppler/ImageMagick/Ghostscript are currently vendored by this
  repo's `flake.nix` devShell (only `soffice` is) — reach for whichever one
  is already on your machine, or pull one ad hoc with `nix shell
  nixpkgs#poppler_utils -c pdftoppm ...`.
