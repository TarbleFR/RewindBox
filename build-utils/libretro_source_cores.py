#!/usr/bin/env python3
"""Rebuild selected libretro cores from their pinned, patched source into an unchanged collection.

The cores RewindBox builds with its JIT interface (packages/libretro_internal_bridge/ios/Classes/
RewindBoxLibretroJit.h) are compiled here from the source each pin names (native/<core>/source.json: archive or
git revision, SHA-256 of the archive, of the patch and of the ABI header), in the way
.github/diagnostics/ppsspp497/build.py rebuilt PPSSPP: the base collection is authenticated file by file, only the
rebuilt core's framework binary, its identity record and the licence notice change, every other file stays byte
for byte, and identity.json is rewritten with the new file list.

Kept outside build-utils/libretro/ (the inputs of the retained libretro cores component), so that adding a source
core never changes what an earlier delivery retained; a manifest that adopts the new collection names these
inputs (this script, native/<core>/) itself.

    python3 build-utils/libretro_source_cores.py --base DIR --output DIR --work DIR --cores azahar[,beetle_psx_hw...]
    python3 build-utils/libretro_source_cores.py --base-bundle DIR --manifest build-utils/delivery/N.json ...

--base-bundle takes what actions/download-artifact gives for a delivery's republished libretro component
(RewindBox-Build<N>-<sha>-attempt<A>-component-libretro: original.zip and republication.json); both must name the
archive the manifest retains (components.libretro.origin: bytes and SHA-256), which is then unpacked as the base.

A pin may also name files to take from another repository at a pinned revision before its patch applies
(importFiles: each file's SHA-256 is checked), the directory make runs in (build.directory), and the time its
build records (sourceDateEpoch, exported as SOURCE_DATE_EPOCH, so that a rebuild of the same pin gives the same
binary).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tarfile
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'build-utils/libretro'))
import build_cores as package  # noqa: E402  (Mach-O, exports and dependency checks shared with the buildbot route)

PINS = {
    'azahar': ROOT / 'native/azahar/source.json',
    # One source, two cores (native/beetle-psx/source.json "cores"): each is built in its own tree.
    'mednafen_psx_hw': ROOT / 'native/beetle-psx/source.json',
    'mednafen_psx': ROOT / 'native/beetle-psx/source.json',
    'desmume': ROOT / 'native/desmume/source.json',
    'ppsspp': ROOT / 'native/ppsspp/source.json',
    'mupen64plus_next': ROOT / 'native/mupen64plus-next/source.json',
}
BUILDBOT_LINE = 'other cores retain their buildbot identity.'


def load_pin(name: str) -> dict:
    """The pin of one core: a single-core pin as written, or the shared fields of a multi-core pin with its entry."""
    pin = json.loads(PINS[name].read_text())
    variants = pin.pop('cores', None)
    pin.pop('buildCommands', None)  # documentation of the commands this script runs
    if variants is None:
        if pin['core'] != name:
            raise SystemExit(f'{PINS[name]} pins {pin["core"]}, not {name}')
        return pin
    matches = [variant for variant in variants if variant['core'] == name]
    if len(matches) != 1:
        raise SystemExit(f'{PINS[name]} has {len(matches)} entries for {name}')
    return {**pin, **matches[0]}


def digest(path: Path) -> str:
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def run(args, cwd=None, env=None, log=None):
    print('+ ' + ' '.join(str(a) for a in args), flush=True)
    if log is None:
        subprocess.run([str(a) for a in args], cwd=cwd, env=env, check=True)
        return
    with open(log, 'a', encoding='utf-8') as stream:
        try:
            subprocess.run([str(a) for a in args], cwd=cwd, env=env, check=True, stdout=stream,
                           stderr=subprocess.STDOUT)
        except subprocess.CalledProcessError:
            text = Path(log).read_text(encoding='utf-8', errors='replace')
            errors = [line for line in text.splitlines()
                      if 'error:' in line or 'Error ' in line or 'Undefined symbols' in line]
            print('\n'.join(errors[-150:]), flush=True)
            print(text[-20000:], flush=True)
            raise


def verify_base(base: Path) -> dict:
    identity = json.loads((base / 'identity.json').read_text())
    listed = set(identity['files'])
    present = {p.relative_to(base).as_posix() for p in base.rglob('*') if p.is_file()} - {'identity.json'}
    if listed != present:
        raise SystemExit(f'base file list differs from identity.json: {sorted(listed ^ present)[:10]}')
    for name, sha in identity['files'].items():
        if digest(base / name) != sha:
            raise SystemExit('base file differs from identity.json: ' + name)
    print(f'Base collection authenticated: {len(identity["cores"])} cores, {len(listed)} files', flush=True)
    return identity


def unpack_republished(bundle: Path, manifest: Path, work: Path) -> tuple[Path, dict]:
    spec = json.loads(manifest.read_text())['components']['libretro']
    origin = spec['origin']
    members = sorted(p.name for p in bundle.iterdir())
    if members != ['original.zip', 'republication.json']:
        raise SystemExit(f'unexpected republished bundle members: {members}')
    record = json.loads((bundle / 'republication.json').read_text())
    archive = bundle / 'original.zip'
    original = record.get('original') or {}
    if (record.get('schema') != 1 or record.get('kind') != 'libretro' or original.get('artifact') != origin['artifact']
            or original.get('sha256') != origin['sha256'] or record.get('contentSHA256') != origin['sha256']
            or archive.stat().st_size != origin['bytes'] or digest(archive) != origin['sha256']):
        raise SystemExit('the republished bundle is not the libretro archive ' + manifest.name + ' retains')
    target = work / 'base'
    if target.exists():
        shutil.rmtree(target)
    with zipfile.ZipFile(archive) as content:
        for member in content.infolist():
            name = Path(member.filename)
            if name.is_absolute() or '..' in name.parts or (member.external_attr >> 16) & 0o170000 == 0o120000:
                raise SystemExit('unsafe member in the retained archive: ' + member.filename)
        content.extractall(target)
    print(f'Retained archive {origin["artifact"]} ({origin["sha256"]}) unpacked from the republished bundle', flush=True)
    named = manifest.relative_to(ROOT).as_posix() if manifest.is_relative_to(ROOT) else str(manifest)
    return target, dict(manifest=named, origin=origin,
                        republished=spec.get('republished'))


def fetch_archive(spec: dict, work: Path) -> Path:
    work.mkdir(parents=True, exist_ok=True)
    archive = work / Path(spec['url']).name
    if not archive.exists():
        request = urllib.request.Request(spec['url'], headers={'User-Agent': 'RewindBox-core-build'})
        with urllib.request.urlopen(request, timeout=600) as response, open(archive, 'wb') as out:
            shutil.copyfileobj(response, out)
    if digest(archive) != spec['sha256'] or archive.stat().st_size != spec['bytes']:
        raise SystemExit('source archive hash or size differs: ' + spec['url'])
    with tarfile.open(archive) as tar:
        for member in tar.getmembers():
            name = Path(member.name)
            if name.is_absolute() or '..' in name.parts or (member.issym() and Path(member.linkname).is_absolute()):
                raise SystemExit('unsafe member in source archive: ' + member.name)
        tar.extractall(work, filter='tar') if sys.version_info >= (3, 12) else tar.extractall(work)
    return work / spec['root']


def fetch_git(spec: dict, work: Path) -> Path:
    """A shallow checkout of exactly the pinned commit (fetched by its id, which GitHub serves for any reachable
    commit); the id authenticates the tree."""
    target = work / spec['root']
    submodules = spec.get('submodules') or {}
    if not target.exists():
        work.mkdir(parents=True, exist_ok=True)
        run(['git', 'init', '-q', target])
        run(['git', '-C', target, 'fetch', '-q', '--depth', '1', spec['url'], spec['revision']])
        run(['git', '-C', target, '-c', 'advice.detachedHead=false', 'checkout', '-q', 'FETCH_HEAD'])
        if submodules:
            run(['git', '-C', target, 'submodule', 'update', '--init', '--depth', '1', '--', *submodules])
    for sub_path, expected in submodules.items():
        got = subprocess.check_output(['git', '-C', str(target / sub_path), 'rev-parse', 'HEAD'], text=True).strip()
        if got != expected:
            raise SystemExit(f'submodule {sub_path} revision {got} differs from the pin {expected}')
    return target


def import_files(pin: dict, source: Path, work: Path) -> None:
    """Files of another repository at its pinned revision, copied to the same paths of the tree before the patch
    applies (importFiles: sourceGit and the SHA-256 of each file); none may already be in the tree."""
    spec = pin.get('importFiles')
    if not spec:
        return
    donor = fetch_git(spec['sourceGit'], work)
    commit = subprocess.check_output(['git', '-C', str(donor), 'rev-parse', 'HEAD'], text=True).strip()
    if commit != spec['sourceGit']['revision']:
        raise SystemExit(f'imported revision {commit} differs from the pin {spec["sourceGit"]["revision"]}')
    for path, sha in spec['files'].items():
        if digest(donor / path) != sha:
            raise SystemExit(f'{path} of {spec["sourceGit"]["url"]} differs from its pin')
        target = source / path
        if target.exists():
            raise SystemExit('the source tree already has ' + path)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(donor / path, target)


def build_env(pin: dict, unset=()) -> dict:
    env = dict(os.environ)
    for name in unset:
        env.pop(name, None)
    if 'sourceDateEpoch' in pin:
        env['SOURCE_DATE_EPOCH'] = str(int(pin['sourceDateEpoch']))
    return env


def prepare_source(pin: dict, work: Path) -> Path:
    if digest(ROOT / pin['patch']) != pin['patchSHA256']:
        raise SystemExit('patch hash differs from its pin: ' + pin['patch'])
    if digest(ROOT / pin['abiHeader']) != pin['abiHeaderSHA256']:
        raise SystemExit('ABI header hash differs from its pin: ' + pin['abiHeader'])
    if 'sourceArchive' in pin:
        source = fetch_archive(pin['sourceArchive'], work)
        commit = (source / 'GIT-COMMIT').read_text().strip()
    else:
        source = fetch_git(pin['sourceGit'], work)
        commit = subprocess.check_output(['git', '-C', str(source), 'rev-parse', 'HEAD'], text=True).strip()
    if commit != pin['revision']:
        raise SystemExit(f'source revision {commit} differs from the pin {pin["revision"]}')
    for path, sha in pin.get('originalFilesSHA256', {}).items():
        if digest(source / path) != sha:
            raise SystemExit(f'{path} differs from the file the patch was written for')
    import_files(pin, source, work)
    run(['git', 'apply', '--check', ROOT / pin['patch']], cwd=source)
    run(['git', 'apply', ROOT / pin['patch']], cwd=source)
    in_tree = source / pin['abiHeaderInTree']
    if pin.get('abiHeaderCopied'):
        # A patch that does not carry the header itself includes it from this path.
        if in_tree.exists():
            raise SystemExit('the patched tree already has ' + pin['abiHeaderInTree'])
        in_tree.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / pin['abiHeader'], in_tree)
    if digest(in_tree) != pin['abiHeaderSHA256']:
        raise SystemExit('the patched tree does not carry the pinned ABI header: ' + pin['abiHeaderInTree'])
    return source


def build_cmake(pin: dict, source: Path, work: Path) -> Path:
    spec = pin['build']
    log = work / f'{pin["core"]}-build.log'
    env = build_env(pin, spec.get('configureUnsetEnv', []))
    build = source / 'build/ios-arm64'
    run(['cmake', '-S', source, '-B', build, *spec['configure']], env=env, log=log)
    jobs = subprocess.check_output(['sysctl', '-n', 'hw.ncpu'], text=True).strip()
    run(['cmake', '--build', build, '--target', spec['target'], '--config', spec['config'], '--parallel', jobs],
        env=env, log=log)
    binary = build / spec['output']
    run(['strip', *spec.get('strip', []), binary])
    return binary


def build_make(pin: dict, source: Path, work: Path) -> Path:
    spec = pin['build']
    log = work / f'{pin["core"]}-build.log'
    jobs = subprocess.check_output(['sysctl', '-n', 'hw.ncpu'], text=True).strip()
    # make runs in build.directory of the tree (its root by default); output is relative to the root
    run(['make', '-C', source / spec.get('directory', '.'), '-f', spec.get('makefile', 'Makefile'), f'-j{jobs}',
         *spec['make']], env=build_env(pin), log=log)
    binary = source / spec['output']
    run(['strip', *spec.get('strip', []), binary])
    return binary


BUILDERS = {'cmake': build_cmake, 'make': build_make}


def check_binary(pin: dict, binary: Path) -> dict:
    data = binary.read_bytes()
    info = package.macho(data)
    if info['fileType'] != 6 or info['platform'] != package.PLATFORM_IOS or info['minimumOS'] is None:
        raise SystemExit(f'{pin["core"]} is not an iOS ARM64 dylib: {info}')
    maximum = package.version_tuple(package.MANIFEST['maximumCoreMinimumOS'])
    if package.version_tuple(info['minimumOS']) > maximum:
        raise SystemExit(f'{pin["core"]} minimum iOS {info["minimumOS"]} is newer than the app allows')
    package.check_dependencies(pin['core'], info)
    exports = package.exported_symbols(binary)
    missing = (set(package.REQUIRED_EXPORTS) | set(pin.get('expectedExports', []))) - exports
    if missing:
        raise SystemExit(f'{pin["core"]} lacks exports: {sorted(missing)}')
    for text in pin.get('expectedStrings', []):
        if text.encode() not in data:
            raise SystemExit(f'{pin["core"]} lacks the expected string {text!r}')
    undefined = set(subprocess.check_output(['xcrun', 'nm', '-u', binary], text=True).split())
    forbidden = sorted(set(pin.get('forbiddenImports', [])) & undefined)
    if forbidden:
        raise SystemExit(f'{pin["core"]} imports forbidden symbols: {forbidden}')
    return info


def install(pin: dict, binary: Path, info: dict, identity: dict, output: Path, source: Path) -> set[str]:
    framework = pin['framework']
    relative = f'Frameworks/{framework}.framework/{framework}'
    target = output / relative
    if not target.is_file():
        raise SystemExit('the base collection has no ' + relative)
    shutil.copy2(binary, target)
    target.chmod(0o755)
    changed = {relative, 'Libretro-Licenses/LIBRETRO_CORES.txt'}
    # The framework's MinimumOSVersion is the binary's, as build_cores.py writes it.
    plist_path = output / f'Frameworks/{framework}.framework/Info.plist'
    plist = plistlib.loads(plist_path.read_bytes())
    if plist.get('MinimumOSVersion') != info['minimumOS']:
        plist['MinimumOSVersion'] = info['minimumOS']
        plist_path.write_bytes(plistlib.dumps(plist))
        changed.add(plist_path.relative_to(output).as_posix())
    record = next(core for core in identity['cores'] if core['id'] == pin['core'])
    original = dict(record)
    # What described the downloaded binary (its archive, HTTP headers, compiled-out JIT) no longer applies.
    for key in ('archive', 'archiveSha256', 'url', 'thinnedFromFat', 'iosJitCompiledOut', 'lastModified', 'etag'):
        record.pop(key, None)
    if 'sourceCommit' in record:
        record['sourceCommit'] = pin['revision']
    if 'version' in pin:
        record['version'] = pin['version']
    if 'identityLicense' in pin:
        record['license'] = pin['identityLicense']
    record.update(
        sha256=digest(target), bytes=target.stat().st_size, minimumOS=info['minimumOS'],
        dependencies=info['dependencies'], installName=info['id'], compiled=True,
        source=pin['upstream'] + '/tree/' + pin['revision'], sourceRevision=pin['revision'],
        sourcePatch=pin['patch'], sourcePatchSha256=pin['patchSHA256'], jitInterface=1,
        jitArenaBytes=pin['jitArenaBytes'],
    )
    if 'sourceArchive' in pin:
        record.update(sourceArchive=pin['sourceArchive']['url'], sourceArchiveSha256=pin['sourceArchive']['sha256'])
    identity.setdefault('sourceCores', {})[pin['core']] = {
        'pin': pin, 'originalCore': original, 'compiledCoreSHA256': record['sha256'],
        'xcode': subprocess.check_output(['xcodebuild', '-version'], text=True).strip(),
    }
    notices = output / 'Libretro-Licenses/LIBRETRO_CORES.txt'
    # Lines of the base notice that described the replaced binary, each found by its exact prefix: the core's own
    # line of the list, then those its pin names.
    lines = notices.read_text().split('\n')
    own = {f'- {pin["core"]}: ': f'- {pin["core"]}: {pin["noticeLicense"]} - {pin["upstream"]}/tree/{pin["revision"]} '
                                 f'- sha256 {{sha256}}'}
    for prefix, replacement in {**own, **pin.get('noticeLines', {})}.items():
        hits = [index for index, line in enumerate(lines) if line.startswith(prefix)]
        if len(hits) != 1:
            raise SystemExit(f'{pin["core"]}: notice prefix {prefix!r} matches {len(hits)} lines, not one')
        lines[hits[0]] = replacement.replace('{sha256}', record['sha256'])
    notices.write_text('\n'.join(lines))
    origin = pin['sourceArchive']['url'] if 'sourceArchive' in pin else pin['sourceGit']['url'] + ' ' + pin['revision']
    notices.write_text(notices.read_text() + (
        f'\n{pin["core"]} is built by RewindBox from {record["source"]} ({origin}) with '
        f'the modifications in {pin["patch"]} (RewindBox JIT interface, RewindBoxLibretroJit.h): {pin["license"]}.\n'))
    # License texts of the libraries the build adds (none of them is in the base collection).
    for entry in pin.get('licenseFiles', []):
        target_text = output / entry['to']
        if not target_text.parent.samefile(output / 'Libretro-Licenses'):
            raise SystemExit('license files go to Libretro-Licenses/: ' + entry['to'])
        if target_text.exists() and target_text.read_bytes() != (source / entry['from']).read_bytes():
            raise SystemExit('another text already has the name ' + entry['to'])
        shutil.copy2(source / entry['from'], target_text)
        changed.add(entry['to'])
    changed |= install_system_assets(pin, identity, output, source)
    return changed


def install_system_assets(pin: dict, identity: dict, output: Path, source: Path) -> set[str]:
    """Refresh a core's LibretroSystem/<name> directory from its pinned source tree when the pin declares systemAssets."""
    spec = pin.get('systemAssets')
    if not spec:
        return set()
    target_dir = (output / spec['targetDir']).resolve()
    system_root = (output / 'LibretroSystem').resolve()
    if target_dir.parent != system_root or not target_dir.is_dir():
        raise SystemExit('system assets must replace an existing LibretroSystem/<name> directory: ' + spec['targetDir'])
    old_files = {p.relative_to(output).as_posix() for p in target_dir.rglob('*') if p.is_file()}
    src_dir = (source / spec['sourceDir']).resolve()
    if not src_dir.is_dir():
        raise SystemExit('missing system assets source directory: ' + spec['sourceDir'])
    exclude = set(spec.get('excludeDirs', []))
    shutil.rmtree(target_dir)
    target_dir.mkdir(parents=True, exist_ok=True)
    for item in sorted(src_dir.rglob('*')):
        rel = item.relative_to(src_dir)
        if rel.parts and rel.parts[0] in exclude:
            continue
        if item.is_symlink():
            raise SystemExit('symlink in system assets: ' + rel.as_posix())
        if item.is_file():
            dst = target_dir / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(item, dst)
    for dst_rel, src_rel in spec.get('extraFiles', {}).items():
        src_file = source / src_rel
        if not src_file.is_file():
            raise SystemExit('missing system asset extra file: ' + src_rel)
        dst = target_dir / dst_rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src_file, dst)
    for req in spec.get('requiredFiles', []):
        if not (target_dir / req).is_file():
            raise SystemExit('missing required system asset: ' + req)
    new_files = {p.relative_to(output).as_posix() for p in target_dir.rglob('*') if p.is_file()}
    for entry in identity.get('systemAssets', []):
        if entry.get('name') == spec['name']:
            for key in ('archiveSha256', 'lastModified', 'etag'):
                entry.pop(key, None)
            entry.update(
                url=pin['upstream'] + '/tree/' + pin['revision'] + '/' + spec['sourceDir'],
                sourceRevision=pin['revision'],
                fileCount=len(new_files),
            )
            break
    return old_files | new_files


