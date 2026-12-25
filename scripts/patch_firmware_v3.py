#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""为 ESP32-C3 指纹固件 1.0.4 生成 v3 补丁镜像。

输入: backup/patched104_v2.bin  (设备当前运行镜像, 975472 字节, 即 ota_0 分区内容)
输出: /tmp/patched104_v3.bin

地址约定 (IROM 段, 段数据 file 0x50020 <-> vaddr 0x42000020):
    文件偏移 = vaddr - 0x41FB0000      (等价于 vaddr - 0x42000000 + 0x50000)
注意: docs/PROTOCOL.md 第 12 节写的 "vaddr - 0x42000000 + 0x10000" 差 0x40000,
      与它自己给出的例子 (0x42000100 -> 0x50100) 不符; 此处用经校验的映射。

两处改动:
  A. 判定函数 FUN_ram_42000100: 在 v2 的「激活 + 心跳新鲜」之外, 追加
     「Mac 状态结构体 state[4] (hasAccessibilityPermission) == 0 时不键入」。
     50 字节槽放不下完整逻辑, 槽内改为 j 跳板; 跳板放在已封死的
     FUN_ram_420050ea 函数体残留空间 (0x42005114)。
  B. 取密码处 0x4200354a (FUN_ram_4200345c 内, 原本 jal 0x42007994 按 ID 取):
     改为调用跳板 selpw —— state[0] (isScreenLocked) != 0 时返回
     PasswordStore 的默认密码 (pj_unlock_pw) 字符串, 否则按 ID 取。

