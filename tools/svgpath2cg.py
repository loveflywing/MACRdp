#!/usr/bin/env python3
"""把 SVG path 数据精确解析并转成 CoreGraphics 调用序列。

为什么需要这个：
  手工把 SVG 的相对贝塞尔（c 指令）换算成绝对控制点，极易抄错。
  我第一版就错了 7 处，全在苹果右侧缺口 —— 结果缺口形状和用户原稿对不上。
  这个脚本机械解析，杜绝手抄错误。

用法：
  python3 svgpath2cg.py "<svg path d>"
  python3 svgpath2cg.py --file path.txt
"""

import re
import sys

# SVG 数字文法：可选负号，整数/小数，可选指数
NUM = re.compile(r'[-+]?(?:\d*\.\d+|\d+\.?)(?:[eE][-+]?\d+)?')
CMD = re.compile(r'[MmZzLlHhVvCcSsQqTtAa]')


def tokenize(d):
    """按位置扫描，命令字母和数字分开。

    特殊处理「数字粘连」：SVG 允许用负号/小数点作为隐式分隔符，
    但原稿生成脚本曾输出过 `3.0391.52`（本意是 `3.039` 和 `1.52`）这种
    缺空格的粘连。贪婪正则会把整个 `3.0391` 吃掉，导致曲线控制点全错。
    这里遇到「第二个小数点」时断开，按前一个数字结束切分。
    """
    toks = []
    i, n = 0, len(d)
    while i < n:
        ch = d[i]
        if ch in ' ,\t\r\n':
            i += 1
            continue
        m = CMD.match(d, i)
        if m:
            toks.append(m.group(0))
            i = m.end()
            continue

        # 手工扫描一个数字，遇到第二个 '.' 就停（数字粘连修复）
        start = i
        dot_count = 0
        if d[i] in '+-':
            i += 1
        while i < n:
            c = d[i]
            if c.isdigit():
                i += 1
            elif c == '.':
                if dot_count == 1:
                    break          # 第二个小数点 → 这是下一个数的开头
                dot_count += 1
                i += 1
            elif c in 'eE':
                i += 1
                if i < n and d[i] in '+-':
                    i += 1
            else:
                break
        if i == start:
            raise SystemExit(f'无法解析位置 {start}: {d[start:start+20]!r}')
        toks.append(float(d[start:i]))
    return toks


def parse(d):
    """解析为 [(绝对命令, [绝对坐标])]。

    关键语义：一条命令的参数用完后，若紧跟数字，则重复同一命令
    （M/m 之后的重复杂坐标按 L/l 处理）。这正是 SVG 规范行为。
    """
    toks = tokenize(d)
    out = []
    i = 0
    cx = cy = 0.0
    sx = sy = 0.0
    cmd = None
    maxargs = {'M': 2, 'L': 2, 'H': 1, 'V': 1, 'C': 6}

    while i < len(toks):
        if isinstance(toks[i], str):
            cmd = toks[i]
            i += 1
            if cmd in 'Zz':
                out.append(('Z', []))
                cx, cy = sx, sy
                continue

        if cmd is None:
            raise SystemExit('路径未以命令开头')

        rel = cmd.islower()
        C = cmd.upper()
        nargs = maxargs[C]

        args = []
        while len(args) < nargs:
            if i >= len(toks):
                raise SystemExit(f'{cmd} 参数不足')
            v = toks[i]
            if isinstance(v, str):
                raise SystemExit(f'{cmd} 参数不足，遇到命令 {v}')
            args.append(v)
            i += 1

        if C == 'M':
            x, y = args
            if rel:
                x += cx; y += cy
            out.append(('M', [x, y]))
            cx, cy = x, y
            sx, sy = x, y
            # 后续隐式坐标视为 lineto
            cmd = 'l' if rel else 'L'
        elif C == 'L':
            x, y = args
            if rel:
                x += cx; y += cy
            out.append(('L', [x, y]))
            cx, cy = x, y
        elif C == 'H':
            x = args[0] + (cx if rel else 0)
            out.append(('L', [x, cy]))
            cx = x
        elif C == 'V':
            y = args[0] + (cy if rel else 0)
            out.append(('L', [cx, y]))
            cy = y
        elif C == 'C':
            x1, y1, x2, y2, x, y = args
            if rel:
                x1 += cx; y1 += cy
                x2 += cx; y2 += cy
                x += cx;  y += cy
            out.append(('C', [x1, y1, x2, y2, x, y]))
            cx, cy = x, y
        else:
            raise SystemExit(f'不支持命令 {cmd}')

    return out


def emit(ops, var='apple', indent='    '):
    lines = [f'{indent}let {var} = CGMutablePath()']
    for cmd, a in ops:
        if cmd == 'M':
            lines.append(f'{indent}{var}.move(to: CGPoint(x: {a[0]:g}, y: {a[1]:g}))')
        elif cmd == 'L':
            lines.append(f'{indent}{var}.addLine(to: CGPoint(x: {a[0]:g}, y: {a[1]:g}))')
        elif cmd == 'C':
            lines.append(
                f'{indent}{var}.addCurve(to: CGPoint(x: {a[4]:g}, y: {a[5]:g}), '
                f'control1: CGPoint(x: {a[0]:g}, y: {a[1]:g}), '
                f'control2: CGPoint(x: {a[2]:g}, y: {a[3]:g}))'
            )
        elif cmd == 'Z':
            lines.append(f'{indent}{var}.closeSubpath()')
    return '\n'.join(lines)


if __name__ == '__main__':
    if len(sys.argv) > 2 and sys.argv[1] == '--file':
        d = open(sys.argv[2]).read().strip()
    else:
        d = sys.argv[1]
    ops = parse(d)
    print(f'// 解析出 {len(ops)} 条指令')
    print(emit(ops))