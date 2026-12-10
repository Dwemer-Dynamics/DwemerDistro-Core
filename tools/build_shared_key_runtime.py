#!/usr/bin/env python3
"""Rebuild the reviewed shared key library from Git blobs and the verified prior bundle."""
import argparse
import gzip
import hashlib
import io
import json
from pathlib import Path
import subprocess
import tarfile

SOURCE = 'db15a14f6c28cf3c1235ed5989cfc07aa4f84251'
PREVIOUS = '804e501154de8353da50c05872700809499a0f31'
PREVIOUS_SHA256 = '17605cad8fb79b216d9854a0859924828657caa364d34d6a10a8a605aecdcf35'
# The one shared migration this revision adds: Ollama Cloud keys (provider ollama_cloud).
MIGRATION = 'Config/DBManager/SharedMigrations/Version20261210100001.php'


def build(repository, previous, output):
    """Keep the prior inventory, replacing code with canonical source bytes and appending the one new migration."""
    data = previous.read_bytes()
    if hashlib.sha256(data).hexdigest() != PREVIOUS_SHA256:
        raise ValueError('Previous bundle checksum does not match the reviewed release')
    with tarfile.open(fileobj=io.BytesIO(data), mode='r:gz') as archive:
        members = {item.name: item for item in archive if item.isfile()}
        metadata = json.loads(archive.extractfile(members['source.json']).read())
        if metadata['commit'] != PREVIOUS or metadata['code_only'] is not True:
            raise ValueError('Unexpected prior source metadata')
        files = {}
        for name, digest in metadata['files'].items():
            old = archive.extractfile(members[name]).read()
            if hashlib.sha256(old).hexdigest() != digest:
                raise ValueError('Previous inventory checksum mismatch: ' + name)
            files[name] = old if name == 'schema.sql' else subprocess.check_output(
                ['git', '-C', str(repository), 'show', SOURCE + ':' + name])
        # Only the reviewed migration may be new; any other shared migration change needs separate review.
        changed = subprocess.check_output(['git', '-C', str(repository), 'diff', '--name-status',
            PREVIOUS, SOURCE, '--', 'Config/DBManager/SharedMigrations'], text=True)
        if changed.split() != ['A', MIGRATION]:
            raise ValueError('Unexpected shared migration changes; the installer SQL needs separate review')
    files[MIGRATION] = subprocess.check_output(['git', '-C', str(repository), 'show', SOURCE + ':' + MIGRATION])
    # The installer replays schema.sql, which keeps only each constraint's final form: swap in the new migration's two
    # provider checks for the previous final pair and refuse anything else.
    added = [line.strip() + ';' for line in files[MIGRATION].decode().splitlines()
             if line.strip().startswith('ALTER TABLE api_keys ADD CONSTRAINT api_keys_provider_')]
    sql = files['schema.sql'].decode().split('\n')
    finals = [i for i, line in enumerate(sql) if line.startswith('ALTER TABLE api_keys ADD CONSTRAINT api_keys_provider_')]
    if len(added) != 2 or len(finals) != 2 or 'Version20261109100002.' not in sql[0]:
        raise ValueError('Unexpected installer SQL shape')
    for index, line in zip(finals, added):
        sql[index] = line
    sql[0] = sql[0].replace('Version20261109100002.', 'Version20261210100001.')
    files['schema.sql'] = '\n'.join(sql).encode()
    metadata['commit'] = SOURCE
    metadata['files'] = {name: hashlib.sha256(body).hexdigest() for name, body in sorted(files.items())}
    files['source.json'] = (json.dumps(metadata, indent=2, sort_keys=True) + '\n').encode()
    # Fixed metadata, order and gzip timestamp make independently rebuilt release bytes identical.
    with output.open('xb') as raw, gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0) as compressed:
        with tarfile.open(fileobj=compressed, mode='w', format=tarfile.USTAR_FORMAT) as archive:
            for name, body in sorted(files.items()):
                info = tarfile.TarInfo(name)
                info.mode = 0o644
                info.size = len(body)
                archive.addfile(info, io.BytesIO(body))
    print(json.dumps({'source_commit': SOURCE, 'sha256': hashlib.sha256(output.read_bytes()).hexdigest(),
                      'file_count': len(files), 'artifact': str(output)}))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('repository', type=Path)
    parser.add_argument('previous_bundle', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    build(args.repository, args.previous_bundle, args.output)