镜像末尾 33 字节: 1 字节异或校验 (种子 0xEF, 覆盖各段数据, 不含段头) +
32 字节 SHA-256 (覆盖前面所有字节, 含校验字节)。
"""
import hashlib
import struct
import sys

IN_PATH = "backup/patched104_v2.bin"
OUT_PATH = "backup/patched104_v3.bin"

V2_SHA256 = "5a3b2800ebfe9bd43d2421ddb75c6a015490717e230a74b5c03f16526306ef51"
IMG_SIZE = 975472

IROM_VADDR0 = 0x42000020        # IROM 段数据起始 vaddr
IROM_FILE0 = 0x00050020         # 对应文件偏移 (段头在 0x50018)


def v2f(vaddr: int) -> int:
    """IROM 虚拟地址 -> 镜像文件偏移。"""
    return vaddr - IROM_VADDR0 + IROM_FILE0


def f2v(off: int) -> int:
    return off - IROM_FILE0 + IROM_VADDR0


def jal(rd: int, pc: int, target: int) -> bytes:
    """编码一条 JAL 指令 (也用于 j = jal x0)。"""
    off = target - pc
    assert off % 2 == 0, f"JAL offset not 2-byte aligned: {off:#x}"
    assert -(1 << 20) <= off < (1 << 20), f"JAL offset out of range: {off:#x}"
    imm = off & 0x1FFFFF
    word = (((imm >> 20) & 1) << 31
            | ((imm >> 1) & 0x3FF) << 21
            | ((imm >> 11) & 1) << 20
            | ((imm >> 12) & 0xFF) << 12
            | (rd & 0x1F) << 7
            | 0x6F)
    return struct.pack("<I", word)


CNOP = b"\x01\x00"

# ---------------------------------------------------------------- 跳板代码
# judge: 判定函数跳板, 放在 vaddr 0x42005114 (62 字节)
JUDGE_ADDR = 0x42005114
JUDGE_CODE = bytes.fromhex(
    "83454500"      # lbu   a1, 0x4(a0)            a1 = state[4] hasAccessibilityPermission
    "9dc9"          # beqz  a1, .Lret1             == 0 -> 返回 1 (不键入)
    "4111"          # addi  sp, sp, -16
    "06c6"          # sw    ra, 12(sp)
    "b777c93f"      # lui   a5, 0x3fc97
    "03a547c3"      # lw    a0, -0x3cc(a5)          a0 = *(0x3fc96c34) 单例指针
    "ef000000"      # jal   ra, 0x420004d0          [占位, 下面回填] -> a0 = 单例
    "2ac4"          # sw    a0, 8(sp)
    "83456500"      # lbu   a1, 0x6(a0)             a1 = singleton[6] 激活标志
    "89cd"          # beqz  a1, .Lret1f
    "ef000000"      # jal   ra, 0x4201551e          [占位] -> a0 = now_ms()
    "a245"          # lw    a1, 8(sp)               a1 = 单例
    "8c49"          # lw    a1, 0x10(a1)            a1 = 最近收到消息时间戳
    "0d8d"          # sub   a0, a0, a1
    "1335057d"      # sltiu a0, a0, 0x7d0           delta < 2000 ?
    "13451500"      # xori  a0, a0, 1               1 = 心跳超时 -> 不键入
    "b240"          # .Lout: lw ra, 12(sp)
    "4101"          # addi  sp, sp, 16
    "8280"          # ret
    "0545"          # .Lret1f: li a0, 1
    "e5bf"          # j     .Lout
    "0545"          # .Lret1: li a0, 1
    "8280"          # ret
)
JUDGE_JAL_FIXUPS = ((0x12, 0x420004D0, 1), (0x1E, 0x4201551E, 1))

# selpw: 取密码跳板, 放在 vaddr 0x42005154 (38 字节)
SELPW_ADDR = 0x42005154
SELPW_CODE = bytes.fromhex(
    "0854"          # lw    a0, 0x28(s0)            a0 = Mac 状态结构体指针
    "0c50"          # lw    a1, 0x20(s0)            a1 = PasswordStore 对象
    "03450500"      # lbu   a0, 0x0(a0)             a0 = state[0] isScreenLocked
    "11c9"          # beqz  a0, .Lper
    "2e85"          # mv    a0, a1
    "4111"          # addi  sp, sp, -16
    "06c6"          # sw    ra, 12(sp)
    "ef000000"      # jal   ra, 0x420074ce          [占位] ensureDefault(): 载入 pj_unlock_pw
    "b240"          # lw    ra, 12(sp)
    "4101"          # addi  sp, sp, 16
    "7115"          # addi  a0, a0, -4              X: [X+4]=ptr [X+8]=len == defaultPw
    "8280"          # ret
    "2e85"          # .Lper: mv a0, a1
    "8345a101"      # lbu   a1, 0x1a(sp)            a1 = matchId (调用方栈帧)
    "6f000000"      # j     0x42007994              [占位] 尾调用: 按 ID 取密码
)
# (补丁内偏移, 目标地址, rd) —— 末条是尾调用 j = jal x0, 必须保留 ra 才能返回调用方
SELPW_FIXUPS = ((0x10, 0x420074CE, 1), (0x22, 0x42007994, 0))

PAD_BYTES_AFTER_JUDGE = 2      # 0x42005152-0x42005153 填 1 条 c.nop, 保持跳板 4 字节对齐

# 判定函数槽: 0x42000100, 50 字节, 下一条函数从 0x42000132 开始 (勿越界)
JUDGE_SLOT = 0x42000100
JUDGE_SLOT_LEN = 0x32

# 取密码调用点: 0x4200354a 起 10 字节
#   原: lbu a1,0x1a(sp) / lw a0,0x20(s0) / jal 0x42007994
#   新: jal selpw / 3 x c.nop ; 下一条 (0x42003554 mv s2,a0) 不动
CALLSITE = 0x4200354A
CALLSITE_LEN = 10


def build_jump_slot(target: int) -> bytes:
    """判定函数槽: j target + c.nop 填充。"""
    body = jal(0, JUDGE_SLOT, target)
    return body + CNOP * ((JUDGE_SLOT_LEN - len(body)) // 2)


def fixup(code: bytes, fixups, base: int) -> bytes:
    code = bytearray(code)
    for off, target, rd in fixups:
        code[off:off + 4] = jal(rd, base + off, target)
    return bytes(code)


def encode_segments(img: bytes):
    nseg = img[1]
    off = 24
    out = []
    for _ in range(nseg):
        addr, ln = struct.unpack_from("<II", img, off)
        off += 8
        out.append((addr, off, ln))
        off += ln
    return out


def image_checksum(img: bytes) -> int:
    """esptool/ESP-IDF 应用镜像校验: 种子 0xEF, 异或各段数据 (不含段头)。"""
    ck = 0xEF
    for _addr, off, ln in encode_segments(img):
        for b in img[off:off + ln]:
            ck ^= b
    return ck


def main():
    in_path = sys.argv[1] if len(sys.argv) > 1 else IN_PATH
    out_path = sys.argv[2] if len(sys.argv) > 2 else OUT_PATH

    img = bytearray(open(in_path, "rb").read())
    if len(img) != IMG_SIZE:
        sys.exit(f"输入镜像大小异常: {len(img)} != {IMG_SIZE}")
    digest = hashlib.sha256(img).hexdigest()
    print(f"输入 : {in_path}")
    print(f"       {len(img)} 字节, sha256={digest}")
    if in_path == IN_PATH and digest != V2_SHA256:
        sys.exit("输入不是预期的 v2 镜像 (sha256 不符), 中止")

    judge_tramp = fixup(JUDGE_CODE, JUDGE_JAL_FIXUPS, JUDGE_ADDR)
    selpw_tramp = fixup(SELPW_CODE, SELPW_FIXUPS, SELPW_ADDR)
    assert len(judge_tramp) == 62, len(judge_tramp)
    assert len(selpw_tramp) == 38, len(selpw_tramp)

    # 期望的 v2 原字节 (防止误用其它输入镜像)
    expect = {
        JUDGE_SLOT: "411106c622c403a541a7ef00603c2a848347640091cbef5081401c481d8d1335057d1345150011a00545b240224441018280",
        JUDGE_ADDR: "bec4ef8080392a8939cd268597b0fffde780c06e2a86ae86b7150a3c938585704a85ef80c0291040b7150a3c938545414a85ef80e0304a85ef8020152a84",
        CALLSITE: "8345a1010850ef404044",
        SELPW_ADDR: "aa854800efb02fc64a85ef70f03a2285977038fee780c0274c00c808efc0efe14800efa0dffb",
    }
    for va, exp in expect.items():
        got = bytes(img[v2f(va):v2f(va) + len(exp) // 2]).hex()
        if got != exp:
            sys.exit(f"vaddr 0x{va:08x} 原字节与预期 v2 不符:\n  期望 {exp}\n  实际 {got}")

    changes = []   # (vaddr, 新字节, 说明)

    # --- 改动 A1: 判定函数槽 -> 跳板
    changes.append((JUDGE_SLOT, build_jump_slot(JUDGE_ADDR),
                    "A1 判定函数 FUN_ram_42000100 槽: j 跳板 + c.nop 填充"))
    # --- 改动 A2: 判定跳板 (放进已封死的 FUN_ram_420050ea 残留空间)
    changes.append((JUDGE_ADDR, judge_tramp,
                    "A2 判定跳板 judge (state[4]==0 -> 返回 1 不键入)"))
    # --- 改动 B1: 取密码调用点 -> jal 跳板
    changes.append((CALLSITE, jal(1, CALLSITE, SELPW_ADDR) + CNOP * 3,
                    "B1 取密码调用点 0x4200354a: jal selpw + 3 x c.nop"))
    # --- 改动 B2: 取密码跳板
    changes.append((SELPW_ADDR, selpw_tramp + CNOP * (PAD_BYTES_AFTER_JUDGE // 2),
                    "B2 取密码跳板 selpw + 2 字节 c.nop 对齐填充"))

    print("\n=== 补丁写入 ===")
    for vaddr, blob, desc in changes:
        off = v2f(vaddr)
        old = bytes(img[off:off + len(blob)])
        img[off:off + len(blob)] = blob
        print(f"[{desc}]")
        print(f"  文件偏移 0x{off:06x}  vaddr 0x{vaddr:08x}  {len(blob)} 字节")
        print(f"  原字节: {old.hex()}")
        print(f"  新字节: {blob.hex()}")

    # --- 末尾校验: 1 字节异或 + 32 字节 SHA-256
    ck_old, ck_new = img[len(img) - 33], None
    ck_new = image_checksum(img)
    img[len(img) - 33] = ck_new
    h_old = bytes(img[len(img) - 32:]).hex()
    h_new = hashlib.sha256(bytes(img[:-32])).hexdigest()
    img[len(img) - 32:] = bytes.fromhex(h_new)
    print("\n=== 镜像末尾校验 ===")
    print(f"  异或校验 (种子 0xEF): 0x{ck_old:02x} -> 0x{ck_new:02x}")
    print(f"  文件偏移 0x{len(img)-33:06x}")
    print(f"  SHA-256 旧: {h_old}")
    print(f"  SHA-256 新: {h_new}")
    print(f"  (SHA-256 覆盖前 {len(img)-32} 字节, 含校验字节)")
    # 回读自检
    assert image_checksum(img) == img[len(img) - 33], "校验字节回读不符"
    assert hashlib.sha256(bytes(img[:-32])).hexdigest() == bytes(img[-32:]).hex(), \
        "SHA-256 回读不符"

    open(out_path, "wb").write(bytes(img))
    print(f"\n输出 : {out_path}")
    print(f"       {len(img)} 字节, sha256={hashlib.sha256(bytes(img)).hexdigest()}")

    # --- 与 v2 的差异
    ref = open(in_path, "rb").read()
    diffs = [i for i in range(len(ref)) if ref[i] != img[i]]
    print(f"\n=== 与 v2 的差异: {len(diffs)} 字节 ===")
    runs = []
    for i in diffs:
        if runs and i == runs[-1][1] + 1:
            runs[-1][1] = i
        else:
            runs.append([i, i])
    for s, e in runs:
        va = f2v(s) if 0x50020 <= s < 0xE39F8 else None
        tag = f" vaddr 0x{va:08x}" if va else ""
        print(f"  0x{s:06x}-0x{e:06x} ({e - s + 1} 字节){tag}")


if __name__ == "__main__":
    main()
