#!/usr/bin/env python3
"""
extract_exif_date.py —— 从 PNG/JPEG 内部 EXIF 提取拍摄时间

用途：NAS 上早年导出的截图，文件名无日期、mtime 不可靠，
但文件内部 eXIf 块带标准 EXIF 时间，用它来归位。

用法：
  python3 extract_exif_date.py <文件>          # 输出 YYYY/MM 或空
  python3 extract_exif_date.py --scan <目录>   # 统计覆盖率

支持：
  - PNG 的 eXIf 块（iOS 截图常见）
  - PNG 的 tEXt/iTXt 里的 XML:com.adobe.xmp
  - JPEG 的 APP1 Exif 段

无第三方依赖。
"""
import struct
import sys
import os
import re
import datetime

# EXIF 里的日期格式：YYYY:MM:DD HH:MM:SS
EXIF_DATE_RE = re.compile(rb"(20\d{2}|19\d{2}):(\d{2}):(\d{2})[ T](\d{2}):(\d{2}):(\d{2})")
# 宽松匹配（无时分秒）
EXIF_DATE_LOOSE = re.compile(rb"(20\d{2}|19\d{2}):(\d{2}):(\d{2})")


def _valid(y, m, d):
    try:
        dt = datetime.date(int(y), int(m), int(d))
        return 1970 <= dt.year <= 2100
    except ValueError:
        return False


def _pick(blob, loose=False):
    """从一段字节里找最像拍摄时间的日期，返回 YYYY/MM"""
    pat = EXIF_DATE_LOOSE if loose else EXIF_DATE_RE
    for m in pat.finditer(blob):
        y, mo, d = m.group(1), m.group(2), m.group(3)
        if _valid(y, mo, d):
            return f"{y.decode()}/{mo.decode()}"
    return None


def from_png(path):
    """遍历 PNG 块，从 eXIf / iTXt / tEXt 里取日期"""
    with open(path, "rb") as f:
        if f.read(8) != b"\x89PNG\r\n\x1a\n":
            return None
        while True:
            hdr = f.read(8)
            if len(hdr) < 8:
                break
            length, typ = struct.unpack(">I4s", hdr)
            if length > 64 * 1024 * 1024:      # 异常长度，放弃
                return None
            data = f.read(length)
            f.read(4)                          # CRC
            name = typ.decode("latin1", "ignore")

            if name == "eXIf":
                # eXIf 块的起始可能是 "MM\0*" 或 "II*\0"
                r = _pick(data)
                if r:
                    return r
            elif name in ("tEXt", "iTXt", "zTXt"):
                r = _pick(data)
                if r:
                    return r
            elif name in ("IDAT", "IEND"):
                # 图像数据之后不再有元数据块
                if name == "IEND":
                    break
                # IDAT 可能有很多块，继续读但跳过内容
                continue
    return None


def from_jpeg(path):
    """从 JPEG 的 APP1 Exif 段取日期"""
    with open(path, "rb") as f:
        if f.read(2) != b"\xff\xd8":
            return None
        while True:
            b = f.read(2)
            if len(b) < 2 or b[0] != 0xFF:
                break
            marker = b[1]
            if marker in (0xD8, 0xD9):
                continue
            seg = f.read(2)
            if len(seg) < 2:
                break
            length = struct.unpack(">H", seg)[0]
            if length < 2:
                break
            data = f.read(length - 2)
            if marker == 0xE1 and data[:4] == b"Exif":
                r = _pick(data)
                if r:
                    return r
            if marker == 0xDA:                  # SOS，之后是图像数据
                break
    return None


def get_date(path):
    """返回 'YYYY/MM'，取不到返回 None"""
    try:
        ext = os.path.splitext(path)[1].lower()
        if ext == ".png":
            return from_png(path)
        if ext in (".jpg", ".jpeg"):
            return from_jpeg(path)
        # 其他类型：按 PNG 试一次，再按 JPEG 试一次
        return from_png(path) or from_jpeg(path)
    except (OSError, struct.error):
        return None


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)

    if sys.argv[1] == "--scan":
        d = sys.argv[2]
        total = hit = 0
        years = {}
        for f in os.listdir(d):
            p = os.path.join(d, f)
            if not os.path.isfile(p) or f.startswith(("缺失清单", "冲突清单")):
                continue
            total += 1
            r = get_date(p)
            if r:
                hit += 1
                years[r[:4]] = years.get(r[:4], 0) + 1
        print(f"扫描 {d}")
        print(f"  总数: {total}")
        print(f"  取到日期: {hit}  ({hit*100//total if total else 0}%)")
        print(f"  取不到: {total-hit}")
        print(f"  年份分布: {dict(sorted(years.items()))}")
        sys.exit(0)

    r = get_date(sys.argv[1])
    print(r if r else "")


if __name__ == "__main__":
    main()