def note_rebuilt(output: Path, names: list[str]) -> None:
    """The notice's sentence on which cores keep their buildbot identity names the cores rebuilt here."""
    notices = output / 'Libretro-Licenses/LIBRETRO_CORES.txt'
    lines = notices.read_text().split('\n')
    hits = [index for index, line in enumerate(lines) if line.endswith(BUILDBOT_LINE)]
    if len(hits) != 1:
        raise SystemExit(f'the notice has {len(hits)} lines ending with {BUILDBOT_LINE!r}, not one')
    listed = names[0] if len(names) == 1 else ', '.join(names[:-1]) + ' and ' + names[-1]
    lines[hits[0]] = (f'{listed} {"is" if len(names) == 1 else "are"} built by RewindBox from '
                      f'{"its" if len(names) == 1 else "their"} official source with the JIT '
                      f'{"patch" if len(names) == 1 else "patches"} named at the end; {BUILDBOT_LINE}')
    notices.write_text('\n'.join(lines))


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    base_source = parser.add_mutually_exclusive_group(required=True)
    base_source.add_argument('--base', help='an unpacked collection, identity.json at its root')
    base_source.add_argument('--base-bundle', help="a delivery's republished libretro component (with --manifest)")
    parser.add_argument('--manifest', help='the delivery manifest whose retained libretro archive the bundle holds')
    parser.add_argument('--output', required=True)
    parser.add_argument('--work', required=True)
    parser.add_argument('--cores', required=True, help='comma-separated core ids among: ' + ', '.join(PINS))
    args = parser.parse_args(argv)
    output, work = Path(args.output).resolve(), Path(args.work).resolve()
    names = [name for name in args.cores.split(',') if name]
    unknown = sorted(set(names) - set(PINS))
    if unknown:
        raise SystemExit('unknown source cores: ' + ', '.join(unknown))
    if output.exists():
        raise SystemExit('output already exists; use a fresh directory')
    work.mkdir(parents=True, exist_ok=True)
    retained = None
    if args.base_bundle:
        if not args.manifest:
            raise SystemExit('--base-bundle needs --manifest')
        base, retained = unpack_republished(Path(args.base_bundle).resolve(), Path(args.manifest).resolve(), work)
    else:
        base = Path(args.base).resolve()
    identity = verify_base(base)
    if retained is not None:
        identity['sourceCoresBase'] = retained
    before = dict(identity['files'])
    shutil.copytree(base, output)
    changed: set[str] = set()
    for name in names:
        pin = load_pin(name)
        source = prepare_source(pin, work / name)
        builder = BUILDERS.get(pin['build']['kind'])
        if builder is None:
            raise SystemExit(f'{name}: unknown build kind {pin["build"]["kind"]}')
        binary = builder(pin, source, work / name)
        info = check_binary(pin, binary)
        changed |= install(pin, binary, info, identity, output, source)
        print(f'{name}: compiled {digest(binary)} ({binary.stat().st_size} bytes, minimum iOS {info["minimumOS"]})',
              flush=True)
    note_rebuilt(output, names)
    for name, sha in before.items():
        if name not in changed and digest(output / name) != sha:
            raise SystemExit('a file outside the rebuilt cores changed: ' + name)
    identity['host_commit'] = os.environ.get('GITHUB_SHA', 'local')
    identity['files'] = {p.relative_to(output).as_posix(): digest(p) for p in sorted(output.rglob('*'))
                         if p.is_file() and p.name != 'identity.json'}
    (output / 'identity.json').write_text(json.dumps(identity, indent=2) + '\n')
    print(f'Rebuilt {", ".join(names)} from source; {len(set(before) - changed)} other files unchanged.', flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
