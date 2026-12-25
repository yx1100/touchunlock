#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从原厂 1.0.4 镜像一次性构建 TouchUnlock 1.4.0（v5）固件镜像。

输入: firmware/TouchUnlock-1.0.4-original.bin (975472 字节, ota_0 分区镜像)
输出: firmware/TouchUnlock-1.4.0.bin

相对原厂 1.0.4 的全部改动：
  1. 心跳时间戳记录（v2）：hook handleReceivedMessage (0x42005b0a)，每次收到完整 BLE 消息
     更新 BLE 单例 +0x10 处的时间戳。
  2. 键入判定（v3）：重写 FUN_ram_42000100，仅当 state[4](allowsTyping)!=0、
     激活位 singleton[6]!=0、且心跳 < 2000ms 时允许硬件 HID 键入。
  3. 识别成功路由（v5）：hook 0x42003542：
     - 未锁屏且非屏保（state[0]==0 && state[3]==0）：跳过 HID 检查与 NVS 取密码，
       直接调 fpReply 发送 fp=15 {"matchId":N} 给应用（由应用按需定位密码框并输入，
       或触发快捷键）。每枚指纹的独立密码只需存在 Mac 钥匙串，无需发给硬件。
     - 锁屏或屏保：检查 HID 已连接 → 取默认系统密码（ensureDefault）→ 走 judge →
       允许时 HID 键入系统密码 + 回车并推 pw=9；不允许时落入 0x420050ea 空 ret 静默退出。
  4. 未录入指纹上报（v5）：hook 0x420034b0（识别失败分支），仅当 s1==0 时调 fpReply
     发送 fp=16（identifyFailed）给应用，让应用控制红灯与提示，随后继续原唤醒屏幕逻辑。
  5. 安全加固（v5）：
     - 封死 fp=24（0x420053f4 改为 ret），禁止经无加密 BLE 读回明文密码。
     - 封死无认证 BLE OTA：RX 的 "OTA:" 前缀入口（0x420006d8）与独立 OTA GATT 服务
       写入回调（0x42008760）均改为 ret（仍可通过 USB-Serial-JTAG 刷写）。
  6. 版本字符串 0x178c：1.0.4 -> 1.4.0，并重算末尾 1 字节 XOR 校验与 32 字节 SHA-256。
