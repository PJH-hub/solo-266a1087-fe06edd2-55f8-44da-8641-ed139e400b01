#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""封面两用成片的独立回读校验。

校验项：
  1. 输出是合法 APNG：帧数、每帧 delay_num/delay_den、acTL num_plays 与源片一致；
  2. 静态读法（只解码默认图 IDAT，忽略 acTL/fcTL/fdAT）得到的整幅 RGBA，
     与源片所选帧的合成画面逐字节相同；
  3. 动画读法：成片每帧的全画布合成 RGBA 与源片对应帧逐字节相同（帧序/画面不变）；
  4. 独立封面布局下默认图与首帧是两份独立图像；默认图即首帧布局下二者相同；
  5. 输出字节数与 --expect-bytes（页面/API 报告值）一致；
  6. 若安装了 Pillow，再用它做静态与动画两种独立交叉核对。

用法：
  python3 tests/verify_cover.py \
    --source samples/cover_independent_cover.apng \
    --output /tmp/cover.apng --frame 1 --mode default_image \
    [--expect-bytes 1496]
"""
from __future__ import annotations

import argparse
import hashlib
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from apng_codec import (  # noqa: E402
    COVER_MODE_DEFAULT_IMAGE,
    COVER_MODE_FIRST_FRAME,
    load_apng,
    load_static_png,
)


def _sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def static_default_pixels(path: Path):
    """模拟只读静态 PNG 的展机：取首个 fcTL 之前的 IDAT 流解码为 RGBA。

    静态 PNG 解码器不识别 acTL/fcTL/fdAT，只会拼接它看到的 IDAT 块。
    """
    data = path.read_bytes()
    anim = load_apng(data, path.name)
    if anim.has_default_image:
        # 独立封面：默认图像素已在严格解析阶段解码
        return anim.width, anim.height, anim.default_rgba, anim
    # 默认图即首帧：静态解码得到首帧 IDAT 的整幅图像
    w, h, rgba = load_static_png(data, path.name)
    return w, h, rgba, anim


def pillow_read(path: Path):
    """用 Pillow 分别做静态读取与动画逐帧读取。"""
    from PIL import Image
    im = Image.open(path)
    static = im.convert("RGBA").tobytes()  # 不 seek：默认图
    size = im.size
    n = getattr(im, "n_frames", 1)
    loop = im.info.get("loop")
    frames, durations = [], []
    for i in range(n):
        im.seek(i)
        frames.append(im.convert("RGBA").tobytes())
        durations.append(im.info.get("duration"))
    return size, static, frames, durations, loop, n


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", required=True)
    ap.add_argument("--output", required=True)
    ap.add_argument("--frame", required=True, type=int, help="0 基封面帧索引")
    ap.add_argument("--mode", choices=(COVER_MODE_DEFAULT_IMAGE,
                                       COVER_MODE_FIRST_FRAME),
                    default=COVER_MODE_DEFAULT_IMAGE)
    ap.add_argument("--expect-bytes", type=int, default=None)
    ap.add_argument("--skip-pillow", action="store_true")
    args = ap.parse_args()

    failures: list[str] = []
    notes: list[str] = []

    src = load_apng(Path(args.source).read_bytes(), "source")
    out_bytes = Path(args.output).read_bytes()
    out = load_apng(out_bytes, "output")

    if not (0 <= args.frame < len(src.states)):
        failures.append(f"帧号 {args.frame} 越界（源片共 {len(src.states)} 帧）")
        print("\n".join(failures))
        return 1
    cover = src.states[args.frame]

    # --- 元数据不变量 ---
    if (out.width, out.height) != (src.width, src.height):
        failures.append(f"画布变化：{src.width}x{src.height} -> "
                        f"{out.width}x{out.height}")
    if len(out.frames) != len(src.frames):
        failures.append(f"帧数变化：{len(src.frames)} -> {len(out.frames)}")
    else:
        notes.append(f"帧数一致：{len(out.frames)}")
    if out.num_plays != src.num_plays:
        failures.append(f"循环次数变化：{src.num_plays} -> {out.num_plays}")
    else:
        notes.append(f"循环次数一致：num_plays={out.num_plays}（0=无限）")
    sd = [(f.delay_num, f.delay_den) for f in src.frames]
    od = [(f.delay_num, f.delay_den) for f in out.frames]
    if sd != od:
        failures.append(f"各帧时长变化：{sd} -> {od}")
    else:
        notes.append(f"各帧时长与帧序一致：{od}")

    # --- 静态读法：默认图必须是所选帧合成后的整幅 RGBA ---
    sw, sh, static_rgba, parsed = static_default_pixels(Path(args.output))
    if (sw, sh) != (out.width, out.height):
        failures.append(f"静态解码尺寸 {sw}x{sh} 与画布不符")
    if static_rgba != cover:
        diff = sum(1 for a, b in zip(static_rgba, cover) if a != b)
        failures.append(
            f"静态解码画面与所选帧 {args.frame} 合成 RGBA 不一致："
            f"{diff} 字节不同；static_sha={_sha(static_rgba)[:16]} "
            f"cover_sha={_sha(cover)[:16]}")
    else:
        notes.append(
            f"静态解码 == 第 {args.frame} 帧合成整幅 RGBA"
            f"（{len(cover)} 字节，sha256={_sha(cover)[:16]}）✓")

    # --- 布局结构 ---
    if args.mode == COVER_MODE_DEFAULT_IMAGE:
        if not out.has_default_image or out.default_rgba is None:
            failures.append("要求独立封面布局，但成片没有独立默认图")
        elif out.default_rgba != cover:
            failures.append("独立默认图像素与所选帧不一致")
        else:
            notes.append("独立封面：默认图位于第一个 fcTL 之前，与动画帧分离 ✓")
    else:
        if out.has_default_image:
            failures.append("要求默认图即首帧布局，但成片出现了独立默认图")
        else:
            notes.append("默认图即首帧：标准 APNG 布局，静态画面 == 动画首帧 ✓")

    # --- 动画读法：逐帧合成 RGBA 与源片完全相同 ---
    for j, (a, b) in enumerate(zip(src.states, out.states)):
        if a != b:
            diff = sum(1 for x, y in zip(a, b) if x != y)
            failures.append(
                f"动画帧 {j} 合成像素被改变：{diff} 字节不同；"
                f"src_sha={_sha(a)[:16]} out_sha={_sha(b)[:16]}")
    if not any(f.startswith("动画帧") for f in failures):
        notes.append("动画各帧全画布合成 RGBA 与源片逐字节相同 ✓")

    # --- 局部首帧透明区域（独立封面语义）---
    f0 = out.frames[0]
    if f0.x != 0 or f0.y != 0 or f0.width != out.width or f0.height != out.height:
        outside = bytearray()
        for r in range(out.height):
            for c in range(out.width):
                inside = (f0.x <= c < f0.x + f0.width
                          and f0.y <= r < f0.y + f0.height)
                if not inside:
                    idx = (r * out.width + c) * 4
                    outside += out.states[0][idx:idx + 4]
        if outside and any(px != 0 for px in outside):
            failures.append("首个动画帧局部区域之外存在非透明像素")
        else:
            notes.append(
                f"首个动画帧为局部帧 {f0.width}x{f0.height}@({f0.x},{f0.y})，"
                "矩形之外全部保持透明 ✓")

    # --- 字节数 ---
    if args.expect_bytes is not None and args.expect_bytes != len(out_bytes):
        failures.append(f"报告字节数 {args.expect_bytes} 与成片实际 "
                        f"{len(out_bytes)} 不符")
    else:
        notes.append(f"成片字节数：{len(out_bytes)}"
                     + (f"（与报告值 {args.expect_bytes} 一致）"
                        if args.expect_bytes is not None else ""))

    # --- Pillow 独立交叉验证 ---
    if not args.skip_pillow:
        try:
            size, p_static, p_frames, p_dur, p_loop, p_n = pillow_read(
                Path(args.output))
            if p_static != cover:
                failures.append("Pillow 静态读取的默认图与所选帧不一致")
            else:
                notes.append("Pillow 静态读取确认默认图 == 所选帧 ✓")
            # 独立封面：Pillow 第 0 帧是默认图，其后才是动画帧；
            # 默认图即首帧：Pillow 帧序与动画帧一一对应。
            if out.has_default_image:
                anim_frames = p_frames[1:]
                notes.append(f"Pillow 把独立默认图计为额外第 0 帧"
                             f"（n_frames={p_n}，动画帧 {len(anim_frames)}）")
            else:
                anim_frames = p_frames
            if len(anim_frames) != len(out.states):
                failures.append(
                    f"Pillow 动画帧数 {len(anim_frames)} 与成片 "
                    f"{len(out.states)} 不一致")
            else:
                for i, (pf, our) in enumerate(zip(anim_frames, out.states)):
                    if pf != our:
                        failures.append(
                            f"Pillow 动画帧 {i} 与本工具合成结果不一致")
                else:
                    if not any("Pillow 动画帧" in f for f in failures):
                        notes.append("Pillow 动画逐帧交叉核对全部一致 ✓")
            if p_loop != out.num_plays:
                failures.append(
                    f"Pillow loop={p_loop} 与 num_plays={out.num_plays} 不一致")
        except ImportError:
            notes.append("未安装 Pillow，跳过独立交叉验证")
        except Exception as exc:  # noqa: BLE001
            failures.append(f"Pillow 交叉验证异常：{type(exc).__name__}: {exc}")

    print("=" * 72)
    for n in notes:
        print(f"  ✓ {n}")
    if failures:
        print("-" * 72)
        for f in failures:
            print(f"  ✗ FAIL: {f}")
        print("=" * 72)
        print(f"校验未通过：{len(failures)} 项失败")
        return 1
    print("=" * 72)
    print("全部校验通过 ✅")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
