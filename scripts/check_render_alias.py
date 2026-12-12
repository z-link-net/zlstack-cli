#!/usr/bin/env python3
"""check_render_alias.py — 检测渲染调用里的缓冲区复用。

背景：`format.formatCount(&buf, v)` / `format.formatUs(&buf, v)` 一类helper
就地写入调用方提供的缓冲区，并返回该缓冲区的切片。Zig 的实参求值顺序不做
保证，`out.print` 会在**所有**实参求值完成后才输出，因此同一条 print 里复用
同一个缓冲区时，后写入者会覆写前一个切片仍在引用的字节 —— 显示出来的数字是
被截断/拼接过的残值，且日志与代码审查都看不出问题（本仓库曾在 conn-stats
把 1200 显示成 "9400"、把 4180 显示成 "0180"）。

判定口径：把每个输出调用 / 格式化调用的实参列表取出来，统计其中 `&标识符`
（含下标与字段后缀）的出现次数；**同一个槽位**出现两次即失败：
  - `&b1` 与 `&b1`            → 复用（失败）
  - `&na[0]` 与 `&na[5]`      → 不同槽位（安全，历史上被误判成复用）
  - `&na[0]` 与 `&na[0]`      → 复用（失败）

扫描的调用面（不止 `.print`）：
  - `.print(` / `.err(` / `.writePrint(` / `.writeErr(` / `.writeOut(`
  - `allocPrint(` / `bufPrint(` —— 它们的返回值同样会被外层 print 一次性求值

用法：
  python3 scripts/check_render_alias.py [src_dir]   # 默认 src
  python3 scripts/check_render_alias.py --self-test # 校验检测器自身（不误报/不漏报）
退出码：0=干净，1=发现复用，2=用法/路径错误。
"""

import re
import sys
from pathlib import Path

# 输出调用与格式化调用：两者的实参都是「先全求值、后一次性用」，缓冲区别名危害同形。
CALL_RE = re.compile(r"(?:\.(?:print|err|writePrint|writeErr|writeOut)|\b(?:allocPrint|bufPrint))\(")
# `&ident` + 可选下标 + 可选字段链：下标必须进 key，否则 `&na[0]`/`&na[5]` 会被误判成同一块。
BUF_ARG_RE = re.compile(r"&\s*([A-Za-z_][A-Za-z0-9_]*)(\s*\[[^\]]*\])?((?:\s*\.\s*[A-Za-z_][A-Za-z0-9_]*)*)")


def slot_key(m: "re.Match") -> str:
    """归一化后的槽位标识：名字 + 下标（去空白）+ 字段链。

    下标存在时一并纳入 key：`&na[0]` 与 `&na[5]` 是两块独立内存，不构成别名；
    而 `&b.name` 与 `&b.other` 同理也不是同一块。
    """
    name = m.group(1)
    idx = m.group(2) or ""
    fields = m.group(3) or ""
    key = name
    if idx:
        key += "[" + re.sub(r"\s+", "", idx.strip()[1:-1]) + "]"
    if fields:
        key += re.sub(r"\s+", "", fields)
    return key


def blank_strings(src: str) -> str:
    """把字符串字面量内容替换成等长空格（保留换行与行号）。

    格式串里的括号（例如 "(ALLOC -> CLOSE)"）会干扰括号配平，必须先屏蔽；
    Zig 的 `\\` 行字符串整行按字面量处理。
    """
    out = []
    i = 0
    n = len(src)
    while i < n:
        ch = src[i]
        if ch == "\\" and i + 1 < n and src[i + 1] == "\\":
            # 行字符串：吃到行尾
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
            continue
        if ch == '"':
            j = i + 1
            while j < n:
                if src[j] == "\\":
                    j += 2
                    continue
                if src[j] == '"':
                    break
                j += 1
            j = min(j + 1, n)
            seg = src[i:j]
            out.append('"' + "".join(c if c == "\n" else " " for c in seg[1:-1]) + '"')
            i = j
            continue
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def call_spans(src: str):
    """产出 (起始偏移, 实参文本) —— 实参文本按括号配平截取。"""
    for m in CALL_RE.finditer(src):
        start = m.end()  # 位于左括号之后
        depth = 1
        i = start
        n = len(src)
        while i < n and depth > 0:
            c = src[i]
            if c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
            i += 1
        if depth != 0:
            continue  # 配平失败（跨行的奇异写法），跳过而非误报
        yield m.start(), src[start : i - 1]


def scan_text(raw: str):
    """返回 [(行号, [被复用的槽位名])]。"""
    cleaned = blank_strings(raw)
    findings = []
    for offset, args in call_spans(cleaned):
        seen = {}
        for bm in BUF_ARG_RE.finditer(args):
            name = slot_key(bm)
            seen[name] = seen.get(name, 0) + 1
        dups = sorted(k for k, v in seen.items() if v > 1)
        if dups:
            line = cleaned[:offset].count("\n") + 1
            findings.append((line, dups))
    return findings


