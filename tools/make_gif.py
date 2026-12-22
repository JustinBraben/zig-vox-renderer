"""Turns the frames of `--record` (see "Recording the GIFs" in BUILD.md) into a GIF, or
one of them into a PNG. Needs Pillow (`pip install pillow`).

    python tools/make_gif.py <frames dir> docs/media/title.gif [--width 400] [--colors 128]
    python tools/make_gif.py <frames dir> docs/media/night.png --frame 50 [--width 960]
"""

import argparse
from pathlib import Path

from PIL import Image

# `fps` in src/benchmarks/Record.zig
FPS = 10
# frames the shared palette is picked from
PALETTE_SAMPLES = 25


def load(path: Path, width: int) -> Image.Image:
    with Image.open(path) as image:
        height = round(image.height * width / image.width)
        return image.convert("RGB").resize((width, height), Image.Resampling.LANCZOS)


def shared_palette(frames: list[Image.Image], colors: int) -> Image.Image:
    """One palette for the whole GIF, so colors don't flicker between frames."""
    step = max(1, len(frames) // PALETTE_SAMPLES)
    samples = frames[::step]
    width, height = samples[0].size
    sheet = Image.new("RGB", (width, height * len(samples)))
    for i, frame in enumerate(samples):
        sheet.paste(frame, (0, i * height))
    return sheet.quantize(colors, method=Image.Quantize.MEDIANCUT)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("frames", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--width", type=int, help="400 for a GIF, 960 for a PNG")
    parser.add_argument("--colors", type=int, default=128, help="of the GIF, up to 256")
    parser.add_argument("--frame", type=int, default=0, help="the one to save as a PNG")
    args = parser.parse_args()

    paths = sorted(args.frames.glob("*.ppm"))
    if not paths:
        parser.error(f"no .ppm frames in {args.frames}")
    args.output.parent.mkdir(parents=True, exist_ok=True)

    if args.output.suffix == ".png":
        load(paths[args.frame], args.width or 960).save(args.output, optimize=True)
    else:
        frames = [load(path, args.width or 400) for path in paths]
        palette = shared_palette(frames, args.colors)
        # no dithering: its noise changes every frame and makes the file much bigger
        indexed = [f.quantize(palette=palette, dither=Image.Dither.NONE) for f in frames]
        indexed[0].save(
            args.output,
            save_all=True,
            append_images=indexed[1:],
            duration=1000 // FPS,
            loop=0,
            optimize=False,
        )
    print(f"{args.output}: {args.output.stat().st_size / 1e6:.2f} MB")


if __name__ == "__main__":
    main()
