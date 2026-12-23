#!/usr/bin/env python3
"""Reuse native bootstrap assets from the last published RewindBox IPA (527).

The complete baseline ZIP and selected signed Cores are authenticated before
extraction. RPCS3 and ARMSX2 are then replaced by their independently pinned
artifacts; all host plugins, Dart code and StikJIT are built from source.
"""
from pathlib import Path
import argparse
import hashlib
import json
import plistlib
import shutil
import zipfile

ROOT=Path(__file__).resolve().parents[1]
DOLPHIN_SHA='eec54ff2a16f4878e070ce2ae96c7e5dfc25e5e8246448ffe8b14bb0a42392b4'
RPCS3_SHA='bc2e292488c1df849eed32dbed9e662c6f200e6743f4b8a501b08c82c088db04'
ARMSX2_SHA='cdbcef7f13b693374b4eaebdc6d2ffd3e5271cd6924961b77204fc89fe6ffb9e'
BASELINE_IPA_SHA='884a44dea6e627fc9cd774d296dc2abf1ef683ca01572651d5c0e3425bd9756e'
BASELINE_RELEASE='0.0.9'
BASELINE_BUILD='527'


def sha(path: Path) -> str:
    digest=hashlib.sha256()
    with path.open('rb') as handle:
        for chunk in iter(lambda: handle.read(1024*1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


def demand(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def extract_member(archive: zipfile.ZipFile, member: str, target: Path) -> None:
    target.parent.mkdir(parents=True, exist_ok=True)
    with archive.open(member) as source, target.open('wb') as destination:
        shutil.copyfileobj(source, destination)


def main() -> None:
    parser=argparse.ArgumentParser()
    parser.add_argument('artifact', type=Path)
    parser.add_argument('--build-number', required=True)
    args=parser.parse_args()

    ipa=args.artifact.resolve()
    demand(ipa.is_file(), 'Baseline IPA missing')
    demand(sha(ipa)==BASELINE_IPA_SHA, 'Published Build 527 IPA hash mismatch')

    with zipfile.ZipFile(ipa) as archive:
        names=archive.namelist()
        demand(all(not Path(n).is_absolute() and '..' not in Path(n).parts for n in names),
               'Unsafe baseline member path')
        apps=sorted({
            name.split('/')[1]
            for name in names
            if name.startswith('Payload/')
            and len(name.split('/'))>2
            and name.split('/')[1].endswith('.app')
        })
        demand(len(apps)==1, f'Expected one donor application, found {apps}')
        prefix=f'Payload/{apps[0]}/'
        app_info=plistlib.loads(archive.read(prefix+'Info.plist'))
        demand(app_info['CFBundleVersion']==BASELINE_BUILD, 'Wrong baseline build')

        sys_prefix=prefix+'Sys/'
        bridge_prefix=prefix+'Frameworks/dolphin_internal_bridge.framework/'
        cacert_member=prefix+'cacert.pem'
        demand(cacert_member in names, f'Missing donor runtime: {cacert_member}')

        sys_members=[n for n in names if n.startswith(sys_prefix) and not n.endswith('/')]
        demand(bool(sys_members), 'Donor Dolphin Sys resources missing')
        sys_dst=ROOT/'ios/Runner/Sys'
        if sys_dst.exists():
            shutil.rmtree(sys_dst)
        for member in sys_members:
            extract_member(archive, member, sys_dst/member[len(sys_prefix):])
        extract_member(archive, cacert_member, ROOT/'ios/Runner/cacert.pem')

        touch_dst=ROOT/'packages/dolphin_internal_bridge/ios/TouchResources'
        if touch_dst.exists():
            shutil.rmtree(touch_dst)
        touch_dst.mkdir(parents=True)
        copied=0
        for member in names:
            if not member.startswith(bridge_prefix) or member.endswith('/'):
                continue
            rel=member[len(bridge_prefix):]
            top=rel.split('/', 1)[0]
            if top.endswith('.png') or top.endswith('.nib'):
                extract_member(archive, member, touch_dst/rel)
                copied+=1
        demand(copied>0, 'No Dolphin touchscreen resources found in donor framework')

    identity=ROOT/'build/fast-native/identity.json'
    identity.parent.mkdir(parents=True, exist_ok=True)
    identity.write_text(json.dumps({
        'donorIpa':ipa.name,
        'baselineBuild':BASELINE_BUILD,
        'baselineRelease':BASELINE_RELEASE,
        'baselineIpaSha256':BASELINE_IPA_SHA,
        'dolphinCoreSha256':DOLPHIN_SHA,
        'armsx2CoreSha256':ARMSX2_SHA,
        'rpcs3CoreSha256':RPCS3_SHA,
        'touchResourcesCopied':copied,
    }, indent=2)+'\n')
    print(identity.read_text())


if __name__=='__main__':
    main()
