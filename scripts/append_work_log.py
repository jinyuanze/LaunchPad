#!/usr/bin/env python3
"""Append one UTF-8 CSV record without replacing shared work history."""
import argparse
import csv
import fcntl
from datetime import datetime
from pathlib import Path
from zoneinfo import ZoneInfo

parser = argparse.ArgumentParser()
for field in ('task', 'status', 'files', 'work', 'validation', 'next'):
    parser.add_argument('--' + field, required=True)
parser.add_argument('--actor', default='Codex')
args = parser.parse_args()
path = Path(__file__).resolve().parents[1] / 'WORK_LOG.csv'
with path.open('r+', encoding='utf-8-sig', newline='') as stream:
    fcntl.flock(stream, fcntl.LOCK_EX)
    rows = list(csv.reader(stream))
    if not rows or any(len(row) != 9 for row in rows):
        raise SystemExit('日志列数异常，未写入')
    now = datetime.now(ZoneInfo('Asia/Shanghai'))
    prefix = now.strftime('%Y%m%d') + '-'
    used = {row[0] for row in rows[1:]}
    ordinal = 1
    while f'{prefix}{ordinal:03d}' in used:
        ordinal += 1
    stream.seek(0, 2)
    writer = csv.writer(stream, quoting=csv.QUOTE_ALL, lineterminator='\r\n')
    identifier = f'{prefix}{ordinal:03d}'
    writer.writerow([identifier, now.isoformat(timespec='seconds'), args.actor,
                     args.task, args.status, args.files, args.work,
                     args.validation, args.next])
    print(identifier)
