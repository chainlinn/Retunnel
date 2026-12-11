#!/usr/bin/env python3
"""
Pure-stdlib macOS .DS_Store + HFS+ Alias v2 writer for classic drag-to-Applications DMGs.

Zero Finder AppleScript, zero Automation permissions, zero external dependencies.
Works identically on local macOS and headless GitHub Actions runners.
"""

import ctypes
import os
import plistlib
import struct
import sys

MAC_EPOCH_OFFSET = 2082844800  # seconds between 1904-01-01 and 1970-01-01


def _get_hfs_vol_create_time(mount_point: str) -> int:
    """Read real HFS+ volume creation timestamp via macOS getattrlist()."""
    ATTR_BIT_MAP_COUNT = 5
    ATTR_CMN_CRTIME = 0x00000200

    class AttrList(ctypes.Structure):
        _fields_ = [
            ("bitmapcount", ctypes.c_uint16),
            ("reserved", ctypes.c_uint16),
            ("commonattr", ctypes.c_uint32),
            ("volattr", ctypes.c_uint32),
            ("dirattr", ctypes.c_uint32),
            ("fileattr", ctypes.c_uint32),
            ("forkattr", ctypes.c_uint32),
        ]

    class Timespec(ctypes.Structure):
        _fields_ = [("tv_sec", ctypes.c_long), ("tv_nsec", ctypes.c_long)]

    class CrtimeBuf(ctypes.Structure):
        _fields_ = [("length", ctypes.c_uint32), ("crtime", Timespec)]

    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    alist = AttrList(ATTR_BIT_MAP_COUNT, 0, ATTR_CMN_CRTIME, 0, 0, 0, 0)
    buf = CrtimeBuf()
    rc = libc.getattrlist(
        mount_point.encode("utf-8"),
        ctypes.byref(alist),
        ctypes.byref(buf),
        ctypes.sizeof(buf),
        0,
    )
    if rc == 0 and buf.crtime.tv_sec > 0:
        return int(buf.crtime.tv_sec) + MAC_EPOCH_OFFSET
    st = os.stat(mount_point)
    return int(getattr(st, "st_birthtime", st.st_mtime)) + MAC_EPOCH_OFFSET


def _pascal_padded(text: str, total_len: int) -> bytes:
    raw = text.encode("mac_roman", errors="replace")[: total_len - 1]
    return bytes([len(raw)]) + raw + b"\x00" * (total_len - 1 - len(raw))


def _alias_tag(tag: int, payload: bytes) -> bytes:
    pad = b"\x00" if (len(payload) % 2 == 1) else b""
    return struct.pack(">hH", tag, len(payload)) + payload + pad


def build_hfs_alias(mount_point: str, vol_name: str, rel_path: str) -> bytes:
    """Build a standard macOS Alias v2 record pointing to <mount_point>/<rel_path>."""
    rel_clean = rel_path.lstrip("/")
    full_path = os.path.join(mount_point, rel_clean)
    parent_path = os.path.dirname(full_path)
    parent_name = os.path.basename(parent_path)
    file_name = os.path.basename(full_path)

    file_st = os.stat(full_path)
    parent_st = os.stat(parent_path)
    vol_crtime = _get_hfs_vol_create_time(mount_point)
    file_crtime = int(getattr(file_st, "st_birthtime", file_st.st_mtime)) + MAC_EPOCH_OFFSET

    # Tagged extra records
    extras = bytearray()
    extras += _alias_tag(0, parent_name.encode("utf-8"))
    extras += _alias_tag(1, struct.pack(">I", parent_st.st_ino & 0xFFFFFFFF))
    carbon_path = f"{vol_name}:{rel_clean.replace('/', ':')}"
    extras += _alias_tag(2, carbon_path.encode("mac_roman", errors="replace"))

    fname_u16 = file_name.encode("utf-16-be")
    extras += _alias_tag(14, struct.pack(">H", len(file_name)) + fname_u16)
    vname_u16 = vol_name.encode("utf-16-be")
    extras += _alias_tag(15, struct.pack(">H", len(vol_name)) + vname_u16)

    extras += _alias_tag(18, ("/" + rel_clean).encode("utf-8"))
    extras += _alias_tag(19, mount_point.encode("utf-8"))
    extras += struct.pack(">hH", -1, 0)  # End marker

    total_len = 150 + len(extras)
    header = struct.pack(
        ">IHhh",
        0,          # creator / user type
        total_len,  # total alias size
        2,          # alias version 2
        0,          # kind: 0 = file
    )
    header += _pascal_padded(vol_name, 28)
    header += struct.pack(
        ">I2shI",
        vol_crtime & 0xFFFFFFFF,
        b"H+",      # HFS+ filesystem signature
        5,          # disk type: ejectable / disk image
        parent_st.st_ino & 0xFFFFFFFF,
    )
    header += _pascal_padded(file_name, 64)
    header += struct.pack(
        ">IIIIhhIH10s",
        file_st.st_ino & 0xFFFFFFFF,
        file_crtime & 0xFFFFFFFF,
        0,          # file type
        0,          # file creator
        -1,         # nlvl_from
        -1,         # nlvl_to
        0x00000D02, # volume attributes
        0,          # volume fs id
        b"\x00" * 10,
    )
    assert len(header) == 150
    return header + bytes(extras)


