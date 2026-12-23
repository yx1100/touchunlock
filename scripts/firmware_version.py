#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""改写固件镜像里的版本字符串。

镜像尾部有三层结构，改任何一处内容都必须让它们同步，否则设备启动时会拒绝该分区：

    [段数据 ... 0xee24b]
    [0xee24c .. 0xee24e]  3 字节 00 填充
    [0xee24f]             checksum = 段数据逐字节 XOR，初值 0xEF
    [0xee250 .. ]         SHA-256（覆盖镜像开头到 checksum 之后，共 975440 字节）
                          —— 头部第 24 字节的 hash_appended 标志为 1 时才存在

版本字符串位于 DROM 段文件偏移 0x178c，是以 \\0 结尾的独立常量，
后面跟 3 个 00 填充字节，再后面是 firmwareVersion 字段名。
采用等长替换（5 字节换 5 字节），文件大小与布局不变。

改完强制自检：checksum 与哈希都必须自洽，否则不写出文件。
"""
import hashlib
import struct
import sys

VERSION_OFFSET = 0x178C
OLD_VERSION = b'1.0.4'
HASH_APPENDED_OFFSET = 0x17

# 输入镜像 -> (输出文件名, 新版本字符串)
JOBS = [
    ('backup/patched104_v2.bin', 'backup/touchunlock_1.1.0.bin', b'1.1.0'),
    ('backup/patched104_v3.bin', 'backup/touchunlock_1.2.0.bin', b'1.2.0'),
]


def sha256_file(path):
    return hashlib.sha256(open(path, 'rb').read()).hexdigest()


def segment_layout(data):
    """返回 (段数据结束偏移, 段数据 XOR 校验和)。"""
    segment_count = data[1]
    offset = 24
    acc = 0xEF
    for _ in range(segment_count):
        _addr, size = struct.unpack('<II', data[offset:offset + 8])
        offset += 8
        for byte in data[offset:offset + size]:
            acc ^= byte
        offset += size
    return offset, acc


def trailer(data):
    """返回 (checksum 偏移, 哈希起始偏移)；无哈希时为 None。"""
    seg_end, _ = segment_layout(data)
    checksum_offset = seg_end + 3
    if data[HASH_APPENDED_OFFSET]:
        return checksum_offset, checksum_offset + 1
    return checksum_offset, None


def verify(data):
    """校验 checksum 与哈希是否自洽，返回 (是否通过, 说明)。"""
    checksum_offset, hash_offset = trailer(data)
    _, expected_checksum = segment_layout(data)
    if data[checksum_offset] != expected_checksum:
        return False, 'checksum 不自洽（文件 0x%02x，应为 0x%02x）' % (
            data[checksum_offset], expected_checksum)
    if hash_offset is not None:
        stored = data[hash_offset:hash_offset + 32]
        actual = hashlib.sha256(data[:hash_offset]).digest()
        if stored != actual:
            return False, '哈希不自洽（文件 %s，应为 %s）' % (
                stored.hex()[:16], actual.hex()[:16])
    return True, 'checksum 与哈希均自洽'


def patch(src, dst, new_version):
    data = bytearray(open(src, 'rb').read())

    current = bytes(data[VERSION_OFFSET:VERSION_OFFSET + len(OLD_VERSION)])
    if current != OLD_VERSION:
        print('  失败：偏移 0x%x 处是 %r，不是预期的 %r'
              % (VERSION_OFFSET, current, OLD_VERSION))
        return False

    if len(new_version) != len(OLD_VERSION):
        print('  失败：新版本串 %r 长度 %d，必须与原串等长（%d）'
              % (new_version, len(new_version), len(OLD_VERSION)))
        return False

    # 源镜像必须自洽，否则重算的基准不可信
    ok, reason = verify(data)
    if not ok:
        print('  失败：源镜像%s' % reason)
        return False
    print('  源镜像自检：%s' % reason)

    checksum_offset, hash_offset = trailer(data)
    old_checksum = data[checksum_offset]
    old_hash = bytes(data[hash_offset:hash_offset + 32]) if hash_offset else None

    # 1) 改版本字符串
    data[VERSION_OFFSET:VERSION_OFFSET + len(OLD_VERSION)] = new_version

    # 2) 重算 checksum
    _, new_checksum = segment_layout(data)
    data[checksum_offset] = new_checksum

    # 3) 重算哈希（覆盖范围含刚写好的 checksum）
    if hash_offset is not None:
        digest = hashlib.sha256(bytes(data[:hash_offset])).digest()
        data[hash_offset:hash_offset + 32] = digest

    # 4) 写出前自检
    ok, reason = verify(data)
    if not ok:
        print('  失败：写出前自检未通过 —— %s' % reason)
        return False

    open(dst, 'wb').write(bytes(data))

    # 5) 逐字节确认改动范围
    original = open(src, 'rb').read()
    result = open(dst, 'rb').read()
    if len(original) != len(result):
        print('  失败：文件大小变了')
        return False
    diff = [i for i in range(len(original)) if original[i] != result[i]]
    allowed = set(range(VERSION_OFFSET, VERSION_OFFSET + len(OLD_VERSION)))
    allowed.add(checksum_offset)
    if hash_offset is not None:
        allowed |= set(range(hash_offset, hash_offset + 32))
    if not set(diff) <= allowed:
        print('  失败：改动越界 %s' % [hex(i) for i in diff[:10]])
        return False

    print('  版本串 0x%x: %s -> %s' % (VERSION_OFFSET, OLD_VERSION.decode(), new_version.decode()))
    print('  checksum 0x%x: 0x%02x -> 0x%02x' % (checksum_offset, old_checksum, new_checksum))
    if hash_offset is not None:
        print('  哈希 0x%x: %s -> %s' % (hash_offset, old_hash.hex()[:16],
                                          bytes(data[hash_offset:hash_offset + 32]).hex()[:16]))
    print('  改动共 %d 字节，文件大小 %d（不变）' % (len(diff), len(result)))
    print('  SHA-256 %s' % sha256_file(dst))
    return True


def main():
    print('版本字符串偏移 0x%x，原值 %s' % (VERSION_OFFSET, OLD_VERSION.decode()))
    print()
    ok = True
    for src, dst, version in JOBS:
        print('=== %s -> %s ===' % (src, dst))
        print('  源 SHA-256 %s' % sha256_file(src))
        if not patch(src, dst, version):
            ok = False
        print()
    sys.exit(0 if ok else 1)


if __name__ == '__main__':
    main()
