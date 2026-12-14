#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
"""Build and audit a two-entry FWPKG with the pinned vendor packer."""

import argparse
from binascii import crc_hqx
from hashlib import sha256
import json
import os
from pathlib import Path
import shutil
import struct
import sys

root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('build_root', type=Path, help='FBB_BUILD_ROOT_PATH for the WS63 build')
parser.add_argument('output', type=Path)
args = parser.parse_args()
sdk = Path(os.environ.get('FBB_SDK_DIR', root / 'dependencies/sdk/ws63-1.10.108-e5358b13/src'))
sys.dont_write_bytecode = True
sys.path.insert(0, str(sdk / 'tools/pkg'))
from packet_create import packet_bin

acore = args.build_root / 'output/ws63/acore'
target = acore / 'ws63-liteos-app'
config = (target / 'mconfig.h').read_text().splitlines()
for feature in ('WS63_UNIFIED_APP', 'WS63_TIMING_SUITE', 'WS63_FACTORY_TX_ALIGNMENT'):
    if f'#define CONFIG_{feature} 1' not in config:
        sys.exit(f'Build does not enable CONFIG_{feature}')
for feature in ('SAMPLE_ENABLE', 'ENABLE_PRODUCTS_SAMPLE'):
    if any(line.startswith(f'#define CONFIG_{feature} ') for line in config):
        sys.exit(f'Unexpected automatic samples: CONFIG_{feature}')

app = target / 'ws63-liteos-app-sign.bin'
loader = acore / 'boot_bin/root_loaderboot_sign.bin'
# Addresses and descriptor types from vendor tools/pkg/chip_packet/ws63/packet.py.
# This package targets the SDK108 default application partition; verify against the
# actual device's partition table before flashing a board.
partition = json.loads(
    (sdk / 'build/config/target_config/ws63/param_sector/param_sector.json').read_text()
)
(app_entry,) = [row for row in partition['Partition_Tbl']['param_info'] if int(row[0], 0) == 0x20]
app_offset, app_capacity = (int(v, 0) for v in app_entry[1:])
if app_offset != 0x30000 or not 0 < app.stat().st_size <= app_capacity:
    sys.exit('Signed application does not fit the default WS63 APP partition')
entries = [(loader, 0, 0x200000, 0), (app, 0x230000, app.stat().st_size, 1)]
args.output.mkdir(parents=True, exist_ok=True)
package = args.output / 'ws63-nearlink.fwpkg'
packet_bin(str(package), [f'{p}|{addr:#x}|{size:#x}|{kind}' for p, addr, size, kind in entries])
blob = package.read_bytes()
header = struct.Struct('<IHHI')
entry = struct.Struct('<32sIIIII')
magic, checksum, count, total = header.unpack_from(blob)
offset = header.size + entry.size * len(entries)
if (magic, checksum, count, total) != (0xEFBEADDF, crc_hqx(blob[6:offset], 0), 2, len(blob)):
    sys.exit('Invalid FWPKG header')
for index, (path, addr, erase_size, kind) in enumerate(entries):
    data = path.read_bytes()
    got = entry.unpack_from(blob, header.size + index * entry.size)
    name = path.name.encode('ascii').ljust(32, b'\0')
    if got != (name, offset, len(data), addr, erase_size, kind):
        sys.exit(f'Unexpected FWPKG directory entry at {index}: {got}')
    if blob[offset : offset + len(data)] != data:
        sys.exit(f'Payload mismatch for {path.name}')
    offset += len(data)
    if blob[offset : offset + 16] != bytes(16):
        sys.exit(f'Invalid padding after {path.name}')
    offset += 16
    print(
        f'{path.name} type={kind} addr={addr:#x} size={len(data)} sha256={sha256(data).hexdigest()}'
    )
if offset != len(blob):
    sys.exit('Unexpected trailing payload')
shutil.copyfile(app, args.output / app.name)
print(f'{package} size={len(blob)} sha256={sha256(blob).hexdigest()}')