def scan_file(path: Path):
    return scan_text(path.read_text(encoding="utf-8"))


# 检测器自身的用例：全部是历史上真出现过的写法。
# 假阳性会把人逼成“每个字段开一个变量”而丢弃规则；假阴性则让门禁形同虚设。
_SELF_CLEAN = [
    # 不同变量
    'out.print("{s} {s}\\n", .{ format.formatCount(&b1, x), format.formatUs(&b2, y) });',
    # 同一数组的不同下标：两块独立内存（曾经被误判成复用）
    'out.print("{s:<12} {s}\\n", .{ qtyOrNa(&na[0], a, "rx_packets"), intOrNa(&na[5], b, "avg_batch") });',
    # 不同下标写法的空白差异归一化后仍是同一槽位判定（不应报）
    'out.print("{s} {s}\\n", .{ f(&na[ 1 ]), g(&na[2]) });',
    # 格式串里的括号不得干扰括号配平
    'out.print("(ALLOC -> CLOSE) {s}\\n", .{ f(&b1, 1) });',
    # 同一语句里多次写同一变量，但只当作一个实参出现
    'out.print("{s}\\n", .{ format.formatCount(&b1, x) });',
    # 不同字段链：不是同一块内存
    'out.print("{s} {s}\\n", .{ name(&sbuf.head), name(&sbuf.tail) });',
]

_SELF_DIRTY = [
    # 同一个裸缓冲区被写两次（本规则要拦的经典形态）
    'out.print("{s} {s}\\n", .{ format.formatCount(&b1, x), format.formatUs(&b1, y) });',
    # 同一数组同一槽位
    'out.print("{s} {s}\\n", .{ qtyOrNa(&na[2], a, "k"), intOrNa(&na[2], b, "k") });',
    # allocPrint 的实参同样一次性求值（旧规则只看 .print 会漏）
    'const s = std.fmt.allocPrint(al, "{s} {s}", .{ f(&buf, 1), g(&buf, 2) }) catch "";',
    # bufPrint 也一样
    'const s = std.fmt.bufPrint(&buf, "{s}{s}", .{ f(&buf, 1), 2 });',
    # out.err 与 out.print 危害同形
    'out.err("{s} {s}\\n", .{ f(&buf, 1), g(&buf, 2) });',
    # 字段链完全相同时仍是复用
    'out.print("{s} {s}\\n", .{ name(&sbuf.head), name(&sbuf.head) });',
]


def self_test() -> int:
    bad = []
    for i, snippet in enumerate(_SELF_CLEAN):
        hits = scan_text(snippet)
        if hits:
            bad.append(f"误报 clean[{i}]: {hits} <- {snippet[:60]}")
    for i, snippet in enumerate(_SELF_DIRTY):
        hits = scan_text(snippet)
        if not hits:
            bad.append(f"漏报 dirty[{i}]: <- {snippet[:60]}")
    if bad:
        print("[FAIL] check_render_alias 自检不通过（规则自身不可靠，扫了也白扫）:", file=sys.stderr)
        for b in bad:
            print(f"  {b}", file=sys.stderr)
        return 1
    print(f"[OK] check_render_alias 自检通过（{len(_SELF_CLEAN)} 不误报 / {len(_SELF_DIRTY)} 不漏报）")
    return 0


def main() -> int:
    if len(sys.argv) > 1 and sys.argv[1] == "--self-test":
        return self_test()

    # 自检先行（fail-closed）：规则自身不可靠时，扫出来的“干净”没有意义。
    # 过去它把 `&na[0]`/`&na[5]` 误判成复用，下一步就是逼人关掉这个检查。
    rc = self_test()
    if rc != 0:
        return rc

    src_dir = Path(sys.argv[1] if len(sys.argv) > 1 else "src")
    if not src_dir.is_dir():
        print(f"[FAIL] 源目录不存在: {src_dir}", file=sys.stderr)
        return 2

    total_files = 0
    bad = []
    for f in sorted(src_dir.rglob("*.zig")):
        total_files += 1
        try:
            hits = scan_file(f)
        except (OSError, UnicodeDecodeError) as exc:
            print(f"[WARN] 跳过 {f}: {exc}", file=sys.stderr)
            continue
        for line, dups in hits:
            bad.append(f"{f}:{line}: 同一条输出调用复用缓冲区 {dups}")

    if bad:
        print("[FAIL] 渲染调用存在缓冲区复用（数值会被后来者覆写）:", file=sys.stderr)
        for b in bad:
            print(f"  {b}", file=sys.stderr)
        print("修复：为每个计数值使用独立缓冲区（b1/b2/b3/b4...），不同语句之间复用是安全的。", file=sys.stderr)
        return 1

    print(f"[OK] 渲染缓冲区独立（扫描 {total_files} 个 .zig 文件）")
    return 0


if __name__ == "__main__":
    sys.exit(main())