"""
import hashlib
import struct
import sys

IN_PATH = "firmware/TouchUnlock-1.0.4-original.bin"
OUT_PATH = "firmware/TouchUnlock-1.4.0.bin"

ORIG_SHA256 = "07dc6aebe64f0c4261dcca8f033178a08156dd95d826a26c7c37da46ac4a3859"
IMG_SIZE = 975472

IROM_VADDR0 = 0x42000020
IROM_FILE0 = 0x00050020

VERSION_OFFSET = 0x178C
OLD_VERSION = b"1.0.4"
NEW_VERSION = b"1.4.0"

# 关键固件地址（1.0.4）
JUDGE_SLOT = 0x42000100
JUDGE_SLOT_LEN = 0x32
FN_BLE_SINGLETON = 0x420004D0
FN_OTA_RX_PREFIX = 0x420006D8
HOOK_UNMATCHED = 0x420034B0
ADDR_EXIT_CLEAN = 0x420034D0
HOOK_MATCHED = 0x42003542
ADDR_AFTER_PW = 0x42003554
FN_FPREPLY = 0x42004E9A
SLOT_HANDOVER = 0x420050EA
FN_FP24_GET_PW = 0x420053F4
HOOK_RECV_MSG = 0x42005B0A
FN_ENSURE_DEFAULT = 0x420074CE
FN_OTA_GATT_WRITE = 0x42008760
FN_IS_HID_CONNECTED = 0x42008D48
FN_NOW_MS = 0x4201551E

# 死代码区（FUN_ram_420050ea 封死后腾出的 0x420050ec..0x420051c3，共 216 字节）
TRAMP_RECV = 0x420050EC
TRAMP_JUDGE = 0x42005114
TRAMP_MATCHED = 0x42005154
TRAMP_UNMATCHED = 0x4200518C
DEAD_SPACE_END = 0x420051C4

CNOP = b"\x01\x00"
CRET = b"\x82\x80"


def v2f(vaddr: int) -> int:
    return vaddr - IROM_VADDR0 + IROM_FILE0


def enc_jal(rd: int, pc: int, target: int) -> bytes:
    off = target - pc
    assert off % 2 == 0, f"JAL offset not 2-byte aligned: {off:#x}"
    assert -(1 << 20) <= off < (1 << 20), f"JAL offset out of range: {off:#x}"
    imm = off & 0x1FFFFF
    word = (
        ((imm >> 20) & 1) << 31
        | ((imm >> 1) & 0x3FF) << 21
        | ((imm >> 11) & 1) << 20
        | ((imm >> 12) & 0xFF) << 12
        | (rd & 0x1F) << 7
        | 0x6F
    )
    return struct.pack("<I", word)


def enc_cb(funct3: int, rs1: int, off: int) -> bytes:
    """编码 c.beqz (funct3=6) / c.bnez (funct3=7)，rs1 必须在 x8..x15。"""
    assert 8 <= rs1 <= 15, f"CB reg out of range: x{rs1}"
    assert off % 2 == 0 and -256 <= off <= 254, f"CB offset out of range: {off}"
    imm = off & 0x1FF
    def b(i):
        return (imm >> i) & 1
    h = (
        (funct3 << 13)
        | (b(8) << 12)
        | (b(4) << 11)
        | (b(3) << 10)
        | ((rs1 - 8) << 7)
        | (b(7) << 6)
        | (b(6) << 5)
        | (b(2) << 4)
        | (b(1) << 3)
        | (b(5) << 2)
        | 0b01
    )
    return struct.pack("<H", h)


def build_recv_detour() -> bytes:
    """记录最近收到 BLE 消息的时间戳到 BLE 单例 +0x10，然后跳回 handleReceivedMessage。"""
    c = bytearray()
    c += bytes.fromhex("4111")        # addi sp, sp, -16
    c += bytes.fromhex("06c6")        # sw   ra, 12(sp)
    c += bytes.fromhex("2ac4")        # sw   a0, 8(sp)
    c += bytes.fromhex("2ec2")        # sw   a1, 4(sp)
    c += enc_jal(1, TRAMP_RECV + len(c), FN_NOW_MS)
    c += bytes.fromhex("b777c93f")    # lui  a5, 0x3fc97
    c += bytes.fromhex("83a747c3")    # lw   a5, -0x3cc(a5)  *(0x3fc96c34)
    c += enc_cb(6, 15, 4)             # c.beqz a5, +4
    c += bytes.fromhex("88cb")        # sw   a0, 0x10(a5)
    c += bytes.fromhex("b240")        # lw   ra, 12(sp)
    c += bytes.fromhex("2245")        # lw   a0, 8(sp)
    c += bytes.fromhex("9245")        # lw   a1, 4(sp)
    c += bytes.fromhex("4101")        # addi sp, sp, 16
    c += bytes.fromhex("3571")        # addi sp, sp, -160 (原 0x42005b0a)
    c += bytes.fromhex("06cf")        # sw   ra, 156(sp)  (原 0x42005b0c)
    c += enc_jal(0, TRAMP_RECV + len(c), HOOK_RECV_MSG + 4)
    assert len(c) == 40, len(c)
    return bytes(c)


def build_judge() -> bytes:
    """判定函数：state[4]==0 或未激活或心跳 >= 2000ms 返回 1（不键入），否则返回 0（键入）。"""
    c = bytearray()
    c += bytes.fromhex("83454500")    # lbu  a1, 4(a0)
    c += enc_cb(6, 11, 54)            # beqz a1, .Lret1 (+54 -> offset 0x3a)
    c += bytes.fromhex("4111")        # addi sp, sp, -16
    c += bytes.fromhex("06c6")        # sw   ra, 12(sp)
    c += bytes.fromhex("b777c93f")    # lui  a5, 0x3fc97
    c += bytes.fromhex("03a547c3")    # lw   a0, -0x3cc(a5)
    c += enc_jal(1, TRAMP_JUDGE + len(c), FN_BLE_SINGLETON)
    c += bytes.fromhex("2ac4")        # sw   a0, 8(sp)
    c += bytes.fromhex("83456500")    # lbu  a1, 6(a0)
    c += enc_cb(6, 11, 26)            # beqz a1, .Lret1f (+26 -> offset 0x36)
    c += enc_jal(1, TRAMP_JUDGE + len(c), FN_NOW_MS)
    c += bytes.fromhex("a245")        # lw   a1, 8(sp)
    c += bytes.fromhex("8c49")        # lw   a1, 0x10(a1)
    c += bytes.fromhex("0d8d")        # sub  a0, a0, a1
    c += bytes.fromhex("1335057d")    # sltiu a0, a0, 2000
    c += bytes.fromhex("13451500")    # xori a0, a0, 1
    # .Lout (offset 0x30):
    c += bytes.fromhex("b240")        # lw   ra, 12(sp)
    c += bytes.fromhex("4101")        # addi sp, sp, 16
    c += CRET                         # ret
    # .Lret1f (offset 0x36):
    c += bytes.fromhex("0545")        # li   a0, 1
    c += bytes.fromhex("e5bf")        # c.j  -8 -> .Lout
    # .Lret1 (offset 0x3a):
    c += bytes.fromhex("0545")        # li   a0, 1
    c += CRET                         # ret
    c += CNOP                         # 2B 对齐填充到 0x42005154
    assert len(c) == 64, len(c)
    return bytes(c)


def build_route_matched() -> bytes:
    """指纹匹配成功后的路由：未锁屏直接推 fp=15，锁屏/屏保走 HID + 默认密码。"""
    c = bytearray()
    c += bytes.fromhex("0854")        # +0x00 lw   a0, 40(s0)       MacState*
    c += bytes.fromhex("83450500")    # +0x02 lbu  a1, 0(a0)        isScreenLocked
    c += bytes.fromhex("03463500")    # +0x06 lbu  a2, 3(a0)        isScreensaver
    c += bytes.fromhex("d18d")        # +0x0a c.or a1, a2
    c += enc_cb(7, 11, 20)            # +0x0c bnez a1, .Llocked (+20 -> +0x20)
    # .Lunlocked (+0x0e): 直接发 fp=15 {"matchId":N} 并干净返回
    c += bytes.fromhex("0346a101")    # +0x0e lbu  a2, 26(sp)       matchId
    c += bytes.fromhex("8145")        # +0x12 c.li a1, 0            status=0
    c += bytes.fromhex("93064006")    # +0x14 addi a3, x0, 100      upper bound
    c += enc_jal(1, TRAMP_MATCHED + len(c), FN_FPREPLY)
    c += enc_jal(0, TRAMP_MATCHED + len(c), ADDR_EXIT_CLEAN)
    assert len(c) == 0x20, hex(len(c))
    # .Llocked (+0x20): 查 HID → 取默认密码 → 回主流程 judge + HID 键入 + 回车 + pw=9
    c += bytes.fromhex("4848")        # +0x20 lw   a0, 20(s0)       HID object
    c += enc_jal(1, TRAMP_MATCHED + len(c), FN_IS_HID_CONNECTED)
    c += enc_cb(6, 10, 14)            # +0x26 beqz a0, .Lno_hid (+14 -> +0x34)
    c += bytes.fromhex("0850")        # +0x28 lw   a0, 32(s0)       PasswordStore*
    c += enc_jal(1, TRAMP_MATCHED + len(c), FN_ENSURE_DEFAULT)
    c += bytes.fromhex("7115")        # +0x2e addi a0, a0, -4
    c += enc_jal(0, TRAMP_MATCHED + len(c), ADDR_AFTER_PW)
    assert len(c) == 0x34, hex(len(c))
    # .Lno_hid (+0x34): HID 未连，跳回原唤醒/退出路径（此时 s1!=0，不会误报 fp=16）
    c += enc_jal(0, TRAMP_MATCHED + len(c), HOOK_UNMATCHED)
    assert len(c) == 0x38, hex(len(c))
    return bytes(c)


def build_handle_unmatched() -> bytes:
    """指纹识别失败（s1==0）时主动上报 fp=16，然后继续原有唤醒屏幕与退出流程。"""
    c = bytearray()
    c += enc_cb(7, 9, 14)             # +0x00 bnez s1, .Lskip (+14 -> +0x0e)
    c += bytes.fromhex("8545")        # +0x02 c.li a1, 1            status!=0 -> fp=16
    c += bytes.fromhex("0146")        # +0x04 c.li a2, 0
    c += bytes.fromhex("93064006")    # +0x06 addi a3, x0, 100
    c += enc_jal(1, TRAMP_UNMATCHED + len(c), FN_FPREPLY)
    assert len(c) == 0x0E, hex(len(c))
    # .Lskip (+0x0e): 执行被 HOOK_UNMATCHED 覆盖的两条原指令后跳回
    c += bytes.fromhex("1c54")        # +0x0e lw   a5, 40(s0)
    c += bytes.fromhex("03c72700")    # +0x10 lbu  a4, 2(a5)
    c += enc_jal(0, TRAMP_UNMATCHED + len(c), HOOK_UNMATCHED + 6)
    assert len(c) == 0x18, hex(len(c))
    return bytes(c)


def segments(img: bytes):
    n = img[1]
    off = 24
    out = []
    for _ in range(n):
        addr, ln = struct.unpack_from("<II", img, off)
        off += 8
        out.append((addr, off, ln))
        off += ln
    return out


def image_checksum(img: bytes) -> int:
    ck = 0xEF
    for _addr, off, ln in segments(img):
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
    print(f"输入 : {in_path} ({len(img)}B, sha256={digest[:16]}...)")
    if in_path == IN_PATH and digest != ORIG_SHA256:
        sys.exit(f"原厂 1.0.4 镜像 sha256 不符: {digest}")

    # 关键点原字节自检（防错配基准镜像）
    expected = {
        JUDGE_SLOT: "8345050003462500d18d13b515008280",
        FN_OTA_RX_PREFIX: "411106c6",
        HOOK_UNMATCHED: "1c5403c72700",
        HOOK_MATCHED: "4848ef50500025d58345a1010850ef404044",
        SLOT_HANDOVER: "1971",
        FN_FP24_GET_PW: "357106cf",
        HOOK_RECV_MSG: "357106cf",
        FN_OTA_GATT_WRITE: "357106cf",
    }
    for va, exp in expected.items():
        got = bytes(img[v2f(va):v2f(va) + len(exp) // 2]).hex()
        if got != exp:
            sys.exit(f"vaddr 0x{va:08x} 原字节不符:\n  期望 {exp}\n  实际 {got}")
    if img[VERSION_OFFSET:VERSION_OFFSET + 6] != OLD_VERSION + b"\x00":
        sys.exit("偏移 0x178c 处版本字符串不是 1.0.4")

    recv_code = build_recv_detour()
    judge_code = build_judge()
    matched_code = build_route_matched()
    unmatched_code = build_handle_unmatched()

    assert TRAMP_RECV + len(recv_code) <= TRAMP_JUDGE
    assert TRAMP_JUDGE + len(judge_code) == TRAMP_MATCHED
    assert TRAMP_MATCHED + len(matched_code) == TRAMP_UNMATCHED
    assert TRAMP_UNMATCHED + len(unmatched_code) <= DEAD_SPACE_END

    judge_slot_blob = enc_jal(0, JUDGE_SLOT, TRAMP_JUDGE) + CNOP * ((JUDGE_SLOT_LEN - 4) // 2)
    matched_hook_blob = enc_jal(0, HOOK_MATCHED, TRAMP_MATCHED) + CNOP * 7
    unmatched_hook_blob = enc_jal(0, HOOK_UNMATCHED, TRAMP_UNMATCHED) + CNOP

    changes = [
        (JUDGE_SLOT, judge_slot_blob, "判定槽 0x42000100 -> j judge"),
        (HOOK_RECV_MSG, enc_jal(0, HOOK_RECV_MSG, TRAMP_RECV), "接收入口 0x42005b0a -> j recv_detour"),
        (HOOK_MATCHED, matched_hook_blob, "匹配成功入口 0x42003542 -> j route_matched"),
        (HOOK_UNMATCHED, unmatched_hook_blob, "识别失败入口 0x420034b0 -> j handle_unmatched"),
        (SLOT_HANDOVER, CRET, "封死交接函数 0x420050ea -> ret"),
        (TRAMP_RECV, recv_code, "跳板 recv_detour (更新心跳时间)"),
        (TRAMP_JUDGE, judge_code, "跳板 judge (武装+激活+心跳<2s)"),
        (TRAMP_MATCHED, matched_code, "跳板 route_matched (未锁屏推 fp=15 / 锁屏走 HID)"),
        (TRAMP_UNMATCHED, unmatched_code, "跳板 handle_unmatched (s1==0 推 fp=16)"),
        (FN_FP24_GET_PW, CRET, "安全加固：封死 fp=24 明文读回密码"),
        (FN_OTA_RX_PREFIX, CRET, "安全加固：封死 RX 'OTA:' 前缀无线升级"),
        (FN_OTA_GATT_WRITE, CRET, "安全加固：封死独立 OTA GATT 写入回调"),
    ]

    print("\n=== 写入补丁 ===")
    for va, blob, desc in changes:
        off = v2f(va)
        img[off:off + len(blob)] = blob
        print(f"  [0x{va:08x}] {len(blob):2d}B  {desc}")

    img[VERSION_OFFSET:VERSION_OFFSET + len(NEW_VERSION)] = NEW_VERSION
    print(f"  [file 0x{VERSION_OFFSET:04x}] 版本 {OLD_VERSION.decode()} -> {NEW_VERSION.decode()}")

    # 重算末尾 1 字节 XOR 校验 + 32 字节 SHA-256
    ck = image_checksum(img)
    img[len(img) - 33] = ck
    trailer_hash = hashlib.sha256(bytes(img[:-32])).digest()
    img[len(img) - 32:] = trailer_hash

    assert image_checksum(img) == img[len(img) - 33], "XOR 校验回读失败"
    assert hashlib.sha256(bytes(img[:-32])).digest() == bytes(img[-32:]), "SHA-256 回读失败"

    open(out_path, "wb").write(bytes(img))
    out_sha = hashlib.sha256(bytes(img)).hexdigest()
    print(f"\n输出 : {out_path} ({len(img)}B)")
    print(f"       checksum=0x{ck:02x}, sha256={out_sha}")


if __name__ == "__main__":
    main()