def _encode_record(filename: str, struct_id: bytes, data_type: bytes, value) -> bytes:
    u16 = filename.encode("utf-16-be")
    out = bytearray()
    out += struct.pack(">I", len(u16) // 2)
    out += u16
    out += struct_id
    out += data_type
    if data_type == b"blob":
        out += struct.pack(">I", len(value))
        out += value
    elif data_type == b"long":
        out += struct.pack(">I", value)
    elif data_type == b"type":
        out += value
    else:
        raise ValueError(f"Unsupported DS_Store type: {data_type!r}")
    return bytes(out)


def write_ds_store(
    mount_point: str,
    vol_name: str,
    bg_rel_path: str,
    window_rect=(240, 320, 660, 428),
    icon_size: float = 112.0,
    text_size: float = 13.0,
    positions=None,
):
    """Write a complete valid Bud1 .DS_Store directly to <mount_point>/.DS_Store."""
    if positions is None:
        positions = [
            ("Retunnel.app", 180, 200),
            ("Applications", 480, 200),
        ]

    wx, wy, ww, wh = window_rect
    alias_data = build_hfs_alias(mount_point, vol_name, bg_rel_path)

    bwsp_plist = plistlib.dumps(
        {
            "ContainerShowSidebar": False,
            "ShowPathbar": False,
            "ShowSidebar": False,
            "ShowStatusBar": False,
            "ShowTabView": False,
            "ShowToolbar": False,
            "SidebarWidth": 0,
            "WindowBounds": f"{{{{{wx}, {wy}}}, {{{ww}, {wh}}}}}",
        },
        fmt=plistlib.FMT_BINARY,
    )

    icvp_plist = plistlib.dumps(
        {
            "arrangeBy": "none",
            "backgroundColorBlue": 1.0,
            "backgroundColorGreen": 1.0,
            "backgroundColorRed": 1.0,
            "backgroundImageAlias": alias_data,
            "backgroundType": 2,
            "gridOffsetX": 0.0,
            "gridOffsetY": 0.0,
            "gridSpacing": 100.0,
            "iconSize": float(icon_size),
            "labelOnBottom": True,
            "showIconPreview": True,
            "showItemInfo": False,
            "textSize": float(text_size),
            "viewOptionsVersion": 1,
        },
        fmt=plistlib.FMT_BINARY,
    )

    # fwi0: top, left, bottom, right (Int16 BE, top-left screen coords), view ('icnv'), flags (0)
    fwi0_blob = struct.pack(">hhhh4sI", 160, wx, 160 + wh, wx + ww, b"icnv", 0)

    records = [
        (".", b"bwsp", b"blob", bwsp_plist),
        (".", b"fwi0", b"blob", fwi0_blob),
        (".", b"icvl", b"type", b"icnv"),
        (".", b"icvp", b"blob", icvp_plist),
        (".", b"vSrn", b"long", 1),
    ]
    for name, ix, iy in positions:
        iloc_blob = struct.pack(">II4s4s", ix, iy, b"\xff\xff\xff\xff", b"\xff\xff\x00\x00")
        records.append((name, b"Iloc", b"blob", iloc_blob))

    # DS_Store B-tree requires strict ascending sort by (casefolded filename, struct_id)
    records.sort(key=lambda r: (r[0].lower(), r[1]))

    # Build B-tree leaf node (block 2, 4096 bytes)
    leaf = bytearray()
    leaf += struct.pack(">II", 0, len(records))
    for fname, sid, dtype, val in records:
        leaf += _encode_record(fname, sid, dtype, val)
    if len(leaf) > 4096:
        raise RuntimeError(f"DS_Store leaf overflow ({len(leaf)} > 4096)")
    leaf += b"\x00" * (4096 - len(leaf))

    # Build DSDB superblock (block 1, 32 bytes at offset 0x40 -> size exponent 5)
    dsdb = struct.pack(">IIIII", 2, 0, len(records), 1, 0x1000)
    dsdb += b"\x00" * (32 - len(dsdb))

    # Buddy allocator layout (all offsets relative to file byte 4, total allocator space = 0x4000 = 16KB):
    # - 0x0000 .. 0x0020 (32B,  2^5):  Bud1 header (reserved)
    # - 0x0040 .. 0x0060 (32B,  2^5):  Block 1 = DSDB superblock
    # - 0x1000 .. 0x2000 (4096B, 2^12): Block 2 = B-tree leaf node
    # - 0x2000 .. 0x2800 (2048B, 2^11): Block 0 = Allocator root block
    root_offset = 0x2000
    root_size = 0x0800  # 2048 bytes (2^11)
    dsdb_offset = 0x0040
    leaf_offset = 0x1000

    # Block addresses encode (offset | log2(size))
    blk0_addr = root_offset | 11
    blk1_addr = dsdb_offset | 5
    blk2_addr = leaf_offset | 12

    root = bytearray()
    root += struct.pack(">II", 3, 0)  # 3 blocks
    root += struct.pack(">III", blk0_addr, blk1_addr, blk2_addr)
    root += b"\x00" * ((256 - 3) * 4)  # pad block table to 256 entries

    # TOC directory: 1 entry ("DSDB" -> block 1)
    root += struct.pack(">IB", 1, 4)
    root += b"DSDB"
    root += struct.pack(">I", 1)

    # 32 buddy free lists covering remaining power-of-2 chunks in 0x0000..0x4000:
    # Used: [0x0000..0x0020] (hdr), [0x0040..0x0060] (blk1), [0x1000..0x2000] (blk2), [0x2000..0x2800] (blk0)
    # Free:
    #   2^5  (32B):   0x0020, 0x0060
    #   2^7  (128B):  0x0080
    #   2^8  (256B):  0x0100
    #   2^9  (512B):  0x0200
    #   2^10 (1024B): 0x0400
    #   2^11 (2048B): 0x0800, 0x2800
    #   2^12 (4096B): 0x3000
    free_lists = {
        5: [0x0020, 0x0060],
        7: [0x0080],
        8: [0x0100],
        9: [0x0200],
        10: [0x0400],
        11: [0x0800, 0x2800],
        12: [0x3000],
    }
    for exp in range(32):
        offsets = free_lists.get(exp, [])
        root += struct.pack(">I", len(offsets))
        for off in offsets:
            root += struct.pack(">I", off)

    assert len(root) <= root_size
    root += b"\x00" * (root_size - len(root))

    # Assemble full 4 + 0x4000 byte image
    img = bytearray(4 + 0x4000)
    struct.pack_into(">I", img, 0, 1)  # file alignment magic
    # Bud1 header at file offset 4 (allocator offset 0)
    struct.pack_into(">4sIII16s", img, 4, b"Bud1", root_offset, root_size, root_offset, b"\x00" * 16)
    img[4 + dsdb_offset : 4 + dsdb_offset + len(dsdb)] = dsdb
    img[4 + leaf_offset : 4 + leaf_offset + len(leaf)] = leaf
    img[4 + root_offset : 4 + root_offset + len(root)] = root

    out_path = os.path.join(mount_point, ".DS_Store")
    with open(out_path, "wb") as f:
        f.write(img)
    print(f"Wrote deterministic Bud1 .DS_Store ({len(img)} bytes, {len(records)} records, alias={len(alias_data)}B)")


if __name__ == "__main__":
    if len(sys.argv) < 4:
        print("Usage: write-dsstore.py <mount_point> <vol_name> <bg_rel_path>", file=sys.stderr)
        sys.exit(1)
    write_ds_store(sys.argv[1], sys.argv[2], sys.argv[3])
