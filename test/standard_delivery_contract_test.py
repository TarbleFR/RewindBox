#!/usr/bin/env python3
"""Offline contract of the standard delivery recipe (no network, no build; runs on Linux).

Checks the build manifests (schema, base receipts and proof files, component pins, recipient,
images, tests), the static workflow (only standard_delivery.py operations, no build-number literal,
constant job names, checkout then materialize in every job, tests awaited before the identity is
embedded and before anything is encrypted, the delivered 610 application steps kept unchanged),
the effective-tree replay and restoration (synthetic repositories and the real 611 history), the
reuse guard, the republication of retained archives and the trigger-commit evaluation.

In CI (BUILD_NUMBER set) the manifest of that build must be frozen; locally a draft manifest is
checked for everything a draft carries and the pending RPCS3 Core pin is reported as pending.
"""
from __future__ import annotations

import ast
import contextlib
import copy
from functools import lru_cache
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / '.github/diagnostics'))

import standard_delivery as sd  # noqa: E402
import retained_components as retained  # noqa: E402
import libretro_source_collections as source_collections  # noqa: E402
import rpcs3_core_component as rpcs3  # noqa: E402

try:
    import yaml
except ImportError:  # PyYAML is optional: the recipe parses its own workflow without it.
    yaml = None

WORKFLOW = ROOT / sd.WORKFLOW
WORKFLOW610 = ROOT / '.github/workflows/rewind610-delivery.yml'
CI_BUILD = os.environ.get('BUILD_NUMBER')
REPO = sd.Repo(ROOT)
B06888A9 = 'b06888a98dad1e8cb96cb4eaa929250da471cc14'
REVIEWED_RA = '6f4244a006cb1a445feb199f77980e178b3171b7'
GAME_BOX = 'cdba032126fff1b583b4a7cd2e75847f0ff851a4'
# Application steps of the delivered 610 workflow that the standard workflow keeps byte-identical.
UNCHANGED_610_STEPS = (
    'Set up Flutter 3.47.2', 'Resolve locked Dart dependencies',
    'Prepare lightweight build tools', 'Generate iOS host',
    'Build canonical StikJIT from pinned sources for iOS 18 26 and 27', 'Install verified cached StikJIT interfaces',
    'Prepare emulator build definitions', 'Configure release host',
    'Align application and extension versions to the pubspec version',
    'Compile Release device binary with measured AOT and Xcode phases',
    'Embed NeoPlay source identity and dependency acknowledgements', 'Embed verified RPCS3 Core and signing metadata',
    'Embed lazy-loaded ARMSX2 Core framework', 'Embed lazy-loaded libretro cores, MoltenVK and system assets',
    'Embed legal, license and source notices', 'Embed verified MeloNX runtime and actual build-source notices',
    'Embed the standalone MeloNX MoltenVK with its provenance and Apache-2.0 notice',
    'Verify actual packaged MeloNX exports, helper identity and native notices',
    'Finalize observed timings and artifact identity', 'Prepare encrypted delivery and evidence',
    'Prepare bounded encrypted transport pieces',
    'Upload encrypted transport piece 1 of 4', 'Upload encrypted transport piece 2 of 4',
    'Upload encrypted transport piece 3 of 4', 'Upload encrypted transport piece 4 of 4',
    'Collect diagnostic evidence', 'Upload diagnostics', 'Remove temporary secrets',
)
# Test-job steps of the fresh 610 jobs (git object 6d17e6d) kept identical.
UNCHANGED_TEST_STEPS = ('Set up Flutter3.47.2', 'Resolve exact workspace lock', 'Select targeted Xcode16.4 and Swift6',
                        'Prepare real Flutter iOS headers and simulator project tool')
RUN_STEPS = {'flutter': 'Run source contracts and Flutter behavior',
             'native': 'Run actual Xcode16.4 tests and host compilation'}
PIL_IMPORT = re.compile(r'^\s*(?:from PIL\b|import PIL\b)', re.M)
# The two changes to the delivered 610 Flutter setup steps (test jobs and application). The action is pinned to the
# commit its v2 tag named on 12 Nov 2026, and its pub cache is off: that cache's key always appends
# hashFiles('**/pubspec.lock') over the whole checkout, which did not finish within GitHub's 120 s limit on a loaded
# macOS runner (run 43322868775, native job). Exactly these two changes are accepted; anything else still fails.
FLUTTER_STEPS = ('Set up Flutter3.47.2', 'Set up Flutter 3.47.2')
FLUTTER_ACTION_PIN = 'subosito/flutter-action@1a449444c387b1966244ae4d4f8c696479add0b2'


def flutter_step_as_delivered(step_value):
    if step_value.get('name') not in FLUTTER_STEPS:
        return step_value
    if step_value.get('uses') != FLUTTER_ACTION_PIN:
        raise AssertionError(f"{step_value.get('name')}: the Flutter action is not the pinned commit: "
                             f"{step_value.get('uses')}")
    if step_value.get('with', {}).get('pub-cache') is not False:
        raise AssertionError(f"{step_value.get('name')}: the pub cache (workspace-wide hashFiles) is not off")
    return dict(step_value, uses='subosito/flutter-action@v2',
                **{'with': {k: v for k, v in step_value['with'].items() if k != 'pub-cache'}})


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def manifests():
    result = {}
    for path in sorted((ROOT / sd.MANIFESTS).glob('*.json')):
        if path.stem.isdecimal():
            result[int(path.stem)] = json.loads(path.read_bytes())
    return result


def workflow():
    return sd.load_yaml_subset(WORKFLOW.read_text())


def steps(job):
    return workflow()['jobs'][job]['steps']


def step(job, name):
    found = [s for s in steps(job) if s.get('name') == name]
    assert len(found) == 1, name
    return found[0]


def run_text(job):
    return '\n'.join(s.get('run', '') for s in steps(job))


def current_manifest():
    values = manifests()
    build = int(CI_BUILD) if CI_BUILD else max(values)
    return build, values[build]


@lru_cache(maxsize=None)
def effective_of_head():
    """The effective tree of the current manifest at its freeze commit (frozen) or at HEAD (draft)."""
    build, manifest = current_manifest()
    head = manifest['product'].get('freezeCommit') or REPO.commit('HEAD')
    return sd.manifest_effective_tree(REPO, manifest, head)


def product_reader():
    """Read a path as CI materializes it, and as the freeze reads it.

    Product paths come from the current manifest's effective tree, where source-only work is restored; recipe paths
    come from the checkout.
    """
    effective = sd.EffectiveReader(REPO, effective_of_head()['effective'])
    return lambda path: effective.read(path) if sd.is_product(path) else (
        (ROOT / path).read_bytes() if (ROOT / path).is_file() else None)


class Git:
    """A synthetic repository for the replay, restoration and reuse tests."""

    def __init__(self, root):
        self.root = Path(root)
        self.run('init', '-q')
        self.run('checkout', '-q', '-b', 'Claude')

    def run(self, *args):
        return subprocess.run(['git', '-c', 'user.name=contract', '-c', 'user.email=contract@example.invalid',
                               '-c', 'commit.gpgsign=false', '-c', 'core.hooksPath=/dev/null', *args],
                              cwd=self.root, check=True, capture_output=True).stdout.decode().strip()

    def write(self, path, data, mode=0o644):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        if target.is_symlink():
            target.unlink()
        target.write_bytes(data if isinstance(data, bytes) else data.encode())
        target.chmod(mode)

    def symlink(self, path, destination):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        if os.path.lexists(target):
            target.unlink()
        os.symlink(destination, target)

    def remove(self, path):
        (self.root / path).unlink()

    def commit(self, message):
        self.run('add', '-A')
        self.run('commit', '-q', '--allow-empty', '-m', message)
        return self.run('rev-parse', 'HEAD')


def frozen_product(repo, base, head, reviewed, source_only):
    tree = sd.effective_tree(repo, base, head, reviewed, source_only)
    # Build 0 has no standard manifest: the replay starts from the base source tree.
    return tree, dict(base=dict(build=0, source=base), product=dict(
        freezeCommit=head, effective=tree['effectiveRecords'], restore=tree['restoreRecords'],
        effectiveDigest=tree['effectiveDigest'], productFiles=tree['productFiles']))


class ManifestSchema(unittest.TestCase):
    def test_every_manifest_is_valid(self):
        values = manifests()
        self.assertTrue(values, 'No delivery manifest under build-utils/delivery')
        for build, value in values.items():
            self.assertEqual(sd.manifest_errors(value), [], build)
            self.assertEqual(value['build'], build)
        if CI_BUILD:
            self.assertEqual(values[int(CI_BUILD)]['status'], 'frozen', 'CI delivers only a frozen manifest')
            self.assertEqual(values[int(CI_BUILD)]['frozen']['inCI'], False)

    def test_base_receipts_and_proof_files(self):
        _, manifest = current_manifest()
        images = sd.verify_base(manifest)
        base = manifest['base']
        self.assertEqual(len(images), base['identity']['images'])
        base_git, base_tree = sd.base_git_source(REPO, base)
        self.assertEqual(REPO.tree_of(base_git), base_tree)
        self.assertTrue(REPO.is_ancestor(base_git, 'HEAD'))
        receipt = json.loads((ROOT / base['receipt']['path']).read_bytes())
        self.assertEqual(len(receipt['proofFiles']), base['receipt']['proofFiles'])
        self.assertIn('jobs', receipt['execution'], 'The base receipt uses the 610 schema (execution.jobs)')
        broken = copy.deepcopy(manifest)
        broken['base']['jobs']['application']['id'] += 1
        with self.assertRaises(ValueError):
            sd.verify_base(broken)
        broken = copy.deepcopy(manifest)
        broken['base']['receipt']['sha256'] = '0' * 64
        with self.assertRaises(ValueError):
            sd.verify_base(broken)

    def test_standard_base_receipt_lists_its_other_jobs(self):
        """A standard-recipe base receipt also lists republish and the test jobs (skipped when reused)."""
        _, manifest = current_manifest()
        receipt_raw = (ROOT / manifest['base']['receipt']['path']).read_bytes()
        receipt = json.loads(receipt_raw)
        names = set(receipt['execution']['jobs'])
        self.assertTrue({'preflight', 'application'} <= names)
        failed = copy.deepcopy(receipt)
        extra = sorted(names - {'preflight', 'application'})
        if not extra:
            self.skipTest('the base receipt lists only its preflight and application jobs')
        failed['execution']['jobs'][extra[0]]['conclusion'] = 'failure'
        raw = json.dumps(failed).encode()
        broken = copy.deepcopy(manifest)
        broken['base']['receipt']['sha256'] = sha(raw)
        read = lambda path: raw if path == manifest['base']['receipt']['path'] else (ROOT / path).read_bytes()
        with self.assertRaises(ValueError):
            sd.verify_base(broken, read)

    def test_record_replays_the_latest_receipt_and_needs_its_signed_inventory(self):
        """718, 10 November 2026: a receipt written without signed-payload-identity.json cannot be the base of a later
        build. 719: a verification report already in the evidence folder stopped the record on a copy onto itself."""
        from unittest import mock
        builds = sorted((int(p.stem) for p in (ROOT / sd.MANIFESTS).glob('*.json') if p.stem.isdigit()), reverse=True)
        chosen = None
        for build in builds:
            folder = ROOT / f'docs/evidence/rewind{build}'
            if all((folder / name).is_file() for name in ('delivery.json', 'signed-payload-identity.json',
                                                           f'download{build}-verification.json', 'api/jobs.json')):
                report = json.loads((folder / f'download{build}-verification.json').read_bytes())
                jobs = json.loads((folder / 'api/jobs.json').read_bytes())
                jobs = jobs.get('jobs', []) if isinstance(jobs, dict) else jobs
                if set(job['name'] for job in jobs) == set(sd.JOB_NAMES) and \
                        report.get('result') == 'passed-offline-checks':
                    chosen = build
                    break
        if chosen is None:
            self.skipTest('no standard receipt with its signed image inventory in this tree')
        committed = json.loads((ROOT / f'docs/evidence/rewind{chosen}/delivery.json').read_bytes())
        run = committed['execution']['run']

        def replay(prepare=None, verification_outside=False):
            with tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                (root / sd.MANIFESTS).mkdir(parents=True)
                shutil.copy2(ROOT / sd.manifest_path(chosen), root / sd.manifest_path(chosen))
                folder = root / f'docs/evidence/rewind{chosen}'
                # Reconstruct the evidence as it existed when the receipt was written.
                # Later device and GPU qualification reports can share this directory.
                source = ROOT / f'docs/evidence/rewind{chosen}'
                for name, digest in committed['proofFiles'].items():
                    relative = sd.safe_relative(name)
                    self.assertEqual(sd.sha_file(source / relative), digest, name)
                    (folder / relative).parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(source / relative, folder / relative)
                verification = folder / f'download{chosen}-verification.json'
                api = folder / 'api'
                if verification_outside:
                    outside = root / 'outside'
                    outside.mkdir()
                    shutil.move(str(verification), outside / 'report.json')
                    shutil.move(str(api), outside / 'api')
                    verification, api = outside / 'report.json', outside / 'api'
                if prepare:
                    prepare(folder)
                with mock.patch.object(sd, 'in_ci', lambda: False):
                    result = sd.record(chosen, run, verification, api, key_deleted=True, root=root)
                return result, json.loads((folder / 'delivery.json').read_bytes())

        for outside in (False, True):
            result, written = replay(verification_outside=outside)
            self.assertEqual(result['result'], 'written')
            for key in ('build', 'result', 'ipa', 'baseline', 'proofFiles'):
                self.assertEqual(written[key], committed[key], (key, outside))
            self.assertEqual(written['execution']['run'], run)
            self.assertIn('signed-payload-identity.json', written['proofFiles'])

        with self.assertRaisesRegex(ValueError, 'signed image inventory'):
            replay(lambda folder: (folder / 'signed-payload-identity.json').unlink())

        def another_ipa(folder):
            path = folder / 'signed-payload-identity.json'
            identity = json.loads(path.read_bytes())
            identity['ipaSha256'] = '0' * 64
            path.write_text(json.dumps(identity))
        with self.assertRaisesRegex(ValueError, 'not the one of the verified IPA'):
            replay(another_ipa)

    def test_recipient(self):
        _, manifest = current_manifest()
        recipient = manifest['recipient']
        raw = (ROOT / recipient['path']).read_bytes()
        self.assertEqual(sha(raw), recipient['sha256'])
        self.assertTrue(raw.startswith(b'-----BEGIN PUBLIC KEY-----'))
        self.assertEqual(sd.recipient_check(manifest, {'DELIVERY_RECIPIENT': recipient['path']})['sha256'],
                         recipient['sha256'])
        for environment in ({}, {'DELIVERY_RECIPIENT': ''}, {'DELIVERY_RECIPIENT': 'build-utils/delivery-422-recipient.pem'}):
            with self.assertRaises(ValueError):
                sd.recipient_check(manifest, environment)
        if CI_BUILD:
            sd.recipient_check(manifest)

    def test_images(self):
        build, manifest = current_manifest()
        base = sd.verify_base(manifest)
        images = manifest['images']
        expected = {
            611: ('Frameworks/libRPCS3Core.dylib', 'Frameworks/MeloNXCore.framework/MeloNXCore',
                  'Frameworks/rpcs3_internal_bridge.framework/rpcs3_internal_bridge',
                  'Frameworks/retro_achievements_session.framework/retro_achievements_session',
                  'Frameworks/App.framework/App', 'Runner'),
            # 612 changes the RPCS3 Core and its bridge only; the MeloNX Core of 611 is kept.
            612: ('Frameworks/libRPCS3Core.dylib', 'Frameworks/rpcs3_internal_bridge.framework/rpcs3_internal_bridge',
                  'Runner'),
        }
        for name in expected.get(build, ('Runner',)):
            self.assertIn(name, images['mustChange'])
        retained_names = []
        for patterns in images['retained'].values():
            retained_names += sd.expand_image_patterns(patterns, sorted(base))
        for key, spec in manifest['components'].items():
            if spec.get('unchangedFromBase') is True:
                self.assertNotIn(spec['image'], images['mustChange'], key)
                self.assertNotIn(key, images['replaced'], key)
                self.assertIn(spec['image'], sd.expand_image_patterns(images['retained'][key], sorted(base)), key)
        self.assertEqual(len(retained_names), len(set(retained_names)))
        # Every libretro core is retained, except those a reviewed source-built collection compiled: they must change,
        # unless the collection rebuilt one byte-identical to the base; that one may stay retained, since the build
        # then proves its payload equals the base fingerprint.
        collection = source_collections.collection(manifest['components']['libretro'])
        rebuilt = {f'Frameworks/{core}_libretro.framework/{core}_libretro' for core in (collection or {}).get('cores', ())}
        changing = rebuilt - set(retained_names)
        keys = ('artifact', 'run', 'source', 'name', 'bytes', 'sha256')
        base_spec = manifests().get(manifest['base']['build'], {}).get('components', {}).get('libretro', {})
        if collection is not None and all(base_spec.get('origin', {}).get(k) == manifest['components']['libretro']['origin'][k]
                                          for k in keys):
            # The base delivery's own collection: its compiled cores are already the base images, so none may change.
            self.assertFalse(changing)
        else:
            self.assertTrue(changing or not rebuilt)
        self.assertLessEqual(changing, set(images['mustChange']))
        self.assertEqual(sum(n.endswith('_libretro') for n in retained_names) + len(changing), 35)
        self.assertFalse(set(retained_names) & set(images['mustChange']))
        self.assertTrue(set(images['replaced'].values()) <= set(base) and set(images['mustChange']) <= set(base))
        tree = effective_of_head()
        base_reader = sd.EffectiveReader(REPO, tree['baseEntries'])
        eff_reader = sd.EffectiveReader(REPO, tree['effective'])
        derived, _ = sd.images_for_paths(sorted(tree['effectiveRecords']), set(base),
                                         base_reader.read, eff_reader.read)
        self.assertLessEqual(set(derived), set(images['mustChange']) | set(images.get('derivedMustChange', [])))
        if manifest['status'] == 'frozen':
            self.assertEqual(images['baseImages'], sorted(base))
            self.assertEqual(images['retainedFingerprints'], {n: base[n] for n in sorted(retained_names)})

    def test_image_rules(self):
        base = {'A': '1', 'B': '2', 'C': '3', 'Runner': '4'}
        manifest = dict(images=dict(retainedFingerprints={'A': '1'}, replacedFingerprints={'B': '9'},
                                    mustChange=['B', 'Runner'], added=[], removed=[]))
        report = sd.check_images({'A': '1', 'B': '9', 'C': '7', 'Runner': '5'}, base, manifest)
        self.assertEqual(report['undeclaredChanges'], ['C'])
        for actual in ({'A': '0', 'B': '9', 'C': '3', 'Runner': '5'}, {'A': '1', 'B': '2', 'C': '3', 'Runner': '5'},
                       {'A': '1', 'B': '9', 'C': '3', 'Runner': '4'}, {'A': '1', 'B': '9', 'Runner': '5'},
                       {'A': '1', 'B': '9', 'C': '3', 'Runner': '5', 'D': '6'}):
            with self.assertRaises(ValueError):
                sd.check_images(actual, base, manifest)

    def test_comment_only_header_diff_does_not_force_must_change(self):
        path = 'packages/foo/ios/Classes/Bar.h'
        base_images = {'Frameworks/foo.framework/foo'}
        old = b'// header line 1\n// old comment\nint f(void);\n'
        new_comment = b'// header line 1\n// new comment\nint f(void);\n'
        new_extra_line = b'// header line 1\n// new comment\n// extra\nint f(void);\n'
        new_code = b'// header line 1\n// old comment\nint g(void);\n'
        self.assertEqual(sd.images_for_paths([path], base_images, lambda _: old, lambda _: new_comment), ([], [path]))
        self.assertEqual(sd.images_for_paths([path], base_images, lambda _: old, lambda _: new_extra_line),
                         (['Frameworks/foo.framework/foo'], []))
        self.assertEqual(sd.images_for_paths([path], base_images, lambda _: old, lambda _: new_code),
                         (['Frameworks/foo.framework/foo'], []))


class Components(unittest.TestCase):
    def test_melonx_verifier_comes_from_the_manifest(self):
        _, manifest = current_manifest()
        spec = manifest['components']['melonx']
        self.assertEqual(sd.melonx_component(manifest).__name__, sd.MELONX_VERIFIERS[spec['verifier']])
        for verifier, pin in ((spec['verifier'], 'build-utils/melonx/other-pin.json'),
                              ('.github/diagnostics/unknown_component.py', spec['pin'])):
            with self.assertRaises(ValueError):
                sd.melonx_component(dict(manifest, components=dict(manifest['components'],
                                                                     melonx=dict(spec, verifier=verifier, pin=pin))))

    def test_melonx_pin_is_verified_and_bound_to_its_contract(self):
        _, manifest = current_manifest()
        melonx = sd.melonx_component(manifest)
        pin_bytes = (ROOT / melonx.PIN).read_bytes()
        pin = json.loads(pin_bytes)
        self.assertEqual(manifest['components']['melonx']['pin'], melonx.PIN)
        self.assertEqual(pin['status'], 'verified')
        self.assertEqual(pin['workflow'], melonx.WORKFLOW)
        contract = product_reader()(melonx.CONTRACT)
        self.assertIsNotNone(contract)
        self.assertEqual(pin['contractSha256'], sha(contract))
        self.assertEqual(pin['name'], 'MeloNX-engine-' + pin['source'])
        melonx_git, _ = sd.resolve_git_commit(REPO, pin['source'])
        self.assertTrue(REPO.is_ancestor(melonx_git, 'HEAD'))
        if manifest['status'] == 'frozen':
            self.assertEqual(manifest['components']['melonx']['pinSha256'], sha(pin_bytes))

    def test_rpcs3_pin(self):
        _, manifest = current_manifest()
        pin = rpcs3.load_pin(ROOT / manifest['components']['rpcs3']['pin'])
        # Checked against the product tree CI materializes, as the freeze checks it: source-only work that touches the
        # pin's inputs (another session's next RPCS3 Core) is restored there.
        read = product_reader()
        report = rpcs3.pin_errors(pin, read)
        self.assertEqual(report['errors'], [])
        self.assertEqual(len(rpcs3.expected_exports(pin)), pin['exports']['count'])
        self.assertEqual(rpcs3.added_symbols(pin), sorted('_rpcs3_ios_ra_' + n for n in
                                                         ('api_version', 'set_frame_callback', 'read_memory',
                                                          'get_session_info')))
        if pin['status'] == 'pending':
            print(f"\nRPCS3 Core pin pending: {len(report['missing'])} producer values unknown", flush=True)
            self.assertNotEqual(manifest['status'], 'frozen', 'A frozen manifest cannot carry a pending pin')
            with self.assertRaises(ValueError):
                rpcs3.pinned(pin)
            with self.assertRaises(ValueError):
                rpcs3.core_run(pin)
        else:
            rpcs3.pinned(pin, read)
        if manifest['status'] == 'frozen':
            self.assertEqual(manifest['components']['rpcs3']['pinSha256'],
                             sha((ROOT / manifest['components']['rpcs3']['pin']).read_bytes()))

    def synthetic_pin(self):
        pin = rpcs3.load_pin()
        canonical = json.loads(product_reader()(rpcs3.CANONICAL))
        source = 'a' * 40
        pin['status'] = 'verified'
        pin['producer']['workflow'] = '.github/workflows/rpcs3-core611.yml'
        # The synthetic pin is a complete full-mode pin whatever the real one is: a compilation-only pin (Core 936)
        # labels its host suites {'mode': 'not-run'} and has no host test producer to fill in.
        pin['producer']['validationMode'] = 'full'
        if pin['producer'].get('hostTests') == {'mode': 'not-run'}:
            pin['producer']['hostTests'] = {}
        for part in ('core', 'hostTests'):
            pin['producer'][part].update(jobName=part, steps=['step'], source=source, run=1, attempt=1, job=2,
                                         artifact=3, name='RPCS3Core-611-' + source, bytes=10, sha256='b' * 64,
                                         expiresAt='2026-12-01T00:00:00Z')
        pin['producer']['hostTests']['names'] = ['lr-full-queue']
        pin['core'].update(type='rpcs3-ios-core611', dylibBytes=1, dylibSha256='c' * 64, identitySha256='d' * 64,
                           proofMember='core611-proof.json', proofSha256='e' * 64, payloadFingerprint='f' * 64)
        pin['canonical'].update(patchSha256=canonical['patch_sha256'], postimages=len(canonical['files_sha256']))
        return pin

    def test_synthetic_complete_pin(self):
        pin, read = self.synthetic_pin(), product_reader()
        self.assertEqual(rpcs3.pin_errors(pin, read), dict(status='verified', missing=[], errors=[]))
        rpcs3.pinned(pin, read)
        mutations = (
            lambda p: p['exports'].update(count=91),
            lambda p: p['exports']['added'].pop(),
            lambda p: p['host'].update(sha256='0' * 64),
            lambda p: p['hostStore'].update(sha256='0' * 64),
            lambda p: p.update(abi=31),
            lambda p: p['canonical'].update(patchSha256='0' * 64),
            lambda p: p['canonical'].update(postimages=1),
            lambda p: p['producer']['core'].update(name='RPCS3Core-611-other'),
            lambda p: p['core'].update(proofSha256=None),
            lambda p: p.update(status='pending'),
        )
        for mutate in mutations:
            broken = copy.deepcopy(pin)
            mutate(broken)
            with self.assertRaises(ValueError):
                rpcs3.pinned(broken, read)

    def test_retained_pins_equal_the_delivered_recipes(self):
        import rewind608_producers as producers608
        import rewind609_delivery as delivered609
        _, manifest = current_manifest()
        components = manifest['components']
        for kind in retained.NATIVES:
            spec, pin = components[kind], delivered609.REUSED_ARTIFACTS[kind]
            origin = spec['origin']
            producer = sd.native_producer(kind, spec)
            if producer:
                self.assertEqual(origin['workflow'], producer.WORKFLOW)
                if kind == 'dolphin' and manifest['status'] == 'frozen':
                    expected_inputs = (producer.INPUTS, producer.HISTORICAL_INPUTS)
                elif kind == 'armsx2' and manifest['status'] == 'frozen':
                    expected_inputs = (
                        producer.INPUTS,
                        tuple(p for p in producer.INPUTS
                              if p != 'packages/armsx2_internal_bridge/ios/Classes/ARMSX2MetalSettings.h'),
                    )
                else:
                    expected_inputs = (producer.INPUTS,)
                self.assertIn(tuple(spec['inputs']), expected_inputs)
                origin_git, origin_tree = sd.resolve_git_commit(REPO, origin['source'], origin['tree'])
                self.assertEqual(REPO.tree_of(origin_git), origin_tree)
                if kind == 'dolphin':
                    workflow = sd.load_yaml_subset(REPO.show(origin_git, producer.WORKFLOW).decode())
                    self.assertEqual(workflow['jobs']['build']['env']['DOLPHIN_SHA'], spec['upstreamRevision'])
                else:
                    self.assertEqual(json.loads(REPO.show(origin_git, 'build-utils/armsx2/source.json'))['revision'],
                                     spec['upstreamRevision'])
                continue
            self.assertEqual((origin['job'], origin['artifact'], origin['bytes'], origin['sha256']),
                             (pin['job'], pin['artifact'], pin['bytes'], pin['sha256']))
            self.assertEqual(origin['jobName'], producers608.JOBS[kind])
            self.assertEqual(set(origin['steps']), producers608.REQUIRED_STEPS[kind])
            self.assertEqual((origin['source'], origin['tree'], origin['run'], origin['attempt']),
                             tuple(delivered609.REUSED[k] for k in ('source', 'tree', 'run', 'attempt')))
            self.assertEqual(spec['payloadFingerprint'], delivered609.RETAINED_CORES[kind])
            self.assertEqual(sha((ROOT / spec['consumedBy']['receipt']).read_bytes()), spec['consumedBy']['sha256'])
            self.assertTrue(retained.same_definition_as_producers608(kind))
        self.assertEqual(components['dolphin']['upstreamRevision'], producers608.DOLPHIN_SOURCE)
        armsx2 = components['armsx2']
        tree = effective_of_head()
        reader = sd.EffectiveReader(REPO, tree['effective'])
        self.assertEqual(armsx2['upstreamRevision'],
                         json.loads(reader.read('build-utils/armsx2/source.json'))['revision'])
        for kind in retained.ARCHIVES:
            origin, pin = components[kind]['origin'], delivered609.RETAINED_ARCHIVES[kind]
            collection = source_collections.collection(components[kind]) if kind == 'libretro' else None
            if collection is not None:
                # A reviewed collection rebuilt from the 609 one by the source-cores route.
                pin = dict(collection, artifact=origin['artifact'], destination=pin['destination'])
                self.assertNotIn('republished', components[kind])
            self.assertEqual({k: origin[k] for k in ('artifact', 'run', 'source', 'name', 'bytes', 'sha256')},
                             {k: pin[k] for k in ('artifact', 'run', 'source', 'name', 'bytes', 'sha256')})
            self.assertEqual(components[kind]['destination'], pin['destination'])

    def test_donor_pin_equals_the_preparer(self):
        _, manifest = current_manifest()
        donor = manifest['components']['donor']
        tree = ast.parse((ROOT / donor['preparer']).read_text())
        constants = {node.targets[0].id: node.value.value for node in tree.body if isinstance(node, ast.Assign) and
                     isinstance(node.targets[0], ast.Name) and isinstance(node.value, ast.Constant)}
        self.assertEqual(donor['sha256'], constants['BASELINE_IPA_SHA'])
        self.assertEqual(donor['release'], constants['BASELINE_RELEASE'])
        self.assertEqual(str(donor['build']), constants['BASELINE_BUILD'])
        self.assertEqual(donor['url'], f"https://github.com/{sd.REPOSITORY}/releases/download/{donor['release']}/{donor['asset']}")

    def test_retained_inputs_unchanged_since_the_base(self):
        _, manifest = current_manifest()
        tree = effective_of_head()
        reader = sd.EffectiveReader(REPO, tree['effective'])
        self.assertGreater(sd.retained_inputs_unchanged(manifest, REPO, reader.listing, reader.read), 0)
        if CI_BUILD:
            sd.retained_inputs_unchanged(manifest, REPO, sd.worktree_listing, sd.read_worktree)

    def test_melonx_evidence_allows_only_source_only_workflow_changes(self):
        import types
        from unittest.mock import patch
        import melonx_reads_core_component as melonx_reads

        workflow = '.github/workflows/melonx-core.yml'
        other = 'build-utils/melonx/build_core.sh'
        producer_wf = b'workflow v1\n'
        head_wf = b'workflow v2\n'
        other_bytes = b'build script\n'
        expected_wf = sha(producer_wf)
        expected_other = sha(other_bytes)
        source_sha = 'a' * 40
        deferred_sha = 'b' * 40
        other_commit = 'c' * 40

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / workflow).parent.mkdir(parents=True, exist_ok=True)
            (root / workflow).write_bytes(head_wf)
            (root / other).parent.mkdir(parents=True, exist_ok=True)
            (root / other).write_bytes(other_bytes)

            class FakeRepo:
                def __init__(self, touching_commits):
                    self.touching = list(touching_commits)

                def tree_of(self, commit):
                    return '1' * 40

                def show(self, commit, path):
                    if commit == 'HEAD' and path == workflow:
                        return head_wf
                    raise KeyError((commit, path))

                def text(self, *args):
                    if args[:2] == ('rev-list', f'{source_sha}..HEAD') and args[2:] == ('--', workflow):
                        return '\n'.join(self.touching) + '\n'
                    raise ValueError(args)

            def orig_inputs_match(inputs, source):
                for path, expected in inputs.items():
                    if path == other and sha((root / path).read_bytes()) == expected:
                        continue
                    raise ValueError('Producer input changed: ' + path)

            manifest = {'product': {'sourceOnly': [{'commit': deferred_sha, 'targetBuild': 925, 'note': 'test'}]}}
            melonx = types.SimpleNamespace(WORKFLOW=workflow)

            orig_bytes_fn = melonx_reads.original_bytes
            try:
                melonx_reads.original_bytes = lambda src, path: producer_wf if (src, path) == (source_sha, workflow) else other_bytes
                recorded = {}
                checker = sd.melonx_deferred_workflow_inputs_match(
                    manifest, melonx, orig_inputs_match, repo=FakeRepo([deferred_sha]), root=root, recorded=recorded)
                checker({workflow: expected_wf, other: expected_other}, source_sha)
                self.assertEqual(recorded, {workflow: {
                    'producerSHA256': expected_wf,
                    'headSHA256': sha(head_wf),
                    'commits': [deferred_sha],
                }})

                with self.assertRaisesRegex(ValueError, 'Producer input changed:'):
                    sd.melonx_deferred_workflow_inputs_match(
                        manifest, melonx, orig_inputs_match, repo=FakeRepo([deferred_sha, other_commit]),
                        root=root)({workflow: expected_wf}, source_sha)

                (root / workflow).write_bytes(b'dirty\n')
                with self.assertRaisesRegex(ValueError, 'Producer input changed:'):
                    sd.melonx_deferred_workflow_inputs_match(
                        manifest, melonx, orig_inputs_match, repo=FakeRepo([deferred_sha]),
                        root=root)({workflow: expected_wf}, source_sha)
                (root / workflow).write_bytes(head_wf)

                melonx_reads.original_bytes = lambda src, path: b'wrong producer\n'
                with self.assertRaisesRegex(ValueError, 'Producer input changed:'):
                    sd.melonx_deferred_workflow_inputs_match(
                        manifest, melonx, orig_inputs_match, repo=FakeRepo([deferred_sha]),
                        root=root)({workflow: expected_wf}, source_sha)

                melonx_reads.original_bytes = lambda src, path: producer_wf
                (root / other).write_bytes(b'modified script\n')
                with self.assertRaisesRegex(ValueError, 'Producer input changed:'):
                    sd.melonx_deferred_workflow_inputs_match(
                        manifest, melonx, orig_inputs_match, repo=FakeRepo([deferred_sha]),
                        root=root)({workflow: expected_wf, other: expected_other}, source_sha)

                (root / other).write_bytes(other_bytes)
                orig_reads_match = melonx_reads.inputs_match
                melonx_engine = types.SimpleNamespace(
                    WORKFLOW=workflow,
                    inputs_match=orig_inputs_match,
                    engine_evidence=lambda: (
                        melonx_engine.inputs_match({workflow: expected_wf, other: expected_other}, source_sha),
                        melonx_reads.inputs_match({workflow: expected_wf, other: expected_other}, source_sha),
                        {'result': 'passed'},
                    )[2],
                )
                with patch.object(sd, 'Repo', return_value=FakeRepo([deferred_sha])), patch.object(sd, 'ROOT', root):
                    receipt = sd.melonx_evidence_receipt(manifest, melonx=melonx_engine)
                self.assertEqual(receipt['result'], 'passed')
                self.assertEqual(receipt['deferredWorkflowChanges'][workflow]['commits'], [deferred_sha])
                self.assertIs(melonx_engine.inputs_match, orig_inputs_match)
                self.assertIs(melonx_reads.inputs_match, orig_reads_match)
            finally:
                melonx_reads.original_bytes = orig_bytes_fn


VERIFY_IPA = 'packages/dolphin_internal_bridge/ci/verify_ipa.py'
DOLPHIN_CORE = 'packages/dolphin_internal_bridge/core/dolphin_core.cpp'
BASE_CONTRACT_COMMIT = '56037dfb0437a70d38e23f24a6792f8acc20b5ef'


def git_blob(data: bytes) -> str:
    return hashlib.sha1(b'blob %d\0' % len(data) + data).hexdigest()


class DeclaredInputChanges(unittest.TestCase):
    """components.<retained>.changedInputs: one reviewed first-parent change of an input is accepted, exactly."""
    V1, V2 = b'verify v1\n', b'verify v2\n'

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.git = g = Git(self.directory.name)
        g.write(VERIFY_IPA, self.V1)
        g.write(DOLPHIN_CORE, 'core\n')
        g.write('packages/dolphin_internal_bridge/ci/build_support.py', 'support\n')
        self.base = g.commit('base')
        g.write('NOTES', 'unrelated\n')
        self.unrelated = g.commit('unrelated')
        g.write(VERIFY_IPA, self.V2)
        self.change = g.commit('verify')
        self.repo = sd.Repo(self.directory.name)

    def manifest(self, commit=None, reviewed=None, **entry):
        item = dict(path=VERIFY_IPA, baseBlob=git_blob(self.V1), newBlob=git_blob(self.V2),
                    commit=commit or self.change)
        item.update(entry)
        return dict(base=dict(source=self.base), product=dict(reviewedCommits=[
            dict(commit=c) for c in (reviewed if reviewed is not None else [self.unrelated, self.change])]),
            components=dict(dolphin=dict(mode='retain', inputs='rewind608_producers.input_paths',
                                         changedInputs=[item])))

    def run_rule(self, manifest, module=sd):
        reader = sd.EffectiveReader(self.repo, self.repo.entries('HEAD'))
        return module.retained_inputs_unchanged(manifest, self.repo, reader.listing, reader.read)

    def inputs(self):
        return len(retained.input_paths('dolphin', {'inputs': 'rewind608_producers.input_paths'},
                                        sd.EffectiveReader(self.repo, self.repo.entries('HEAD')).listing))

    def unchanged_verifier(self):
        self.git.run('reset', '-q', '--hard', self.unrelated)

    def refused(self, manifest, text):
        with self.assertRaises(ValueError) as caught:
            self.run_rule(manifest)
        self.assertIn(text, str(caught.exception))

    def test_the_declared_change_is_accepted(self):
        self.assertEqual(self.run_rule(self.manifest()), self.inputs())

    def test_an_undeclared_change_next_to_a_declaration_is_refused(self):
        self.git.write(DOLPHIN_CORE, 'core changed\n')
        self.git.commit('core')
        self.refused(self.manifest(), 'A retained component input changed since the base: ' + repr([DOLPHIN_CORE]))

    def test_other_bytes_for_the_declared_path_are_refused(self):
        self.git.write(VERIFY_IPA, 'verify v3\n')
        self.git.commit('again')
        self.refused(self.manifest(), 'the current bytes are not newBlob')

    def test_a_wrong_base_blob_is_refused(self):
        self.refused(self.manifest(baseBlob='1' * 40), 'the base bytes are not baseBlob')

    def test_a_declared_file_that_did_not_change_is_refused(self):
        self.unchanged_verifier()
        self.refused(self.manifest(path=DOLPHIN_CORE, baseBlob=git_blob(b'core\n'), newBlob=git_blob(b'x')),
                     'its bytes did not change since the base')

    def test_a_path_outside_the_component_inputs_is_refused(self):
        self.unchanged_verifier()
        self.refused(self.manifest(path='NOTES', baseBlob=git_blob(b'x'), newBlob=git_blob(b'unrelated\n')),
                     'not an input of that component')

    def test_an_unreviewed_commit_is_refused(self):
        self.refused(self.manifest(reviewed=[self.unrelated]), 'is not in product.reviewedCommits')

    def test_a_commit_off_the_first_parent_line_is_refused(self):
        g = self.git
        g.run('checkout', '-q', '-b', 'side', self.base)
        g.write(VERIFY_IPA, self.V2)
        side = g.commit('side verify')
        g.run('checkout', '-q', 'Claude')
        g.run('reset', '-q', '--hard', self.base)
        g.run('merge', '--no-ff', '-q', '-m', 'merge side', 'side')
        merge = g.run('rev-parse', 'HEAD')
        self.assertEqual(self.run_rule(self.manifest(commit=merge, reviewed=[merge])), self.inputs())
        self.refused(self.manifest(commit=side, reviewed=[side]), 'not on the first-parent line')

    def test_a_commit_whose_tree_lacks_the_new_blob_is_refused(self):
        self.refused(self.manifest(commit=self.unrelated), 'does not hold newBlob')

    def test_manifest_shape_refusals(self):
        _, manifest = current_manifest()
        good = copy.deepcopy(manifest)
        # This contract exercises the legacy retained-input exception, never a replaced Core.
        good['components']['dolphin'] = copy.deepcopy(sd.load_manifest(847)['components']['dolphin'])
        good['images']['replaced'].pop('dolphin', None)
        good['images']['retained']['dolphin'] = [good['components']['dolphin']['image']]
        good['components']['dolphin'].pop('inheritedChangedInputs', None)
        good['components']['dolphin']['changedInputs'] = [
            dict(path=VERIFY_IPA, baseBlob='a' * 40, newBlob='b' * 40, commit='c' * 40)]
        self.assertEqual(sd.manifest_errors(good), [])

        def errors(change):
            value = copy.deepcopy(good)
            change(value['components'])
            return sd.manifest_errors(value)
        entry = lambda c: c['dolphin']['changedInputs'][0]
        self.assertTrue(errors(lambda c: entry(c).update(extra=1)))
        self.assertTrue(errors(lambda c: entry(c).pop('commit')))
        self.assertTrue(errors(lambda c: entry(c).update(newBlob='A' * 40)))
        self.assertTrue(errors(lambda c: entry(c).update(baseBlob=entry(c)['newBlob'])))
        self.assertTrue(errors(lambda c: entry(c).update(commit='abc')))
        self.assertTrue(errors(lambda c: c['dolphin'].update(changedInputs={})))
        self.assertTrue(errors(lambda c: c['dolphin']['changedInputs'].append(dict(entry(c)))))
        self.assertTrue(errors(lambda c: c['rpcs3'].update(changedInputs=[dict(entry(c))])))

    def test_without_the_field_the_rule_is_what_it_was(self):
        import importlib.util
        source = subprocess.run(['git', 'show', BASE_CONTRACT_COMMIT + ':.github/diagnostics/standard_delivery.py'],
                                cwd=ROOT, check=True, capture_output=True).stdout
        folder = Path(self.directory.name) / 'old'
        folder.mkdir()
        (folder / 'old_standard_delivery.py').write_bytes(source)
        spec = importlib.util.spec_from_file_location('old_standard_delivery', folder / 'old_standard_delivery.py')
        old = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(old)
        plain = self.manifest()
        del plain['components']['dolphin']['changedInputs']
        with self.assertRaises(ValueError) as before:
            self.run_rule(plain, old)
        with self.assertRaises(ValueError) as after:
            self.run_rule(plain)
        self.assertEqual(str(before.exception), str(after.exception))
        self.assertIn(repr([VERIFY_IPA]), str(after.exception))
        # Without the verify change both return the same count.
        self.unchanged_verifier()
        self.assertEqual(self.run_rule(plain, old), self.run_rule(plain))


class InheritedInputChanges(unittest.TestCase):
    """components.<retained>.inheritedChangedInputs: a change a delivered base declared stays declared (728 after 727:
    verify_ipa.py is unchanged since 727 but still differs from what the retained608 Core recorded)."""
    V1, V2 = b'verify v1\n', b'verify v2\n'
    BASE_BUILD = 9727

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.git = g = Git(self.directory.name)
        g.write(VERIFY_IPA, self.V1)
        g.write(DOLPHIN_CORE, 'core\n')
        g.write('packages/dolphin_internal_bridge/ci/build_support.py', 'support\n')
        g.commit('older')
        g.write(VERIFY_IPA, self.V2)
        self.change = g.commit('verify')
        self.declared = dict(path=VERIFY_IPA, baseBlob=git_blob(self.V1), newBlob=git_blob(self.V2),
                             commit=self.change)
        self.repo = sd.Repo(self.directory.name)

    def deliver_base(self, base_spec):
        """Commit the base delivery's frozen manifest at the base source, with the given dolphin entries."""
        value = dict(build=self.BASE_BUILD, status='frozen', product=dict(restore={}, effectiveDigest='a' * 64),
                     components=dict(dolphin=dict(mode='retain', inputs='rewind608_producers.input_paths', **base_spec)))
        self.git.write(sd.manifest_path(self.BASE_BUILD), json.dumps(value))
        self.base = self.git.commit('base delivery')
        self.git.write('NOTES', 'after the base\n')
        self.git.commit('later')

    def manifest(self, **entry):
        item = dict(self.declared, build=self.BASE_BUILD)
        item.update(entry)
        return dict(base=dict(source=self.base, build=self.BASE_BUILD), product=dict(reviewedCommits=[]),
                    components=dict(dolphin=dict(mode='retain', inputs='rewind608_producers.input_paths',
                                                 inheritedChangedInputs=[item])))

    def run_rule(self, manifest):
        reader = sd.EffectiveReader(self.repo, self.repo.entries('HEAD'))
        return sd.retained_inputs_unchanged(manifest, self.repo, reader.listing, reader.read)

    def refused(self, manifest, text):
        with self.assertRaises(ValueError) as caught:
            self.run_rule(manifest)
        self.assertIn(text, str(caught.exception))

    def test_declared_by_the_base_is_accepted(self):
        self.deliver_base(dict(changedInputs=[self.declared]))
        self.assertGreater(self.run_rule(self.manifest()), 0)

    def test_inherited_by_the_base_is_accepted(self):
        self.deliver_base(dict(inheritedChangedInputs=[dict(self.declared, build=self.BASE_BUILD)]))
        self.assertGreater(self.run_rule(self.manifest()), 0)

    def test_a_base_that_does_not_declare_it_refuses(self):
        self.deliver_base({})
        self.refused(self.manifest(), f'the base delivery {self.BASE_BUILD} does not declare this entry')

    def test_a_different_entry_than_the_base_refuses(self):
        self.deliver_base(dict(changedInputs=[self.declared]))
        self.refused(self.manifest(commit='c' * 40), 'does not declare this entry')
        self.refused(self.manifest(build=self.BASE_BUILD - 1), 'does not declare this entry')

    def test_other_current_bytes_refuse(self):
        self.deliver_base(dict(changedInputs=[self.declared]))
        self.refused(self.manifest(newBlob=git_blob(b'other\n')), 'the current bytes are not newBlob')

    def test_a_change_since_the_base_stays_refused(self):
        self.deliver_base(dict(changedInputs=[self.declared]))
        self.git.write(VERIFY_IPA, 'verify v3\n')
        self.git.commit('again')
        self.refused(self.manifest(), 'A retained component input changed since the base: ' + repr([VERIFY_IPA]))

    def test_manifest_shape_refusals(self):
        _, manifest = current_manifest()
        good = copy.deepcopy(manifest)
        # Keep this fixture on the legacy retained route when the current build replaces Dolphin.
        good['components']['dolphin'] = copy.deepcopy(sd.load_manifest(847)['components']['dolphin'])
        good['images']['replaced'].pop('dolphin', None)
        good['images']['retained']['dolphin'] = [good['components']['dolphin']['image']]
        good['components']['dolphin'].pop('changedInputs', None)
        good['components']['dolphin']['inheritedChangedInputs'] = [
            dict(path=VERIFY_IPA, baseBlob='a' * 40, newBlob='b' * 40, commit='c' * 40, build=727)]
        self.assertEqual(sd.manifest_errors(good), [])

        def errors(change):
            value = copy.deepcopy(good)
            change(value['components'])
            return sd.manifest_errors(value)
        entry = lambda c: c['dolphin']['inheritedChangedInputs'][0]
        self.assertTrue(errors(lambda c: entry(c).pop('build')))
        self.assertTrue(errors(lambda c: entry(c).update(build='727')))
        self.assertTrue(errors(lambda c: entry(c).update(extra=1)))
        self.assertTrue(errors(lambda c: entry(c).update(baseBlob=entry(c)['newBlob'])))
        self.assertTrue(errors(lambda c: c['dolphin'].update(changedInputs=[
            {k: v for k, v in entry(c).items() if k != 'build'}])))
        self.assertTrue(errors(lambda c: c['rpcs3'].update(inheritedChangedInputs=[dict(entry(c))])))


class Workflow(unittest.TestCase):
    def test_subset_parser_agrees_with_pyyaml(self):
        if yaml is None:
            self.skipTest('PyYAML is not installed; the recipe does not need it')
        for path in (WORKFLOW, WORKFLOW610):
            expected = yaml.safe_load(path.read_text())
            expected['on'] = expected.pop(True, expected.get('on'))
            self.assertEqual(sd.load_yaml_subset(path.read_text()), expected, path.name)

    def test_trigger_concurrency_and_constant_job_names(self):
        value = workflow()
        self.assertEqual(value['on'], {'push': {'branches': ['Claude']}})
        self.assertEqual(value['concurrency'], {'group': 'rewindbox-ipa-delivery-${{ github.ref }}',
                                                'cancel-in-progress': False})
        self.assertEqual(tuple(value['jobs']), sd.JOB_NAMES)
        for name, job in value['jobs'].items():
            self.assertEqual(job['name'], name)
        self.assertEqual(value['permissions'], {'contents': 'read', 'actions': 'read'})
        gate = value['jobs']['preflight']['if']
        self.assertIn("startsWith(github.event.head_commit.message, '" + sd.TRIGGER_MARKER + "')", gate)
        self.assertIn("github.ref == 'refs/heads/Claude'", gate)
        self.assertNotIn('workflow_dispatch', WORKFLOW.read_text())

    def test_checkout_then_materialize_in_every_job(self):
        for job in sd.JOB_NAMES:
            first, second = steps(job)[:2]
            self.assertEqual(first['uses'], 'actions/checkout@v4', job)
            expected_with = {'ref': '${{ github.sha }}', 'fetch-depth': 0, 'fetch-tags': False,
                             'persist-credentials': False}
            if job in ('republish', 'application'):
                expected_with['filter'] = 'blob:none'
            self.assertEqual(first['with'], expected_with, job)
            self.assertEqual(second['name'], sd.MATERIALIZE_STEP)
            self.assertEqual(second['run'], 'python3 -B .github/diagnostics/standard_delivery.py materialize')
            self.assertEqual(sum(s.get('uses', '').startswith('actions/checkout') for s in steps(job)), 1, job)
            for line in run_text(job).splitlines():
                if re.search(r'\bgit\s+(checkout|reset|stash|clean|switch|restore|read-tree)\b', line):
                    self.assertRegex(line.strip(), r"^(git -C \.native-sources/|subprocess\.run\(\['git','-C',path)", line)

    def test_only_standard_delivery_operations(self):
        text = WORKFLOW.read_text()
        calls = re.findall(r'\.github/diagnostics/([\w.]+)(?: (\S+))?', text)
        self.assertTrue(calls)
        for script, operation in calls:
            self.assertEqual(script, 'standard_delivery.py')
            self.assertIn(operation, sd.CI_OPERATIONS + ('contract',))
        for retired in (r'rewind\d', r'rpcs3core\d', r'rpcs3runtime\d', r'Build\d', r'build\d{3}', 'sys.path.insert',
                        'import rewind', 'from rewind', 'melonx-materialize', 'REUSED_TESTS'):
            self.assertIsNone(re.search(retired, text), retired)

    def test_no_build_number_literal(self):
        text = WORKFLOW.read_text()
        numbers = [int(n) for n in re.findall(r'(?<![\w.\-])(\d{3})(?![\w.\-])', text)]
        self.assertEqual([n for n in numbers if n >= 400], [], 'A build-number literal is in the workflow')
        # Number literals, not substrings: a build number can occur inside a hash (624 in the MeloNX
        # upstream tree 82a29e6f593f6244869481e9...).
        for build, manifest in manifests().items():
            self.assertNotIn(int(build), numbers)
            self.assertNotIn(int(manifest['base']['build']), numbers)

    def test_numbers_come_from_preflight_outputs(self):
        value = workflow()
        for job in ('flutter', 'native', 'application'):
            environment = value['jobs'][job]['env']
            self.assertEqual(environment['BUILD_NUMBER'], '${{ needs.preflight.outputs.build }}')
            self.assertEqual(environment['DELIVERY_RECIPIENT'], '${{ needs.preflight.outputs.recipient }}')
        self.assertEqual(value['jobs']['application']['env']['ARTIFACT_NAME'],
                         '${{ needs.preflight.outputs.artifact-prefix }}-attempt${{ github.run_attempt }}-cold')
        self.assertNotIn('BUILD_NUMBER', value['env'])
        contract = step('preflight', 'Run the delivery contract')['env']
        self.assertEqual(contract, {'BUILD_NUMBER': '${{ steps.manifest.outputs.build }}',
                                    'DELIVERY_RECIPIENT': '${{ steps.manifest.outputs.recipient }}'})
        for name in ('ARMSX2_CORE_HOST_SHA', 'ARMSX2_CORE_RUN_ID', 'DOLPHIN_CORE_HOST_SHA', 'DOLPHIN_CORE_RUN_ID',
                     'LIBRETRO_CORES_VALIDATED_SHA', 'RPCS3_CORE_HOST_SHA', 'RPCS3_CORE_RUN_ID'):
            self.assertNotIn(name, WORKFLOW.read_text())

    def test_application_builds_in_parallel_and_awaits_the_tests(self):
        value = workflow()
        self.assertEqual(value['jobs']['application']['needs'], 'preflight')
        for group in sd.TEST_GROUPS:
            self.assertEqual(value['jobs'][group]['needs'], 'preflight')
            self.assertIn(f"needs.preflight.outputs.{group}-mode == 'fresh'", value['jobs'][group]['if'])
        names = [s['name'] for s in steps('application')]
        runs = [s.get('run', '') for s in steps('application')]
        awaited = names.index('Wait for and authenticate the test jobs and the fresh delivery contract')
        embed = next(i for i, r in enumerate(runs) if 'standard_delivery.py embed build/' in r)
        seal = next(i for i, r in enumerate(runs) if 'standard_delivery.py seal' in r)
        encrypted = [i for i, r in enumerate(runs) if 'delivery_cipher.py artifact' in r and 'build/delivery ' not in r]
        uploads = [i for i, s in enumerate(steps('application')) if s.get('uses') == './.github/actions/upload-protected-artifact'
                   and s['name'] != 'Upload diagnostics' and not s['name'].startswith('Republish ')]
        self.assertFalse(any(s.get('uses', '').startswith('actions/upload-artifact')
                             for s in steps('application')), 'Every artifact must pass the IPA upload boundary')
        compile_step = names.index('Compile Release device binary with measured AOT and Xcode phases')
        self.assertLess(compile_step, awaited)
        self.assertEqual(embed, awaited + 1)
        self.assertLess(awaited, seal)
        self.assertTrue(encrypted and uploads and min(encrypted + uploads) > seal)
        self.assertNotIn('if', steps('application')[awaited])

    def test_test_jobs_come_from_the_fresh_610_jobs(self):
        # Rewritten Claude commit corresponding to pre-rewrite 6d17e6d (byte-identical rewind610-delivery.yml).
        old = sd.load_yaml_subset(REPO.show('3c45749cfa3420d19d7392d4c274e62f2252f35e',
                                            '.github/workflows/rewind610-delivery.yml').decode())
        for group in sd.TEST_GROUPS:
            before = {s['name']: s for s in old['jobs'][group]['steps']}
            after = {s['name']: s for s in steps(group)}
            for name in UNCHANGED_TEST_STEPS:
                if name in before:
                    self.assertEqual(flutter_step_as_delivered(after[name]), before[name], name)
            self.assertEqual(workflow()['jobs'][group]['runs-on'], old['jobs'][group]['runs-on'])
            self.assertEqual(workflow()['jobs'][group]['timeout-minutes'], old['jobs'][group]['timeout-minutes'])
            self.assertEqual(step(group, RUN_STEPS[group])['run'],
                             f'python3 -B .github/diagnostics/standard_delivery.py tests {group}')
            self.assertIn(RUN_STEPS[group], before, 'The group step keeps its delivered 610 name')
        self.assertEqual(step('native', 'Select targeted Xcode16.4 and Swift6')['with'], {'xcode-version': '16.4'})

    def test_the_flutter_job_provides_the_pillow_its_python_tests_import(self):
        """650 run 41861290919: test/pocket_skin_input_chain_test.py failed on "No module named 'PIL'" (the
        ubuntu runner's python3 has no Pillow). A frozen flutter command whose Python source imports PIL runs
        with the pinned Pillow of the skin checks, from a venv put first on PATH before the group step."""
        importing = sorted({argument for manifest in manifests().values()
                            if manifest['tests'].get('flutter', {}).get('mode') == 'fresh'
                            for _, arguments in manifest['tests']['flutter'].get('commands', [])
                            for argument in arguments
                            if argument.endswith('.py') and (ROOT / argument).is_file() and
                            PIL_IMPORT.search((ROOT / argument).read_text(encoding='utf-8'))})
        self.assertIn('test/pocket_skin_input_chain_test.py', importing)
        pins = set(re.findall(r'pillow==([0-9.]+)', (ROOT / '.github/workflows/skin-orientation-checks.yml').read_text()))
        self.assertEqual(len(pins), 1, pins)
        name = 'Provide the pinned Pillow of the skin verifiers'
        names = [s['name'] for s in steps('flutter')]
        self.assertIn(name, names, 'flutter commands import PIL: ' + repr(importing))
        self.assertLess(names.index('Resolve exact workspace lock'), names.index(name))
        self.assertLess(names.index(name), names.index(RUN_STEPS['flutter']))
        provide = step('flutter', name)['run']
        self.assertIn('python3 -m venv --system-site-packages "$RUNNER_TEMP/delivery-python"', provide)
        self.assertIn('pip install --quiet --disable-pip-version-check pillow==' + next(iter(pins)), provide)
        self.assertTrue(provide.rstrip().endswith('echo "$RUNNER_TEMP/delivery-python/bin" >> "$GITHUB_PATH"'))

    def test_no_fresh_native_command_imports_pil_without_its_pillow(self):
        """718 run 42741950414 attempt 1: the native job failed only on test/pocket_skin_input_chain_test.py,
        "No module named 'PIL'". The recipe had added to the native group the command its flutter group
        already ran, with the pinned Pillow, on the same tree. The native job provides no Pillow, so no fresh
        native command may import PIL (negative control: the 718 recipe of that run)."""
        def importers(manifest):
            return sorted({argument for _, arguments in manifest['tests'].get('native', {}).get('commands', [])
                           for argument in arguments
                           if argument.endswith('.py') and (ROOT / argument).is_file() and
                           PIL_IMPORT.search((ROOT / argument).read_text(encoding='utf-8'))})
        # Rewritten Claude commit corresponding to pre-rewrite b9a451fb (byte-identical 718.json).
        failed = json.loads(REPO.show('91163e21caa224883ce9e39520f5b97f8407c7f8', sd.manifest_path(718)))
        self.assertEqual(importers(failed), ['test/pocket_skin_input_chain_test.py'])
        self.assertNotIn('Provide the pinned Pillow of the skin verifiers', [s['name'] for s in steps('native')])
        for build, manifest in manifests().items():
            if manifest['tests'].get('native', {}).get('mode') == 'fresh':
                self.assertEqual(importers(manifest), [], build)

    def test_the_native_job_boots_its_simulator_once_before_the_group(self):
        """694 run 42506743712 and 718 run 42741950414: the translation XCTest let xcodebuild boot the
        simulator and shut it down afterwards (the central session receipt records it Shutdown), so the
        central session XCTest booted it again and waited 278 s and 400 s in its test phase for 4-5 s of tests;
        the Dolphin and ARMSX2 XCTests that followed on the booted device waited 7-15 s. The native job boots
        the device every XCTest selects once, before Flutter is set up, and waits for it right before the
        group; no test command or device check changes."""
        names = [s['name'] for s in steps('native')]
        boot = 'Boot the targeted iOS simulator once for every XCTest'
        wait = 'Wait for the targeted iOS simulator to finish booting'
        self.assertLess(names.index('Select targeted Xcode16.4 and Swift6'), names.index(boot))
        self.assertLess(names.index(boot), names.index('Set up Flutter3.47.2'))
        self.assertEqual(names.index(wait) + 1, names.index(RUN_STEPS['native']))
        self.assertLess(names.index('Prepare real Flutter iOS headers and simulator project tool'), names.index(wait))
        text, waiting = step('native', boot)['run'], step('native', wait)['run']
        runtime = "'com.apple.CoreSimulator.SimRuntime.iOS-' + sdk.replace('.', '-')"
        for source in ('test/retro_achievements_session_native_test.py', '.github/diagnostics/rewind608_checks.py',
                       'test/dolphin_account_267_test.py', 'test/armsx2_graphics_ui_test.py'):
            body = (ROOT / source).read_text(encoding='utf-8')
            self.assertIn(runtime, body, source)
            self.assertIn("['name'].startswith('iPhone')", body, source)
            self.assertIn("'simctl', 'list', 'devices', 'available', '-j'", body, source)
        self.assertIn(runtime, text)
        self.assertIn("'simctl', 'list', 'devices', 'available', '-j'", text)
        self.assertIn("d['name'].startswith('iPhone') and d.get('isAvailable')", text)
        self.assertIn("matches[0]['udid']", text)
        self.assertIn('nohup xcrun simctl bootstatus "$UDID" -b', text)
        self.assertIn('xcrun simctl bootstatus "$TARGET_SIMULATOR" -b', waiting)
        for value in (text, waiting):
            self.assertNotIn('shutdown', value.lower())
            self.assertNotIn('erase', value.lower())

    def test_required_steps_exist(self):
        for job, names in sd.REQUIRED_STEPS.items():
            self.assertTrue(names <= {s['name'] for s in steps(job)}, job)
        upload = step('preflight', 'Preserve the delivery contract log')
        self.assertEqual(upload['id'], 'contract-log')
        self.assertEqual(upload['with']['path'], 'build/standard-delivery/contract/')
        outputs = workflow()['jobs']['preflight']['outputs']
        self.assertEqual(outputs['contract-artifact-digest'], '${{ steps.contract-log.outputs.artifact-digest }}')
        for group in sd.TEST_GROUPS:
            self.assertEqual(step(group, 'Preserve actual command results')['with']['name'],
                             '${{ needs.preflight.outputs.artifact-prefix }}-attempt${{ github.run_attempt }}-tests-' + group)

    def test_delivered_application_steps_are_unchanged(self):
        old = {s['name']: s for s in sd.load_yaml_subset(WORKFLOW610.read_text())['jobs']['application']['steps']}
        new = {s['name']: s for s in steps('application')}
        for name in UNCHANGED_610_STEPS:
            if name == 'Configure release host':
                text = new[name]['run']
                self.assertEqual(new[name].get('env'), {
                    'ENABLE_S2ARM': '${{ steps.engines.outputs.s2arm }}',
                    'ENABLE_LIBRETRO_JIT_HELPER': '${{ steps.engines.outputs.libretro-jit-helper }}',
                })
                for marker in (
                    'configure_neoswap_storage.py', 'configure_rpcs3_ios_v2.py',
                    'configure_armsx2_ios.py', ENGINE_GUARD, 'configure_neoswap_donor.py',
                    'configure_neoplay_ios.py', 'configure_external_display_ios.py',
                    'configure_melonx_ios.py', 'configure_rewind_launch.py',
                    'configure_s2arm_ios.py', 'configure_libretro_ios.py',
                    'pod install --project-directory=ios',
                    'git diff --exit-code -- pubspec.yaml pubspec.lock',
                ):
                    self.assertIn(marker, text, marker)
                self.assertNotIn('NeoStationLocalTunnel', text)
                continue
            normalized = flutter_step_as_delivered(new[name])
            if normalized.get('uses') == './.github/actions/upload-protected-artifact':
                normalized = dict(normalized, uses=old[name]['uses'])
            self.assertEqual(normalized, old[name], name)
        environment = workflow()['jobs']['application']['env']
        self.assertNotIn('NEXTENDO_SERVER_IP', environment)
        self.assertNotIn('NEXTENDO_NAT_IP', environment)
        old_environment = sd.load_yaml_subset(WORKFLOW610.read_text())['jobs']['application']['env']
        for key in ('IPA_NAME', 'HOMEBREW_NO_AUTO_UPDATE', 'BUNDLE_GEMFILE', 'SCREENSCRAPER_DEV_ID',
                    'SCREENSCRAPER_DEV_PASSWORD', 'DELIVERY_METRICS', 'CACHE_NAMESPACE', 'GH_TOKEN', 'BUNDLE_PATH',
                    'DELIVERY_MODE'):
            self.assertEqual(environment[key], old_environment[key], key)
        xcode_step = new['Select Xcode 27.1 for iPhone Duo SDK 27.1, NeoPlay and Google Cast']
        self.assertEqual(xcode_step['uses'], 'maxim-lobanov/setup-xcode@v1')
        self.assertEqual(xcode_step['with'], {'xcode-version': '27.1'})
        stik_step = new['Restore unchanged canonical StikJIT compilation interfaces']
        self.assertEqual(stik_step['id'], 'stik')
        self.assertEqual(stik_step['uses'], 'actions/cache@v4')
        self.assertEqual(stik_step['with']['path'], 'build/stikjit-current')
        self.assertEqual(
            stik_step['with']['key'],
            old['Restore unchanged canonical StikJIT compilation interfaces']['with']['key'].replace('-xcode26.3-', '-xcode27.1-'),
        )
        self.assertEqual(workflow()['jobs']['application']['runs-on'], 'xcode-27')

    def test_validators_pods_and_retention(self):
        text = run_text('application')
        for validator in ('validate_melonx_ipa.py', 'validate_legal_bundle_ipa.py',
                          'standard_delivery.py validate', 'standard_delivery.py structure'):
            self.assertIn(validator, text)
        for retired in ('validate_no_kartpad_ipa.py', 'validate_no_dusklight_ipa.py'):
            self.assertNotIn(retired, text)
            self.assertNotIn(retired, (ROOT / 'build-utils/verify_downloaded_delivery.py').read_text())
        self.assertNotIn('game_content_gate.py', (ROOT / '.github/diagnostics/standard_delivery.py').read_text())
        pods = step('application', 'Verify central session pod is in the actual generated host')['run']
        self.assertIn("rpcs3_internal_bridge.podspec.json", pods)
        self.assertIn("{'retro_achievements_session', 'achievement_translation'}", pods)
        uploads = [item for item in steps('application')
                   if item.get('uses') == './.github/actions/upload-protected-artifact']
        self.assertTrue(uploads, 'The retention assertion must inspect real guarded uploads')
        for item in uploads:
            expected = 90 if item['name'].startswith('Republish ') else 14
            self.assertEqual(item['with']['retention-days'], expected, item['name'])

    def test_republication_steps(self):
        _, manifest = current_manifest()
        value = workflow()
        job = value['jobs']['republish']
        # An independent job right after preflight: a later application failure (or a retry after an
        # expiry) never loses the archives the next build retains. Component archives only; never the IPA.
        self.assertEqual(job['needs'], 'preflight')
        self.assertEqual(job['if'], "${{ needs.preflight.result == 'success' && needs.preflight.outputs.build != '' }}")
        self.assertEqual(job['name'], 'republish')
        self.assertIn('republish', retained.REPUBLISHING_JOBS)
        names = {s['name']: s for s in steps('republish')}
        order = [s['name'] for s in steps('republish')]
        self.assertEqual(order.index('Materialize the frozen effective product tree'), 1)
        self.assertTrue(set(manifest['republish']) <= set(sd.REPUBLISHED_KINDS))
        stage = order.index('Stage the authenticated component archives for republication')
        prepare = next(i for i, s in enumerate(steps('republish'))
                       if s.get('run', '').endswith('standard_delivery.py republish-prepare'))
        self.assertLess(prepare, stage)
        for kind in sd.REPUBLISHED_KINDS:
            item = names[retained.republish_step(kind)]
            self.assertEqual(item['with']['path'], f'build/republish/{kind}/')
            self.assertEqual(item['if'], "${{ hashFiles('build/republish/" + kind + "/republication.json') != '' }}")
            self.assertGreater(order.index(retained.republish_step(kind)), stage)
            self.assertNotIn('ipa', item['with']['path'].lower())
        self.assertFalse(any(s['name'].startswith('Republish ') for s in steps('application')))
        self.assertFalse(any('delivery_cipher' in s.get('run', '') or 'IPA' in s['name'] for s in steps('republish')))


class EffectiveTreeSynthetic(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix='standard-delivery-')
        self.git = Git(self.directory.name)
        self.repo = sd.Repo(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def base(self):
        g = self.git
        g.write('lib/a.dart', 'a0')
        g.write('lib/b.dart', 'b0')
        g.write('lib/keep.dart', 'k0')
        g.write('tools/run.sh', '#!/bin/sh\n', 0o755)
        g.symlink('lib/link', 'a.dart')
        g.write('docs/x.md', 'x0')
        return g.commit('base')

    def test_reviewed_after_source_only_on_the_same_path_fails(self):
        base = self.base()
        self.git.write('lib/a.dart', 'a-source-only')
        source_only = self.git.commit('concurrent work')
        self.git.write('lib/a.dart', 'a-reviewed')
        reviewed = self.git.commit('reviewed change built on the concurrent work')
        tree = sd.replay(self.repo, base, reviewed, [reviewed], [source_only])
        self.assertEqual([c['path'] for c in tree['conflicts']], ['lib/a.dart'])
        self.assertEqual(tree['effective']['lib/a.dart'], self.repo.entries(base)['lib/a.dart'])

    def test_restoration_of_modes_symlinks_deletions_and_additions(self):
        base = self.base()
        g = self.git
        g.write('lib/new.dart', 'n1')
        g.write('lib/b.dart', 'b1')
        g.symlink('lib/link2', 'b.dart')
        r1 = g.commit('reviewed: add new, change b, add symlink')
        g.write('lib/a.dart', 'a-concurrent')
        g.remove('lib/keep.dart')
        g.write('lib/extra.dart', 'e')
        (g.root / 'tools/run.sh').chmod(0o644)
        g.symlink('lib/link', 'b.dart')
        g.write('docs/x.md', 'x1')
        s1 = g.commit('source-only for a later build')
        g.write('docs/y.md', 'y')
        head = g.commit('recipe-only docs')
        tree, manifest = frozen_product(self.repo, base, head, [r1], [s1])
        self.assertEqual(tree['conflicts'] + tree['unclassified'], [])
        self.assertEqual([c['role'] for c in tree['commits']], ['reviewed', 'sourceOnly', 'recipe'])
        restore = tree['restoreRecords']
        self.assertEqual(sorted(restore), ['lib/a.dart', 'lib/extra.dart', 'lib/keep.dart', 'lib/link', 'tools/run.sh'])
        self.assertIsNone(restore['lib/extra.dart'])
        self.assertEqual(restore['tools/run.sh']['mode'], '100755')
        self.assertEqual(restore['lib/link']['mode'], '120000')
        self.assertEqual(sorted(tree['effectiveRecords']), ['lib/b.dart', 'lib/link2', 'lib/new.dart'])
        result = sd.materialize_tree(self.repo, manifest, head)
        self.assertEqual(result['effectiveDigest'], tree['effectiveDigest'])
        root = g.root
        self.assertEqual((root / 'lib/a.dart').read_text(), 'a0')
        self.assertEqual((root / 'lib/keep.dart').read_text(), 'k0')
        self.assertFalse(os.path.lexists(root / 'lib/extra.dart'))
        self.assertTrue(os.stat(root / 'tools/run.sh').st_mode & 0o100)
        self.assertEqual(os.readlink(root / 'lib/link'), 'a.dart')
        self.assertEqual((root / 'lib/new.dart').read_text(), 'n1')
        self.assertEqual((root / 'docs/x.md').read_text(), 'x1', 'Recipe paths are never restored')
        sd.verify_materialized(self.repo, manifest, head)
        (root / 'lib/b.dart').write_text('tampered')
        with self.assertRaises(ValueError):
            sd.verify_materialized(self.repo, manifest, head)
        (root / 'lib/b.dart').write_text('b1')
        (root / 'lib/b.dart').chmod(0o755)
        with self.assertRaises(ValueError):
            sd.verify_materialized(self.repo, manifest, head)

    def test_promoted_deferred_work_before_the_base(self):
        g = self.git
        start = self.base()
        g.write('lib/a.dart', 'a-deferred')
        g.write('lib/l10n.dart', 'strings')
        feature = g.commit('deferred feature with its strings')
        g.write('lib/l10n.dart', 'strings + fix')
        g.write('lib/fix.dart', 'f')
        fix = g.commit('fix written on the deferred strings')
        g.write('lib/b.dart', 'b-delivered')
        delivered = g.commit('delivered base')
        g.write('docs/n.md', 'n')
        head = g.commit('recipe-only')
        # The base delivery deferred both commits: its effective tree restored their paths.
        restored = ['lib/a.dart', 'lib/fix.dart', 'lib/l10n.dart']
        initial = self.repo.entries(start)
        base_entries = {p: e for p, e in self.repo.entries(delivered).items() if sd.is_product(p)}
        for path in restored:
            if path in initial:
                base_entries[path] = initial[path]
            else:
                base_entries.pop(path)
        tree = sd.replay(self.repo, delivered, head, [], [], base_entries, [dict(commit=fix)], restored)
        self.assertEqual([c['path'] for c in tree['conflicts']], ['lib/l10n.dart'],
                         'A promoted change must start from the effective bytes')
        promoted = [dict(commit=feature, paths=['lib/l10n.dart']), dict(commit=fix)]
        tree = sd.effective_tree(self.repo, delivered, head, [], [], base_entries, promoted, restored)
        heads = self.repo.entries(head)
        self.assertEqual(tree['conflicts'] + tree['unclassified'], [])
        self.assertEqual([c['role'] for c in tree['commits']], ['promoted', 'promoted', 'recipe'])
        self.assertEqual([c['partial'] for c in tree['commits'][:2]], [True, False])
        self.assertEqual(tree['effective']['lib/l10n.dart'], heads['lib/l10n.dart'])
        self.assertEqual(tree['effective']['lib/fix.dart'], heads['lib/fix.dart'])
        self.assertEqual(tree['effective']['lib/a.dart'], initial['lib/a.dart'], 'Paths left out stay deferred')
        self.assertEqual(sorted(tree['restoreRecords']), ['lib/a.dart'])
        for bad, deferred_paths in (([dict(commit=fix), dict(commit=feature, paths=['lib/l10n.dart'])], restored),
                                    ([dict(commit=feature, paths=['lib/keep.dart'])], restored),
                                    ([dict(commit=feature)], ['lib/fix.dart', 'lib/l10n.dart']),
                                    ([dict(commit=head)], restored),
                                    ([dict(commit=delivered)], restored)):
            with self.assertRaises(ValueError):
                sd.replay(self.repo, delivered, head, [], [], base_entries, bad, deferred_paths)
        manifest = dict(status='draft', product=dict(reviewedCommits=[], sourceOnly=[], promotedCommits=[dict(commit='x')]))
        self.assertTrue([e for e in sd.manifest_errors(dict(self.valid_manifest(), product=manifest['product']))
                         if 'promotedCommits' in e])

    def valid_manifest(self):
        _, manifest = current_manifest()
        return json.loads(json.dumps(manifest))

    def test_unclassified_merges_and_late_product_commits(self):
        base = self.base()
        self.git.write('lib/a.dart', 'a1')
        unclassified = self.git.commit('unreviewed product change')
        tree = sd.replay(self.repo, base, unclassified, [], [])
        self.assertEqual([c['commit'] for c in tree['unclassified']], [unclassified])
        tree, manifest = frozen_product(self.repo, base, unclassified, [unclassified], [])
        self.git.write('docs/z.md', 'z')
        recipe = self.git.commit('recipe after the freeze')
        self.assertEqual(sd.materialize_tree(self.repo, manifest, recipe)['laterRecipeOnlyCommits'], [recipe])
        self.git.write('lib/b.dart', 'late')
        late = self.git.commit('product after the freeze')
        with self.assertRaises(ValueError):
            sd.materialize_tree(self.repo, manifest, late)
        self.git.run('checkout', '-q', '-b', 'side', base)
        self.git.write('lib/side.dart', 's')
        side = self.git.commit('side')
        self.git.run('checkout', '-q', 'Claude')
        self.git.run('merge', '-q', '--no-edit', '--no-ff', 'side')
        merge = self.git.run('rev-parse', 'HEAD')
        # Maintainer decision, 4 November 2026: a merge on the first-parent line is one change to classify.
        tree = sd.replay(self.repo, base, merge, [unclassified, late], [])
        self.assertEqual([c['commit'] for c in tree['unclassified']], [merge], 'an unreviewed merge stays unclassified')
        self.assertTrue([c for c in tree['commits'] if c['commit'] == merge][0].get('merge'))
        self.assertNotIn(side, [c['commit'] for c in tree['commits']], 'side-branch commits are not replayed one by one')
        tree = sd.replay(self.repo, base, merge, [unclassified, late, merge], [])
        self.assertFalse(tree['unclassified'] or tree['conflicts'] or tree['missing'])
        self.assertIn('lib/side.dart', tree['effective'], 'a reviewed merge brings its side branch')
        tree = sd.replay(self.repo, base, merge, [unclassified, late, side], [])
        self.assertEqual(tree['missing'], [side], 'a side-branch commit cannot be classified separately')
        # Still refused: merges after the freeze, and a base off the first-parent line.
        tree, manifest = frozen_product(self.repo, base, late, [unclassified, late], [])
        with self.assertRaises(ValueError):
            sd.materialize_tree(self.repo, manifest, merge)
        with self.assertRaises(ValueError):
            sd.replay(self.repo, side, merge, [], [])

    def test_recipe_patterns(self):
        for path in ('.github/workflows/x.yml', 'docs/a/b.md', 'AGENTS.md', '.claude/settings.json',
                     'build-utils/delivery/611.json', 'build-utils/delivery-611-recipient.pem',
                     'build-utils/rpcs3/core-pin.json', 'build-utils/melonx/reads-core-pin.json',
                     'build-utils/melonx/arrays-core-pin.json', 'build-utils/melonx/dma-core-pin.json',
                     'test/standard_delivery_contract_test.py', 'build-utils/verify_downloaded_delivery.py'):
            self.assertTrue(sd.is_recipe(path), path)
        for path in ('lib/a.dart', 'test/x_test.py', 'build-utils/rpcs3/canonical-source.json', 'packages/a/README.md',
                     'build-utils/x/delivery-1-recipient.pem', 'build-utils/melonx/reads-core-contract.json', 'pubspec.yaml'):
            self.assertFalse(sd.is_recipe(path), path)
        self.assertEqual(sd.recipe_definition_sha(), sd.sha(sd.canonical(sd.RECIPE_DEFINITION)))


class BaseEffectiveTree(unittest.TestCase):
    """A build replays from the tree its base delivery compiled, not from the raw base source tree."""

    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix='standard-base-')
        self.git = Git(self.directory.name)
        self.repo = sd.Repo(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def delivered_base(self):
        """Build 900 freezes over a deferred commit; its source then carries the frozen manifest."""
        g = self.git
        g.write('lib/a.dart', 'a0')
        g.write('lib/b.dart', 'b0')
        first = g.commit('build 899 delivered')
        g.write('lib/a.dart', 'a-deferred')
        g.write('lib/new_deferred.dart', 'n')
        deferred = g.commit('deferred work for a later build')
        g.write('lib/b.dart', 'b1')
        reviewed = g.commit('reviewed for 900')
        tree, frozen = frozen_product(self.repo, first, reviewed, [reviewed], [deferred])
        manifest = dict(build=900, status='frozen', base=dict(build=899, source=first),
                        product=dict(frozen['product'], reviewedCommits=[dict(commit=reviewed)],
                                     sourceOnly=[dict(commit=deferred, targetBuild=901, note='later')]))
        g.write(sd.manifest_path(900), json.dumps(manifest))
        source = g.commit('[ipa-delivery:900] trigger')
        return dict(first=first, deferred=deferred, reviewed=reviewed, source=source, manifest=manifest, tree=tree)

    def next_manifest(self, delivered, reviewed=(), source_only=()):
        return dict(build=901, base=dict(build=900, source=delivered['source']),
                    product=dict(reviewedCommits=[dict(commit=c) for c in reviewed],
                                 sourceOnly=[dict(commit=c, targetBuild=902, note='x') for c in source_only]))

    def test_deferred_work_of_the_base_stays_out(self):
        delivered = self.delivered_base()
        self.git.write('lib/c.dart', 'c1')
        head = self.git.commit('reviewed for 901')
        manifest = self.next_manifest(delivered, [head])
        tree = sd.manifest_effective_tree(self.repo, manifest, head)
        self.assertEqual(tree['conflicts'] + tree['unclassified'], [])
        self.assertEqual(tree['baseEffectiveDigest'], delivered['manifest']['product']['effectiveDigest'])
        entries = self.repo.entries(delivered['first'])
        self.assertEqual(tree['effective']['lib/a.dart'], entries['lib/a.dart'], 'The base deferral is inherited')
        self.assertNotIn('lib/new_deferred.dart', tree['effective'])
        self.assertEqual(tree['effective']['lib/b.dart'], self.repo.entries(delivered['reviewed'])['lib/b.dart'])
        self.assertEqual(sorted(tree['restoreRecords']), ['lib/a.dart', 'lib/new_deferred.dart'])
        self.assertEqual(sorted(tree['effectiveRecords']), ['lib/c.dart'])
        # The raw source tree would have absorbed the deferred work without review.
        raw = sd.effective_tree(self.repo, delivered['source'], head, [head], [])
        self.assertEqual(raw['effective']['lib/a.dart'], self.repo.entries(delivered['deferred'])['lib/a.dart'])
        frozen = dict(manifest, product=dict(manifest['product'], freezeCommit=head, effective=tree['effectiveRecords'],
                                             restore=tree['restoreRecords'], effectiveDigest=tree['effectiveDigest'],
                                             baseEffectiveDigest=tree['baseEffectiveDigest']))
        result = sd.materialize_tree(self.repo, frozen, head)
        self.assertEqual(result['effectiveDigest'], tree['effectiveDigest'])
        self.assertEqual((self.git.root / 'lib/a.dart').read_text(), 'a0')
        self.assertFalse(os.path.lexists(self.git.root / 'lib/new_deferred.dart'))
        with self.assertRaises(ValueError):
            sd.expected_product_paths(self.repo, dict(frozen, product=dict(frozen['product'], baseEffectiveDigest=None)), head)

    def test_a_tampered_base_manifest_is_refused(self):
        delivered = self.delivered_base()
        manifest = dict(delivered['manifest'])
        manifest['product'] = dict(manifest['product'], effectiveDigest='0' * 64)
        self.git.write(sd.manifest_path(900), json.dumps(manifest))
        head = self.git.commit('rewrite the base manifest after its delivery')
        with self.assertRaises(ValueError):
            sd.manifest_effective_tree(self.repo, self.next_manifest(dict(delivered, source=head)), head)

    def test_a_base_without_a_standard_manifest_compiled_its_source_tree(self):
        g = self.git
        g.write('lib/a.dart', 'a0')
        source = g.commit('delivered by an earlier recipe')
        g.write('lib/a.dart', 'a1')
        head = g.commit('reviewed')
        manifest = dict(build=611, base=dict(build=610, source=source),
                        product=dict(reviewedCommits=[dict(commit=head)], sourceOnly=[]))
        tree = sd.manifest_effective_tree(self.repo, manifest, head)
        self.assertIsNone(tree['baseEffectiveDigest'])
        self.assertEqual(tree['baseEntries'], {p: e for p, e in self.repo.entries(source).items() if sd.is_product(p)})


class UnchangedPinnedComponent(unittest.TestCase):
    """A build that keeps the base's pinned Core installs it again and keeps its base image."""

    def manifest(self, replaced=None, retained=None, unchanged=True):
        _, current = current_manifest()
        value = json.loads(json.dumps(current))
        # The MeloNX rules alone: RPCS3 is a replaced Core here, whatever the current build does with it.
        value['components']['rpcs3'].pop('unchangedFromBase', None)
        value['components']['melonx']['unchangedFromBase'] = unchanged
        value['images']['replaced'] = replaced if replaced is not None else {'rpcs3': 'Frameworks/libRPCS3Core.dylib'}
        value['images']['retained'] = dict({k: v for k, v in value['images']['retained'].items() if k not in ('rpcs3', 'melonx')},
                                           **({'melonx': retained} if retained is not None else {}))
        return value

    def test_schema(self):
        image = 'Frameworks/MeloNXCore.framework/MeloNXCore'
        errors = sd.manifest_errors(self.manifest(retained=[image]))
        self.assertFalse([e for e in errors if 'unchangedFromBase' in e], errors)
        both = self.manifest(replaced={'rpcs3': 'Frameworks/libRPCS3Core.dylib', 'melonx': image}, retained=[image])
        self.assertTrue([e for e in sd.manifest_errors(both) if 'unchangedFromBase' in e])
        self.assertTrue([e for e in sd.manifest_errors(self.manifest(retained=[])) if 'unchangedFromBase' in e])
        self.assertTrue([e for e in sd.manifest_errors(self.manifest(retained=[image], unchanged='yes'))
                         if 'unchangedFromBase' in e])

    def test_payload_rule(self):
        replaced, unchanged = self.manifest(unchanged=False), self.manifest(retained=[])
        self.assertTrue(sd.pinned_payload_rule(replaced, 'melonx', 'a', 'b'))
        self.assertFalse(sd.pinned_payload_rule(replaced, 'melonx', 'a', 'a'))
        self.assertTrue(sd.pinned_payload_rule(unchanged, 'melonx', 'a', 'a'))
        self.assertFalse(sd.pinned_payload_rule(unchanged, 'melonx', 'a', 'b'))


XENIA_PIN = 'build-utils/xenia/core-pin.json'
XENIA_IMAGE = 'Frameworks/XeniaCore.framework/XeniaCore'
XENIA_DYLIB = 'Frameworks/libmetalirconverter.dylib'
XENIA_SOURCE = 'build-utils/xenia/source.json#shader_converter.upstream_mirror'


def xenia_spec(**overrides):
    spec = {
        'mode': 'pinned-engine', 'pin': XENIA_PIN, 'pinSha256': 'a' * 64,
        'verifier': 'build-utils/xenia/core_pin.py', 'identityFile': 'Xenia-native-identity.json',
        'frameworks': ['Frameworks/XeniaCore.framework'], 'image': XENIA_IMAGE,
        'sideImages': [{'path': XENIA_DYLIB, 'source': XENIA_SOURCE}],
        'extensions': ['XeniaJITHelper.appex'],
        'legalFolders': ['Legal/XeniOS', 'Legal/MetalShaderConverter'],
        'checks': ['build-utils/xenia/check_app_shader_converter.py'],
        'producers': {'engine': {'workflow': '.github/workflows/xenia-core.yml',
                                 'branch': 'work/playlists-xenios-20261110'}},
    }
    spec.update(overrides)
    return {k: v for k, v in spec.items() if v is not None}


def xenia_manifest(**overrides):
    """The frozen 726 manifest with a XeniaCore component that introduces its two images."""
    value = copy.deepcopy(manifests()[726])
    value['components']['xenia'] = xenia_spec(**overrides)
    value['images']['added'] = list(value['images']['added']) + [XENIA_IMAGE, XENIA_DYLIB]
    return value


class PinnedEngineSchema(unittest.TestCase):
    def errors(self, **overrides):
        return sd.manifest_errors(xenia_manifest(**overrides))

    def test_a_valid_xenia_component_is_accepted(self):
        self.assertEqual(self.errors(), [])
        self.assertEqual(self.errors(producers=None, producer={'workflow': '.github/workflows/xenia-core.yml'}), [])
        self.assertIn('pinned-engine', sd.COMPONENT_MODES)
        self.assertEqual(list(sd.engine_components(xenia_manifest())), ['xenia'])
        # several producers, and the reserved optional fields of a second engine
        two = {'engine': {'workflow': '.github/workflows/xenia-core.yml'}, 'second': {'workflow': 'a.yml', 'branch': 'x'}}
        self.assertEqual(self.errors(producers=two, podLibraries=['Pod'], exportsList={XENIA_IMAGE: ['_a']},
                                     appResources=[{'path': 'a.bin', 'binary': 'k'}]), [])

    def test_the_closed_lists_hold_the_xenia_recipe(self):
        # XeniaCore's entries first, then S2Arm's (the second instance of the kind); the lists stay closed.
        self.assertEqual(sd.PINNED_ENGINE_VERIFIERS, ('build-utils/xenia/core_pin.py', 'build-utils/s2arm/engine_pin.py',
                                                      'build-utils/azahar_metal/core_pin.py',
                                                      'build-utils/beetle_metal/core_pin.py',
                                                      'build-utils/desmume_metal/core_pin.py',
                                                      'build-utils/hinoki/core_pin.py',
                                                      'build-utils/mupen_metal/core_pin.py'))
        self.assertEqual(sd.PINNED_ENGINE_CHECKS, ('build-utils/xenia/check_app_shader_converter.py',
                                                   'build-utils/s2arm/check_app.py',
                                                   'build-utils/azahar_metal/check_app.py',
                                                   'build-utils/beetle_metal/check_app.py',
                                                   'build-utils/desmume_metal/check_app.py',
                                                   'build-utils/hinoki/check_app.py',
                                                   'build-utils/mupen_metal/check_app.py'))
        self.assertEqual(sd.PINNED_ENGINE_SIDE_SOURCES, (XENIA_SOURCE,))
        for path in sd.PINNED_ENGINE_VERIFIERS + sd.PINNED_ENGINE_CHECKS:
            self.assertTrue((ROOT / path).is_file(), path)

    def test_refusals(self):
        refused = {
            'verifier': dict(verifier='build-utils/xenia/other.py'),
            'check': dict(checks=['build-utils/xenia/other.py']),
            'side source': dict(sideImages=[{'path': XENIA_DYLIB, 'source': 'build-utils/xenia/source.json#other'}]),
            'side image shape': dict(sideImages=[{'path': XENIA_DYLIB}]),
            'identity at a sub path': dict(identityFile='Legal/x.json'),
            'framework': dict(frameworks=['XeniaCore.framework']),
            'image outside the frameworks': dict(image='Frameworks/Other.framework/Other'),
            'pin type': dict(pin=7), 'unsafe pin': dict(pin='../pin.json'),
            'pinSha256 not hex': dict(pinSha256='xyz'),
            'extensions type': dict(extensions='XeniaJITHelper.appex'),
            'legal folder': dict(legalFolders=['Docs/XeniOS']),
            'both producer forms': dict(producer={'workflow': 'w.yml'}),
            'no producer': dict(producers=None),
            'empty producers': dict(producers={}),
            'producer key': dict(producers={'engine': {'workflow': 'w.yml', 'extra': 1}}),
            'pods': dict(podLibraries='Pod'), 'resources': dict(appResources=[{'path': 'a'}]),
            'exports': dict(exportsList={XENIA_IMAGE: 'x'}),
        }
        for name, overrides in refused.items():
            self.assertTrue(self.errors(**overrides), name)
        for field in sd.PINNED_ENGINE_FIELDS:
            if field != 'mode':
                self.assertTrue(self.errors(**{field: None}), 'missing ' + field)
        value = xenia_manifest()
        value['components']['xenia']['mode'] = 'pinned-enginee'
        self.assertTrue(sd.manifest_errors(value))

    def test_the_images_must_be_added(self):
        for missing in (XENIA_IMAGE, XENIA_DYLIB):
            value = xenia_manifest()
            value['images']['added'].remove(missing)
            self.assertTrue([e for e in sd.manifest_errors(value) if missing in e], missing)

    def test_unchanged_engine_keeps_its_images_retained(self):
        value = xenia_manifest(unchangedFromBase=True)
        self.assertTrue([e for e in sd.manifest_errors(value) if 'images.retained.xenia' in e])
        value['images']['retained']['xenia'] = [XENIA_IMAGE, XENIA_DYLIB]
        self.assertEqual(sd.manifest_errors(value), [])

    def test_frozen_needs_the_pin_digest(self):
        value = xenia_manifest(pinSha256=None)
        self.assertEqual(value['status'], 'frozen')
        self.assertTrue([e for e in sd.manifest_errors(value) if 'pinSha256' in e])
        draft = copy.deepcopy(value)
        draft['status'] = 'draft'
        self.assertFalse([e for e in sd.manifest_errors(draft) if 'xenia' in e])

    def test_a_manifest_without_the_kind_is_what_it_was(self):
        # Every manifest up to 726 was written before the kind existed; 727 is the first to declare pinned engines.
        for build, manifest in manifests().items():
            if build <= 726:
                self.assertEqual(sd.engine_components(manifest), {}, build)
        self.assertEqual(sd.manifest_errors(manifests()[726]), [])
        self.assertEqual(sd.manifest_errors(xenia_manifest()), [])
        self.assertEqual(sd.engine_producers({}), {})


def load_module(name, path):
    import importlib.util
    found = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(found)
    found.loader.exec_module(module)
    return module


core_pin_test = load_module('xenia_core_pin_test_for_delivery', ROOT / 'test/xenia_core_pin_test.py')
converter_test = core_pin_test.generator
NEXT_HEAD = REPO.commit('HEAD')
XENIA_BRANCH = 'work/playlists-xenios-20261110'


class EngineFixture(unittest.TestCase):
    """A synthetic XeniaCore artifact, pin and side image in a temporary root (no XeniOS or Apple bytes)."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        xenia = self.root / 'build-utils/xenia'
        xenia.mkdir(parents=True)
        for name in ('core_pin.py', 'validate_shader_converter.py'):
            shutil.copy(ROOT / 'build-utils/xenia' / name, xenia / name)
        shutil.copy(ROOT / 'build-utils/delivery_benchmark.py', self.root / 'build-utils/delivery_benchmark.py')
        (self.root / 'packages').symlink_to(ROOT / 'packages')  # the Mach-O reader of payload_fingerprint
        source = json.loads((ROOT / 'build-utils/xenia/source.json').read_text())
        self.image = converter_test.ShaderConverterValidator.signed_image()
        mirror = source['shader_converter']['upstream_mirror']
        mirror.update(bytes=len(self.image), sha256=sha(self.image),
                      signature_free_sha256=sd.converter_module().signature_free_digest(self.image))
        self.mirror = mirror
        (xenia / 'source.json').write_text(json.dumps(source))
        self.binary = core_pin_test.core_binary()
        self.zip = core_pin_test.artifact(self.root, self.binary)
        self.name = 'XeniaCore-' + NEXT_HEAD
        module = load_module('core_pin_in_fixture', xenia / 'core_pin.py')
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(module.main(['pin', str(self.zip), '--run', '1', '--job', '2', '--attempt', '1', '--artifact', '3',
                                          '--name', self.name, '--expires', '2026-11-25T00:00:00Z']), 0)
        self.pin_path = xenia / 'core-pin.json'
        self.manifest = self.make_manifest()

    def make_manifest(self, **overrides):
        return xenia_manifest(pinSha256=sha(self.pin_path.read_bytes()), **overrides)

    def rewrite_pin(self, **changes):
        pin = json.loads(self.pin_path.read_text())
        pin.update(changes)
        self.pin_path.write_text(json.dumps(pin, indent=2))
        self.manifest = self.make_manifest()

    def api(self, branch=XENIA_BRANCH, conclusion='success', artifacts=None, head=NEXT_HEAD, path=None):
        run = {'id': 1, 'path': path or '.github/workflows/xenia-core.yml', 'head_branch': branch, 'status': 'completed',
               'conclusion': conclusion, 'run_attempt': 1, 'head_sha': head}
        listing = artifacts if artifacts is not None else [
            {'id': 3, 'name': self.name, 'expired': False, 'digest': 'sha256:' + sha(self.zip.read_bytes()),
             'size_in_bytes': self.zip.stat().st_size},
            {'id': 4, 'name': 'XeniaCore-diagnostics-' + NEXT_HEAD, 'expired': False, 'digest': 'sha256:' + '0' * 64,
             'size_in_bytes': 1}]
        return lambda endpoint: run if endpoint == 'actions/runs/1' else {'artifacts': listing}

    def download(self, **options):
        calls, image = [], options.pop('image', self.image)

        def fetch(url):
            calls.append(url)
            return image
        arguments = dict(root=self.root, get=self.api(), download=lambda artifact, path: shutil.copy(self.zip, path),
                         fetch=fetch, repo=REPO)
        arguments.update(options)
        manifest = arguments.pop('manifest', self.manifest)
        result = sd.engine_download('xenia', manifest, **arguments)
        return result, calls


class PinnedEngineDownload(EngineFixture):
    def test_the_pinned_artifact_is_downloaded_verified_and_extracted(self):
        result, calls = self.download()
        framework = self.root / 'dist/xenia/XeniaCore.framework/XeniaCore'
        self.assertEqual(framework.read_bytes(), self.binary)
        self.assertEqual(result['producers']['engine']['artifact'], 3)
        self.assertIn('XeniaCore pin: OK', result['producers']['engine']['verifier'])
        side = self.root / 'dist/xenia-side/libmetalirconverter.dylib'
        self.assertEqual(side.read_bytes(), self.image, 'the side image is stored byte for byte')
        self.assertEqual(calls, ['https://github.com/xenios-jp/metal-shader-converter/releases/download/ios-4.0.3/'
                                 'libmetalirconverter.dylib'])
        self.assertEqual(result['sideImages'][0]['signatureFreeSha256'], self.mirror['signature_free_sha256'])
        self.assertFalse((self.root / 'dist/xenia/libmetalirconverter.dylib').exists())

    def test_the_real_verifier_refuses_an_artifact_that_is_not_the_pinned_one(self):
        other = self.root / 'other'
        other.mkdir()
        changed = core_pin_test.artifact(other, core_pin_test.core_binary(
            dependencies=('/usr/lib/libSystem.B.dylib', '@rpath/libmetalirconverter.dylib', '/usr/lib/libc++.1.dylib')))
        self.rewrite_pin(sha256=sha(changed.read_bytes()), bytes=changed.stat().st_size)
        with self.assertRaisesRegex(ValueError, 'engine verifier refused'):
            self.download(get=self.api(artifacts=[{'id': 3, 'name': self.name, 'expired': False, 'size_in_bytes':
                                                   changed.stat().st_size, 'digest': 'sha256:' + sha(changed.read_bytes())}]),
                          download=lambda artifact, path: shutil.copy(changed, path))

    def test_producer_authentication_refusals(self):
        cases = {
            'branch': dict(get=self.api(branch='Claude')),
            'workflow': dict(get=self.api(path='.github/workflows/other.yml')),
            'conclusion': dict(get=self.api(conclusion='failure')),
            'head differs from the artifact name': dict(get=self.api(head='1' * 40)),
            'two artifacts': dict(get=self.api(artifacts=[
                {'id': 3, 'name': self.name, 'expired': False, 'digest': 'sha256:' + sha(self.zip.read_bytes()),
                 'size_in_bytes': self.zip.stat().st_size}] * 2)),
            'no artifact': dict(get=self.api(artifacts=[])),
            'other artifact id': dict(get=self.api(artifacts=[
                {'id': 9, 'name': self.name, 'expired': False, 'digest': 'sha256:' + sha(self.zip.read_bytes()),
                 'size_in_bytes': self.zip.stat().st_size}])),
            'expired': dict(get=self.api(artifacts=[
                {'id': 3, 'name': self.name, 'expired': True, 'digest': 'sha256:' + sha(self.zip.read_bytes()),
                 'size_in_bytes': self.zip.stat().st_size}])),
            'no digest': dict(get=self.api(artifacts=[
                {'id': 3, 'name': self.name, 'expired': False, 'size_in_bytes': self.zip.stat().st_size}])),
            'digest differs': dict(get=self.api(artifacts=[
                {'id': 3, 'name': self.name, 'expired': False, 'digest': 'sha256:' + '0' * 64,
                 'size_in_bytes': self.zip.stat().st_size}])),
        }
        for label, options in cases.items():
            with self.subTest(label), self.assertRaises(ValueError):
                self.download(**options)

        class Detached:
            def is_ancestor(self, *_):
                return False
        with self.assertRaisesRegex(ValueError, 'not an ancestor'):
            self.download(repo=Detached())
        # a named producer branch is what is required; absent, the delivery branch
        value = self.make_manifest(producers={'engine': {'workflow': '.github/workflows/xenia-core.yml'}})
        self.download(manifest=value, get=self.api(branch=sd.BRANCH))
        with self.assertRaises(ValueError):
            self.download(manifest=value)

    def test_head_sha_of_the_pin_must_be_the_run_commit(self):
        self.rewrite_pin(headSha=NEXT_HEAD)
        self.download()
        self.rewrite_pin(headSha='2' * 40)
        with self.assertRaises(ValueError):
            self.download()

    def test_the_artifact_bytes_the_pin_and_the_verifier_are_checked(self):
        other = self.root / 'tampered.zip'
        other.write_bytes(self.zip.read_bytes() + b'x')
        with self.assertRaisesRegex(ValueError, 'pinned size or sha256'):
            self.download(download=lambda artifact, path: shutil.copy(other, path))
        with self.assertRaisesRegex(ValueError, 'changed after the freeze'):
            self.download(manifest=xenia_manifest())
        with self.assertRaises(ValueError):
            self.download(verify=lambda *a: sd.require(False, 'refused'))
        self.rewrite_pin(status='pending')
        with self.assertRaisesRegex(ValueError, 'not verified'):
            self.download()

    def test_the_side_image_must_be_the_pinned_one(self):
        patched = bytearray(self.image)
        patched[100] ^= 1
        with self.assertRaisesRegex(ValueError, 'pinned bytes or sha256'):
            self.download(image=bytes(patched))
        with self.assertRaisesRegex(ValueError, 'pinned bytes or sha256'):
            self.download(image=self.image + b'\0')
        # the right sha256 of a modified image is not enough: the signature-free digest is pinned as well
        modified = converter_test.ShaderConverterValidator.signed_image(payload=b'code' * 63 + b'cod3')
        source = json.loads((self.root / 'build-utils/xenia/source.json').read_text())
        source['shader_converter']['upstream_mirror'].update(bytes=len(modified), sha256=sha(modified))
        (self.root / 'build-utils/xenia/source.json').write_text(json.dumps(source))
        with self.assertRaisesRegex(ValueError, 'beyond its code signature'):
            self.download(image=modified)
        with self.assertRaises(ValueError):
            sd.engine_side_source('build-utils/xenia/source.json#shader_converter', self.root)

    def test_unsafe_and_overlapping_members_are_refused(self):
        for member in ('../escape', '/absolute', 'a\\b'):
            bad = self.root / 'bad.zip'
            with zipfile.ZipFile(bad, 'w') as archive:
                archive.writestr(member, 'x')
            with self.assertRaisesRegex(ValueError, 'Unsafe member'):
                sd.extract_engine_zip(bad, self.root / 'out', set())
        with self.assertRaisesRegex(ValueError, 'same member'):
            sd.extract_engine_zip(self.zip, self.root / 'out', set(sd.PINNED_ENGINE_CHECKS) | {'XeniaCore.json'})

    def test_several_producers_and_pin_shapes(self):
        pin = json.loads(self.pin_path.read_text())
        entry = {key: pin[key] for key in ('run', 'attempt', 'artifact', 'name', 'bytes', 'sha256')}
        second = dict(entry, artifact=5)
        spec = xenia_spec(producers={'engine': {'workflow': 'w.yml'}, 'second': {'workflow': 'w.yml'}})
        multi = dict(pin, producers={'engine': entry, 'second': second}, zips={'engine': entry['sha256']})
        self.assertEqual(sd.engine_pin_errors(spec, multi), [])
        self.assertTrue(sd.engine_pin_errors(spec, pin), 'a single-producer pin does not feed two producers')
        self.assertTrue(sd.engine_pin_errors(spec, dict(multi, zips={'engine': '0' * 64})))
        self.assertTrue(sd.engine_pin_errors(spec, dict(multi, producers={'engine': entry})))
        self.assertEqual(sd.engine_pin_errors(xenia_spec(), dict(pin, headSha=NEXT_HEAD, zips={'engine': entry['sha256']})), [])
        self.assertTrue(sd.engine_pin_errors(xenia_spec(), dict(pin, headSha='abc')))
        data = dict(pin, binaries=dict(pin['binaries'], **{'Resources/data.bin': {'sha256': 'b' * 64, 'bytes': 2}}))
        self.assertEqual(sd.engine_pin_errors(xenia_spec(), data), [])
        self.assertTrue(sd.engine_pin_errors(xenia_spec(), dict(pin, binaries={'x': {'sha256': 'b'}})))

    def test_an_absent_component_is_refused_and_726_has_none(self):
        with self.assertRaises(ValueError):
            sd.engine_download('xenia', manifests()[726], root=self.root)


PROTECTED_UPLOAD = './.github/actions/upload-protected-artifact'
ENGINE_GUARD = ('if python3 -B .github/diagnostics/standard_delivery.py engine-present xenia; then\n'
                '  python3 build-utils/configure_xenia_ios.py\n'
                'fi\n')
ENGINE_STEPS = {
    'detect': 'Detect pinned engine components',
    'prepare': 'Prepare and authenticate all components in parallel',
    'embed': 'Embed and verify pinned engine components',
}


class PinnedEngineWorkflow(unittest.TestCase):
    def order(self):
        return [item['name'] for item in steps('application')]

    def test_the_steps_exist_once_and_only_in_the_application_job(self):
        for name in ENGINE_STEPS.values():
            self.assertEqual(self.order().count(name), 1, name)
            for job in sd.JOB_NAMES:
                if job != 'application':
                    self.assertNotIn(name, [item['name'] for item in steps(job)])
        self.assertEqual(step('application', ENGINE_STEPS['detect'])['id'], 'engines')
        self.assertEqual(step('application', ENGINE_STEPS['detect'])['run'],
                         'python3 -B .github/diagnostics/standard_delivery.py engines')

    def test_every_engine_step_is_conditional_on_the_component(self):
        self.assertNotIn('if', step('application', ENGINE_STEPS['detect']))
        self.assertTrue(set(sd.CI_OPERATIONS) >= {'engines', 'engine-present', 'download-engine', 'verify-engine',
                                                  'embed-engine', 'prepare-engines', 'prepare-components',
                                                  'embed-engines', 'republish-prepare'})
        self.assertIn('standard_delivery.py prepare-components', step('application', ENGINE_STEPS['prepare'])['run'])
        self.assertIn('standard_delivery.py embed-engines ', step('application', ENGINE_STEPS['embed'])['run'])

    def test_the_order(self):
        order = self.order()
        index = order.index
        # prepare (download + verify) before the host is configured (configure_xenia_ios.py reads dist/xenia)
        self.assertLess(index('Install verified cached StikJIT interfaces'), index(ENGINE_STEPS['detect']))
        self.assertLess(index(ENGINE_STEPS['detect']), index(ENGINE_STEPS['prepare']))
        self.assertLess(index(ENGINE_STEPS['prepare']), index('Configure release host'))
        # embedded after the ARMSX2 and libretro dittos and the legal bundle (the checks read Legal/), before the
        # identity, the packaging, the signing and the sealing
        for earlier in ('Embed lazy-loaded ARMSX2 Core framework', 'Embed lazy-loaded libretro cores, MoltenVK and system assets',
                        'Embed legal, license and source notices', 'Compile Release device binary with measured AOT and Xcode phases'):
            self.assertLess(index(earlier), index(ENGINE_STEPS['embed']), earlier)
        for later in ('Wait for and authenticate the test jobs and the fresh delivery contract',
                      'Embed the build identity, the replaced Core proofs and exact retained provenance',
                      'Package the rebuilt application and retain current component identities',
                      'Seal every executable, framework and extension for SideStore'):
            self.assertGreater(index(later), index(ENGINE_STEPS['embed']), later)

    def test_the_jit_helper_is_configured_right_after_armsx2_and_only_with_the_component(self):
        text = step('application', 'Configure release host')['run']
        armsx2 = 'python3 build-utils/configure_armsx2_ios.py\n'
        self.assertEqual(text.count('configure_xenia_ios.py'), 1)
        self.assertIn(armsx2 + ENGINE_GUARD, text)
        self.assertLess(text.index('standard_delivery.py engine-present xenia'), text.index('configure_xenia_ios.py'))
        self.assertLess(text.index('configure_s2arm_ios.py\n'), text.index('pod install --project-directory=ios'))
        self.assertLess(text.index('configure_libretro_ios.py\n'), text.index('pod install --project-directory=ios'))
        self.assertLess(text.index('pod install --project-directory=ios'), text.index('configure_s2arm_ios.py check-pods'))
        self.assertLess(text.index('pod install --project-directory=ios'), text.index('configure_libretro_ios.py check-pods'))
        self.assertTrue((ROOT / 'build-utils/configure_xenia_ios.py').is_file())

    def test_the_embed_copies_byte_for_byte_and_never_rewrites_or_uploads_the_converter(self):
        run = step('application', ENGINE_STEPS['embed'])['run']
        self.assertIn('standard_delivery.py embed-engines build/ios/DolphinDerivedData/Build/Products/Release-iphoneos/Runner.app', run)
        helper_text = (ROOT / '.github/diagnostics/standard_delivery.py').read_text(encoding='utf-8')
        self.assertIn('def embed_engines(app):', helper_text)
        for tool in ('install_name_tool', 'strip ', 'lipo', 'codesign', 'vtool'):
            self.assertNotIn(tool, '\n'.join(step('application', name)['run'] for name in ENGINE_STEPS.values()))
        for item in steps('application'):
            if 'uses' in item and 'upload' in item['uses']:
                self.assertEqual(item['uses'], PROTECTED_UPLOAD, item['name'])
                self.assertNotIn('dist/xenia', str(item.get('with', {}).get('path')), item['name'])
                self.assertNotIn('libmetalirconverter', str(item.get('with', {}).get('path')), item['name'])
        self.assertEqual(sd.ENGINE_CACHE, 'build/standard-engine')
        for item in steps('application'):
            self.assertNotIn('upload-artifact@', item.get('uses', ''))

    def test_the_protection_checker_accepts_the_workflows(self):
        process = subprocess.run([sys.executable, '.github/ipa-protection/check_workflows.py'], cwd=ROOT,
                                 capture_output=True, timeout=300)
        self.assertEqual(process.returncode, 0, process.stdout + process.stderr)

    def test_the_embed_step_matches_the_component_spec(self):
        spec = xenia_spec()
        source = (ROOT / '.github/diagnostics/standard_delivery.py').read_text(encoding='utf-8')
        block = source.split('def embed_engines(app):', 1)[1].split('\ndef ', 1)[0]
        self.assertIn("spec['frameworks']", block)
        self.assertIn("spec['sideImages']", block)
        self.assertIn('engine_embed(key, manifest, app)', block)
        self.assertTrue(spec['frameworks'])

    def test_embed_rpcs3_core_lazy_detects_macho_headers(self):
        import importlib.util
        lazy_spec = importlib.util.spec_from_file_location('embed_rpcs3_core_lazy', ROOT / 'build-utils/embed_rpcs3_core_lazy.py')
        lazy = importlib.util.module_from_spec(lazy_spec)
        lazy_spec.loader.exec_module(lazy)
        with tempfile.TemporaryDirectory() as tmp:
            macho_file = Path(tmp) / 'Core'
            text_file = Path(tmp) / 'Info.plist'
            macho_file.write_bytes(b'\xcf\xfa\xed\xfe\x0c\x00\x00\x01')
            text_file.write_text('{"ok":true}')
            self.assertTrue(lazy.is_macho(macho_file))
            self.assertFalse(lazy.is_macho(text_file))

    def test_prepare_and_embed_engines_unified_helpers(self):
        from unittest import mock
        fake_manifest = {
            'components': {
                'dolphin': {'upstreamRevision': 'rev123'},
                'azahar_metal': {
                    'mode': 'pinned-engine',
                    'frameworks': ['Frameworks/AzaharMetalCore.framework'],
                    'image': 'Frameworks/AzaharMetalCore.framework/AzaharMetalCore',
                    'sideImages': [],
                    'legalFolders': ['Legal/AzaharMetal'],
                },
                'xenia': {
                    'mode': 'pinned-engine',
                    'frameworks': ['Frameworks/XeniaCore.framework'],
                    'image': 'Frameworks/XeniaCore.framework/XeniaCore',
                    'sideImages': [],
                    'legalFolders': ['Legal/XeniOS'],
                },
            }
        }
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / 'Runner.app'
            app.mkdir()
            (app / 'Frameworks/libmetalirconverter.dylib').parent.mkdir(parents=True)
            (app / 'Frameworks/libmetalirconverter.dylib').write_bytes(b'old-side')
            (root / 'dist/azahar_metal/AzaharMetalCore.framework').mkdir(parents=True)
            (root / 'dist/azahar_metal/AzaharMetalCore.framework/AzaharMetalCore').write_bytes(b'azahar-bin')
            (root / 'dist/xenia/XeniaCore.framework').mkdir(parents=True)
            (root / 'dist/xenia/XeniaCore.framework/XeniaCore').write_bytes(b'xenia-bin')
            (root / 'assets/legal/azahar_metal').mkdir(parents=True)
            (root / 'assets/legal/azahar_metal/LICENSE.txt').write_text('GPLv2')
            out = root / 'out'
            with mock.patch.object(sd, 'ROOT', root), \
                 mock.patch.object(sd, 'OUT', out), \
                 mock.patch.object(sd, 'ci_manifest', return_value=fake_manifest), \
                 mock.patch.object(sd, 'engine_download', side_effect=lambda k, m: {'pinSha256': f'{k}-pin'}) as dl, \
                 mock.patch.object(sd, 'engine_evidence', side_effect=lambda k, m: {'payloadFingerprint': f'{k}-fp'}) as ev, \
                 mock.patch.object(sd, 'engine_embed', side_effect=lambda k, m, a: {'identityFile': f'{k}.json'}) as emb:
                prep = sd.prepare_engines()
                self.assertEqual(prep['engines'], ['azahar_metal', 'xenia'])
                self.assertFalse(prep['s2armPrepareInstalled'])
                self.assertEqual(dl.call_count, 2)
                self.assertEqual(ev.call_count, 2)
                emb_res = sd.embed_engines(app)
                self.assertEqual(emb_res['engines'], ['azahar_metal', 'xenia'])
                self.assertEqual(emb.call_count, 2)
                self.assertEqual((app / 'Frameworks/AzaharMetalCore.framework/AzaharMetalCore').read_bytes(), b'azahar-bin')
                self.assertEqual((app / 'Frameworks/XeniaCore.framework/XeniaCore').read_bytes(), b'xenia-bin')
                self.assertEqual((app / 'Legal/AzaharMetal/LICENSE.txt').read_text(), 'GPLv2')
                self.assertFalse((app / 'Frameworks/libmetalirconverter.dylib').exists())


class PinnedEngineEmbed(EngineFixture):
    """Embedding, the app checks, the sealed inventory and the final IPA of a synthetic engine."""

    def setUp(self):
        super().setUp()
        self.download()
        shutil.copy(ROOT / 'build-utils/xenia/check_app_shader_converter.py', self.root / 'build-utils/xenia')
        (self.root / 'assets').symlink_to(ROOT / 'assets')
        self.app = self.root / 'Runner.app'
        shutil.copytree(self.root / 'dist/xenia/XeniaCore.framework', self.app / 'Frameworks/XeniaCore.framework')
        (self.app / 'Frameworks/libmetalirconverter.dylib').write_bytes(self.image)  # copied before signing
        (self.app / 'Runner').write_bytes(converter_test.dylib())
        for path in (ROOT / 'assets/legal/metal-shader-converter').iterdir():
            if path.name != 'license-sources.json':
                (self.app / 'Legal/MetalShaderConverter').mkdir(parents=True, exist_ok=True)
                (self.app / 'Legal/MetalShaderConverter' / path.name).write_bytes(path.read_bytes())
        (self.app / 'Legal/XeniOS').mkdir(parents=True)
        (self.app / 'Legal/XeniOS/LICENSE').write_text('BSD-3-Clause')

    def embed(self, **options):
        return sd.engine_embed('xenia', self.manifest, self.app, root=self.root, **options)

    def current(self):
        """The shape of the XeniOS 2.3.5 Core: no side image, no converter, the XeniOS notices only."""
        self.manifest = self.make_manifest(sideImages=[], legalFolders=['Legal/XeniOS'])
        (self.app / 'Frameworks/libmetalirconverter.dylib').unlink()
        shutil.rmtree(self.app / 'Legal/MetalShaderConverter')

    def test_the_embedded_engine_is_checked_and_its_identity_written(self):
        self.current()
        result = self.embed()
        identity = json.loads((self.app / 'Xenia-native-identity.json').read_text())
        pin = json.loads(self.pin_path.read_text())
        self.assertEqual(identity, result['identity'])
        self.assertEqual(identity['component'], 'xenia')
        self.assertEqual(identity['pin'], 'build-utils/xenia/core-pin.json')
        self.assertEqual(identity['pinSha256'], sha(self.pin_path.read_bytes()))
        self.assertEqual((identity['run'], identity['artifact']), (1, 3))
        self.assertEqual(identity['producers'], {'engine': {'run': 1, 'attempt': 1, 'artifact': 3}})
        self.assertEqual(identity['binaries'], {'ios-arm64': pin['binaries']['ios-arm64']['sha256']})
        self.assertEqual(identity['packagedFingerprint'], pin['packagedFingerprint'])
        self.assertEqual(identity['sideImages'], [])
        self.assertEqual(result['checks']['build-utils/xenia/check_app_shader_converter.py'],
                         'Shader converter use: OK (none shipped or loaded)')

    def test_a_side_image_is_embedded_byte_for_byte_and_recorded(self):
        # The manifests up to IPA 896 named Apple's shader converter as a side image; the mechanism stays.
        result = self.embed(run_checks=False)
        identity = json.loads((self.app / 'Xenia-native-identity.json').read_text())
        side = identity['sideImages'][0]
        self.assertEqual((side['path'], side['signatureFreeSha256']),
                         ('Frameworks/libmetalirconverter.dylib', self.mirror['signature_free_sha256']))
        self.assertEqual(side['sha256'], sha(self.image), 'the identity records the fetched bytes (before signing)')
        self.assertEqual(result['checks'], {})

    def test_refusals(self):
        framework = self.app / 'Frameworks/XeniaCore.framework/XeniaCore'
        original = framework.read_bytes()
        framework.write_bytes(original + b'\0')
        with self.assertRaisesRegex(ValueError, 'not the verified engine artifact'):
            self.embed()
        framework.write_bytes(original)
        (self.app / 'Frameworks/libmetalirconverter.dylib').write_bytes(self.image[:-1])
        with self.assertRaisesRegex(ValueError, 'not the fetched side image'):
            self.embed()
        (self.app / 'Frameworks/libmetalirconverter.dylib').write_bytes(self.image)
        shutil.rmtree(self.app / 'Legal/MetalShaderConverter')
        with self.assertRaisesRegex(ValueError, 'embed the legal bundle'):
            self.embed()

    def test_the_app_check_refuses_a_modified_side_image_a_shipped_converter_and_a_loader(self):
        modified = converter_test.ShaderConverterValidator.signed_image(payload=b'code' * 63 + b'cod3')
        (self.app / 'Frameworks/libmetalirconverter.dylib').write_bytes(modified)
        with self.assertRaisesRegex(ValueError, 'not the fetched side image'):
            self.embed(run_checks=False)
        self.current()
        self.embed()
        (self.app / 'Frameworks/libmetalirconverter.dylib').write_bytes(self.image)
        with self.assertRaisesRegex(ValueError, 'ships no shader converter'):
            self.embed()
        (self.app / 'Frameworks/libmetalirconverter.dylib').unlink()
        (self.app / 'PlugIns/Other.appex').mkdir(parents=True)
        (self.app / 'PlugIns/Other.appex/Other').write_bytes(core_pin_test.core_binary(
            dependencies=('/usr/lib/libSystem.B.dylib', '@rpath/libmetalirconverter.dylib')))
        with self.assertRaisesRegex(ValueError, 'Other loads the shader converter'):
            self.embed()

    def test_the_payload_rule_and_the_evidence(self):
        pin = json.loads(self.pin_path.read_text())
        image = XENIA_IMAGE
        evidence = sd.engine_evidence('xenia', self.manifest, {}, root=self.root)
        self.assertEqual(evidence['payloadFingerprint'], pin['packagedFingerprint'])
        self.assertEqual(sd.engine_evidence('xenia', self.manifest, {image: 'other'}, root=self.root)['pinSha256'],
                         evidence['pinSha256'])
        with self.assertRaisesRegex(ValueError, 'new to the delivery'):
            sd.engine_evidence('xenia', self.manifest, {image: pin['packagedFingerprint']}, root=self.root)
        unchanged = self.make_manifest(unchangedFromBase=True)
        unchanged['images']['retained']['xenia'] = [XENIA_IMAGE, XENIA_DYLIB]
        sd.engine_evidence('xenia', unchanged, {image: pin['packagedFingerprint']}, root=self.root)
        with self.assertRaises(ValueError):
            sd.engine_evidence('xenia', unchanged, {image: 'other'}, root=self.root)
        # a file that is not the pinned one
        (self.root / 'dist/xenia/XeniaCore.framework/XeniaCore').write_bytes(self.binary + b'\0')
        with self.assertRaisesRegex(ValueError, 'not a pinned binary'):
            sd.engine_evidence('xenia', self.manifest, root=self.root)
        (self.root / 'dist/xenia/XeniaCore.framework/XeniaCore').write_bytes(self.binary)
        # a changed side image is refused by its digests
        (self.root / 'dist/xenia-side/libmetalirconverter.dylib').write_bytes(self.image[:-1])
        with self.assertRaisesRegex(ValueError, 'pinned bytes or sha256'):
            sd.engine_evidence('xenia', self.manifest, root=self.root)

    def test_data_files_of_the_pin_are_compared_by_bytes_and_only_macho_gets_the_fingerprint_rule(self):
        pin = json.loads(self.pin_path.read_text())
        data = b'plain data'
        (self.root / 'dist/xenia/Resources').mkdir()
        (self.root / 'dist/xenia/Resources/table.bin').write_bytes(data)
        binaries = dict(pin['binaries'], **{'Resources/table.bin': {'sha256': sha(data), 'bytes': len(data),
                                                                    'fingerprint': 'c' * 64}})
        self.rewrite_pin(binaries=binaries)
        sd.engine_evidence('xenia', self.manifest, root=self.root)  # not a Mach-O: no fingerprint rule
        (self.root / 'dist/xenia/Resources/table.bin').write_bytes(data + b'!')
        with self.assertRaisesRegex(ValueError, 'pinned engine file differs'):
            sd.engine_evidence('xenia', self.manifest, root=self.root)
        macho = core_pin_test.core_binary()
        (self.root / 'dist/xenia/Resources/table.bin').write_bytes(macho)
        binaries['Resources/table.bin'] = {'sha256': sha(macho), 'bytes': len(macho), 'fingerprint': 'c' * 64}
        self.rewrite_pin(binaries=binaries)
        with self.assertRaisesRegex(ValueError, 'Mach-O differs'):
            sd.engine_evidence('xenia', self.manifest, root=self.root)

    def sealed(self):
        pin = json.loads(self.pin_path.read_text())
        return {XENIA_IMAGE: pin['packagedFingerprint'], XENIA_DYLIB: 'd' * 64, 'Runner': 'e' * 64}

    def test_the_sealed_inventory_rule(self):
        original = sd.engine_pin
        sd.engine_pin = lambda spec, root=ROOT: original(spec, self.root)
        self.addCleanup(setattr, sd, 'engine_pin', original)
        self.assertEqual(sd.engine_inventory(self.manifest, self.sealed()), 1)
        for broken in ({**self.sealed(), XENIA_IMAGE: 'f' * 64},
                       {k: v for k, v in self.sealed().items() if k != XENIA_DYLIB},
                       {k: v for k, v in self.sealed().items() if k != XENIA_IMAGE}):
            with self.assertRaises(ValueError):
                sd.engine_inventory(self.manifest, broken)
        self.assertEqual(sd.engine_inventory(manifests()[726], self.sealed()), 0)

    def test_the_inventory_names_come_from_images_added(self):
        names = (set(self.manifest['images']['baseImages']) - set(self.manifest['images']['removed'])) | \
            set(self.manifest['images']['added'])
        self.assertLessEqual({XENIA_IMAGE, XENIA_DYLIB}, names)
        self.assertEqual(sd.validate_inventory(sorted(names), self.manifest), len(names))
        with self.assertRaises(ValueError):
            sd.validate_inventory(sorted(names - {XENIA_DYLIB}), self.manifest)

    def archive(self, image=None, side=None, identity=None):
        buffer = io.BytesIO()
        prefix = sd.APP_ROOT
        pin = json.loads(self.pin_path.read_text())
        if identity is None:
            identity = sd.engine_identity('xenia', self.manifest, self.root)
        with zipfile.ZipFile(buffer, 'w') as archive:
            archive.writestr(prefix + XENIA_IMAGE, image or self.binary)
            archive.writestr(prefix + XENIA_DYLIB, side or converter_test.ShaderConverterValidator.signed_image(
                signature=b'Z' * 4096, linkedit_size=0x5000))
            archive.writestr(prefix + 'Xenia-native-identity.json', json.dumps(identity))
        self.assertTrue(pin)
        return zipfile.ZipFile(io.BytesIO(buffer.getvalue()))

    def test_the_final_ipa(self):
        original = sd.engine_pin
        sd.engine_pin = lambda spec, root=ROOT: original(spec, self.root)
        self.addCleanup(setattr, sd, 'engine_pin', original)
        converter = sd.converter_module(self.root)
        original_converter = sd.converter_module
        sd.converter_module = lambda root=ROOT: converter
        self.addCleanup(setattr, sd, 'converter_module', original_converter)
        evidence = sd.engine_evidence('xenia', self.manifest, root=self.root)
        original_side = sd.engine_side_source
        sd.engine_side_source = lambda source, root=ROOT: original_side(source, self.root)
        self.addCleanup(setattr, sd, 'engine_side_source', original_side)
        result = sd.engine_ipa(self.archive(), sd.APP_ROOT, 'xenia', self.manifest, evidence, self.root)
        self.assertEqual(result['sideImages'], [XENIA_DYLIB])
        modified = converter_test.ShaderConverterValidator.signed_image(payload=b'code' * 63 + b'cod3')
        refused = {
            'side image': dict(side=modified),
            'engine image': dict(image=core_pin_test.core_binary(exports=['_NeoXenia_GetAPI', '_x'])),
            'identity': dict(identity={'component': 'xenia'}),
        }
        for label, options in refused.items():
            with self.subTest(label), self.assertRaises(ValueError):
                sd.engine_ipa(self.archive(**options), sd.APP_ROOT, 'xenia', self.manifest, evidence, self.root)


class PinnedEngineAbsent(unittest.TestCase):
    """A manifest without a pinned-engine component behaves as before."""

    def test_726_is_untouched(self):
        manifest = manifests()[726]
        self.assertEqual(sd.manifest_errors(manifest), [])
        self.assertEqual(sd.engine_components(manifest), {})
        self.assertEqual(sd.engine_receipts(manifest, {}), {})
        self.assertEqual(sd.engine_inventory(manifest, {}), 0)
        self.assertEqual(set(sd.image_expectations(manifest)), {'retained', 'replaced', 'mustChange', 'added', 'removed'})
        self.assertNotIn('xenia', manifest['components'])
        self.assertNotIn('pinned-engine', {spec['mode'] for spec in manifest['components'].values()})

    def test_decisions_do_not_depend_on_the_kind(self):
        manifest = manifests()[726]
        names = set(manifest['images']['baseImages']) - set(manifest['images']['removed']) | set(manifest['images']['added'])
        self.assertEqual(sd.validate_inventory(sorted(names), manifest), len(names))
        self.assertEqual(sd.pinned_payload_rule(manifest, 'melonx', 'a', 'b'), True)
        for build, other in manifests().items():
            if build <= 726:  # manifests written before the kind existed (727 is the first to declare it)
                self.assertEqual(sd.engine_components(other), {}, build)
            self.assertEqual(sd.manifest_errors(other), [], build) if other['status'] == 'frozen' else None

    def test_the_engine_operations_exist_but_need_the_component(self):
        self.assertTrue({'engines', 'engine-present', 'download-engine', 'verify-engine', 'embed-engine'} <=
                        set(sd.OPERATIONS))
        with self.assertRaises(ValueError):
            sd.engine_embed('xenia', manifests()[726], Path('/nonexistent'))


class EffectiveTree611(unittest.TestCase):
    def test_replay_of_the_build_history(self):
        _, manifest = current_manifest()
        tree = effective_of_head()
        self.assertEqual(tree['conflicts'], [])
        self.assertEqual(tree['missing'], [])
        if manifest['status'] == 'draft':
            # The freeze refuses these; a draft only reports them.
            for item in tree['unclassified']:
                print(f"\nTo classify before the freeze: {item['commit'][:12]} {item['subject']} "
                      f"({item['productPaths']} product paths)", flush=True)
        else:
            self.assertEqual(tree['unclassified'], [], 'A frozen manifest classifies every product commit')
        if manifest['status'] == 'frozen':
            product = manifest['product']
            self.assertEqual(product['effective'], tree['effectiveRecords'])
            self.assertEqual(product['restore'], tree['restoreRecords'])
            self.assertEqual(product['effectiveDigest'], tree['effectiveDigest'])
            self.assertEqual(product['recipeDefinitionSHA256'], sd.recipe_definition_sha())

    def test_source_only_work_is_restored_for_611(self):
        build, manifest = current_manifest()
        if build != 611:
            self.skipTest('611-specific expectations')
        tree = effective_of_head()
        restore = tree['restoreRecords']
        deferred = tree['deferred'][B06888A9]
        pending = {path for item in tree['unclassified'] for path in item['paths']}
        self.assertEqual(sorted(restore), sorted(set(deferred) | pending),
                         'Exactly the deferred b06888a9 product paths (and paths of commits still to classify) differ')
        entries = REPO.entries(REVIEWED_RA)
        for path in [p for p in deferred if p.startswith('lib/l10n/app_locale')] + [
                'packages/rpcs3_internal_bridge/ios/Classes/Rpcs3Achievements.mm']:
            self.assertEqual(restore[path]['gitBlob'], entries[path][1], path)
        added = [p for p, e in restore.items() if e is None]
        self.assertTrue(added and all(p not in entries for p in added))
        self.assertTrue(any(p.startswith('packages/libretro_internal_bridge/ios/ThirdParty/libchdr/') for p in added))
        self.assertNotIn('lib/l10n/game_box_locale.dart', restore)
        self.assertEqual(tree['effective']['lib/l10n/game_box_locale.dart'], REPO.entries(GAME_BOX)['lib/l10n/game_box_locale.dart'])

    def test_inherited_deferral_for_612(self):
        build, manifest = current_manifest()
        if build != 612:
            self.skipTest('612-specific expectations')
        tree = effective_of_head()
        base = json.loads(REPO.show(manifest['base']['source'], sd.manifest_path(611)))
        self.assertEqual(tree['baseEffectiveDigest'], base['product']['effectiveDigest'])
        deferred = set(base['product']['deferred'][B06888A9])
        restore = tree['restoreRecords']
        pending = {path for item in tree['unclassified'] for path in item['paths']}
        self.assertEqual(set(restore) - pending, deferred, '612 restores exactly the deferral inherited from 611')
        self.assertEqual({p: restore[p] for p in deferred}, {p: base['product']['restore'][p] for p in deferred})
        self.assertFalse(set(tree['effectiveRecords']) & deferred)
        self.assertEqual([c['commit'] for c in tree['commits'] if c['commit'] == B06888A9], [])

    def test_group_commands_exist_in_the_effective_tree(self):
        _, manifest = current_manifest()
        tree = effective_of_head()
        reader = sd.EffectiveReader(REPO, tree['effective'])
        for group in sd.TEST_GROUPS:
            commands = sd.expand_commands(group, manifest['tests'][group], reader.listing)
            if manifest['status'] == 'frozen':
                self.assertEqual(manifest['tests'][group]['commands'], commands, group)
            missing = [p for p in sd.command_inputs(commands) if not (reader.exists(p) or
                       (sd.is_recipe(p) and (ROOT / p).exists()))]
            self.assertEqual(missing, [], group)

    def test_embedded_recipe_inputs_cover_the_legal_bundle(self):
        tree = effective_of_head()
        reader = sd.EffectiveReader(REPO, tree['effective'])

        def constants(path, names):
            module = ast.parse(reader.read(path))
            found = {}
            for node in module.body:
                if isinstance(node, ast.Assign) and isinstance(node.targets[0], ast.Name) and node.targets[0].id in names:
                    found[node.targets[0].id] = ast.literal_eval(node.value)
            return found
        legal = constants('build-utils/embed_legal_bundle.py', {'CATALOG_CREDIT_DOCUMENTS'})
        evidence = constants('build-utils/collect_build_source_evidence.py', {'SOURCE_DOCUMENTS', 'SOURCE_EVIDENCE'})
        needed = {'LICENSE.md', 'NOTICE.md', 'docs/LEGAL_AND_CREDITS.md'}
        needed |= {'docs/' + n for n in legal['CATALOG_CREDIT_DOCUMENTS'] + evidence['SOURCE_DOCUMENTS']}
        needed |= {'docs/evidence/' + n for n in evidence['SOURCE_EVIDENCE']}
        needed |= set(re.findall(r'cp (docs/\S+) build/delivery-artifact/', WORKFLOW.read_text()))
        self.assertTrue(needed <= set(sd.EMBEDDED_RECIPE_FILES), sorted(needed - set(sd.EMBEDDED_RECIPE_FILES)))
        self.assertIn('docs/licenses/cheats', reader.read('build-utils/embed_legal_bundle.py').decode())
        self.assertTrue(all(sd.is_embedded_recipe_input('docs/licenses/cheats/' + n) for n in ('README.md', 'x.json')))
        for name in sd.EMBEDDED_RECIPE_FILES:
            self.assertTrue((ROOT / name).is_file(), name)


class PocketSkinRevisionReview(unittest.TestCase):
    """720, 10 November 2026: PR 166 and PR 167 rebuilt six Pocket packs in place and the declaration chain of the
    application refused the effective tree ("Pocket board Originals added packs differ from the review"). The revision
    review binds every rebuilt pack to the identity an earlier review gave it. 722: PR 169 rebuilt the same six packs
    again; a second revision review binds each to the identity of the first, and only the last revision is checked
    against the catalog. 724: PR 170 rebuilt four of them a third time (precise pressed states); a third revision
    review binds each to the identity of the second. 725: PR 171 rebuilt the two rendered packs (pressed buttons on
    their drawn outline); a fourth revision review binds each to the identity the third kept for it."""

    REVIEWS = ('docs/evidence/pocket-skins-framing-press-declarations-2026-11-10.json',
               'docs/evidence/pocket-skins-native-ratio-declarations-2026-11-10.json',
               'docs/evidence/pocket-skins-press-precision-declarations-2026-11-10.json',
               'docs/evidence/pocket-skins-pocket-press-declarations-2026-11-11.json')
    CATALOG = 'assets/skins/pocket/catalog.json'

    def setUp(self):
        self.present = [name for name in self.REVIEWS if (ROOT / name).is_file()]
        if not self.present:
            self.skipTest('no Pocket skin revision review in this tree')
        # The last revision is the one the catalog must match.
        self.REVIEW = self.present[-1]
        import importlib.util
        spec = importlib.util.spec_from_file_location('source_evidence_revision',
                                                      ROOT / 'build-utils/collect_build_source_evidence.py')
        self.evidence = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.evidence)
        tree = effective_of_head()
        self.reader = sd.EffectiveReader(REPO, tree['effective'])
        _, manifest = current_manifest()
        head = manifest['product'].get('freezeCommit') or REPO.commit('HEAD')
        self.paths = set(tree['effective']) | {path for path in REPO.entries(head) if sd.is_recipe(path)}
        self.paths |= set(self.present)
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        for path in self.paths:
            (self.root / path).parent.mkdir(parents=True, exist_ok=True)
            (self.root / path).touch()
        self.cache, self.overrides = {}, {}

    def read(self, root, path):
        """The collector's read_input on the effective tree: product paths as the freeze restores them, recipe paths
        from the checkout; an override stands for a changed file."""
        relative = Path(path).resolve().relative_to(Path(root).resolve()).as_posix()
        if not Path(path).is_file():
            raise SystemExit('Source evidence is not a repository file: ' + relative)
        if relative in self.overrides:
            return self.overrides[relative]
        if relative not in self.cache:
            data = self.reader.read(relative) if sd.is_product(relative) else None
            self.cache[relative] = data if data is not None else (ROOT / relative).read_bytes()
        return self.cache[relative]

    def collect(self, overrides=None, absent=()):
        from unittest import mock
        self.overrides = dict(overrides or {})
        for path in absent:
            (self.root / path).unlink()
        try:
            with mock.patch.object(self.evidence, 'read_input', self.read):
                return self.evidence.repository_inputs(self.root)
        finally:
            for path in absent:
                (self.root / path).touch()

    def test_the_rebuilt_packs_pass_only_through_their_revision_review(self):
        review = json.loads(self.read(self.root, self.root / self.REVIEW))
        bundle = review['bundled_assets']
        catalog_raw = self.read(self.root, self.root / self.CATALOG)
        self.assertEqual(bundle['catalog_sha256'], sha(catalog_raw))
        self.assertEqual(len(bundle['revised_skins']) + len(bundle['unchanged_skins']), bundle['catalog_skins'])
        self.assertTrue('pubspec.lock' in self.collect(), 'the effective tree does not pass its declaration chain')

        # Before the revision review existed: the same tree is refused by the first earlier review of a rebuilt pack.
        with self.assertRaisesRegex(SystemExit, 'differ from the review|catalog changed since review'):
            self.collect(absent=[self.REVIEW])

        def changed_review(edit):
            value = json.loads(json.dumps(review))
            edit(value['bundled_assets'])
            return {self.REVIEW: json.dumps(value).encode()}

        # A revision that does not name the identity the earlier review gave the pack binds nothing.
        bound = sorted(set(bundle['revised_skins']) & {'switch-pocket', 'ps2-pocket-original', 'wii-pocket-original',
                                                       'gamecube-pocket-original'})
        if bound:
            with self.assertRaisesRegex(SystemExit, 'does not bind the reviewed pack: ' + bound[0]):
                self.collect(changed_review(lambda b: b['revised_skins'][bound[0]]['previous'].update(sha256='0' * 64)))
        else:
            # 725: the two rendered packs are in no added-pack review; their identity is the one the revision before
            # kept for them, and that revision refuses another one.
            self.assertGreater(len(self.present), 1, 'a first revision must rebuild a pack with an identity review')
            bound = sorted(bundle['revised_skins'])
            with self.assertRaisesRegex(SystemExit, 'packs differ from the review'):
                self.collect(changed_review(lambda b: b['revised_skins'][bound[0]]['previous'].update(sha256='0' * 64)))
        # A pack the catalog holds at another identity than the revision reviewed.
        with self.assertRaisesRegex(SystemExit, 'differ'):
            self.collect(changed_review(lambda b: b['revised_skins'][bound[0]].update(size=1)))
        # A revision that leaves a pack of the catalog out.
        with self.assertRaisesRegex(SystemExit, 'differ'):
            self.collect(changed_review(lambda b: b['unchanged_skins'].clear() if b['unchanged_skins']
                                        else b['revised_skins'].pop(bound[0])))
        # The catalog moved after the review.
        with self.assertRaisesRegex(SystemExit, 'catalog changed since review'):
            self.collect({self.CATALOG: catalog_raw + b'\n'})
        # An archive that is not the one the catalog and the review name.
        archive = bundle['revised_skins'][bound[0]]['archiveAsset']
        with self.assertRaisesRegex(SystemExit, 'archive differs from the catalog'):
            self.collect({archive: self.read(self.root, self.root / archive) + b'x'})
        # And the unchanged tree still passes after the controls.
        self.assertTrue('pubspec.lock' in self.collect())

    def test_a_later_revision_is_bound_to_the_one_before(self):
        if len(self.present) < 2:
            self.skipTest('a single Pocket skin revision review in this tree')
        first, last = self.present[-2], self.present[-1]
        later = json.loads(self.read(self.root, self.root / last))
        self.assertEqual(later['baseline_inventory'], first)
        self.assertTrue('pubspec.lock' in self.collect())
        # A later revision without the one before it binds nothing.
        with self.assertRaisesRegex(SystemExit, 'lacks the revision before it'):
            self.collect(absent=[first])
        # The earlier revision edited after the later one bound it (its digest is the later one's baseline).
        earlier = json.loads(self.read(self.root, self.root / first))
        earlier['scope'] += ' '
        with self.assertRaisesRegex(SystemExit, 'different baseline or dependency scope'):
            self.collect({first: json.dumps(earlier).encode()})

        def changed_later(edit):
            value = json.loads(json.dumps(later))
            edit(value['bundled_assets'])
            return {last: json.dumps(value).encode()}

        # A pack the later revision rebuilds from an identity the earlier revision did not give it.
        rebuilt = sorted(later['bundled_assets']['revised_skins'])[0]
        with self.assertRaisesRegex(SystemExit, 'differ from the review|does not bind the reviewed pack'):
            self.collect(changed_later(lambda b: b['revised_skins'][rebuilt]['previous'].update(sha256='0' * 64)))
        # A later revision that does not start from the earlier revision's catalog.
        with self.assertRaisesRegex(SystemExit, 'catalog changed since review'):
            self.collect(changed_later(lambda b: b.update(previous_catalog_sha256='0' * 64)))
        self.assertTrue('pubspec.lock' in self.collect())


class Groups(unittest.TestCase):

    def test_unexecuted_suites_cannot_claim_success_or_reused_evidence(self):
        current = dict(source='a' * 40, run=11, attempt=1)
        job = dict(name='native', head_sha=current['source'], run_id=11, run_attempt=1,
                   status='completed', conclusion='skipped', id=22)
        spec = dict(mode='not-run', reason='Maintainer requested build only', commands=[])
        manifest = dict(tests={'native': spec})
        receipt = sd.unexecuted_evidence('native', manifest, current, job)
        self.assertEqual(receipt['result'], 'not-run')
        self.assertFalse(receipt['fullRegressionSuiteExecuted'])
        self.assertNotIn('artifact', receipt)
        self.assertEqual(sd.expand_commands('native', spec, lambda _: []), [])
        for changed in (dict(job, conclusion='success'), dict(job, head_sha='b' * 40)):
            with self.assertRaises(ValueError):
                sd.unexecuted_evidence('native', manifest, current, changed)
        with self.assertRaises(ValueError):
            sd.expand_commands('native', dict(spec, reuse={'run': 11}), lambda _: [])


    def test_base_commands_are_the_610_groups(self):
        import rewind610_checks as checks610
        groups = sd.base_groups()
        for group in sd.TEST_GROUPS:
            self.assertEqual([name for name, _ in groups[group]], checks610.command_names(group))
            for (name, argv), (_, old) in zip(groups[group], checks610.GROUPS[group]):
                self.assertEqual(argv, list(sd.CONTRACT_TEST) if name == 'delivery-contract-tests' else list(old))

    def test_611_additions(self):
        build, manifest = current_manifest()
        if build != 611:
            self.skipTest('611-specific expectations')
        tree = effective_of_head()
        reader = sd.EffectiveReader(REPO, tree['effective'])
        flutter = dict((n, a) for n, a in sd.expand_commands('flutter', manifest['tests']['flutter'], reader.listing))
        boxes = sorted(p for p in tree['effective'] if re.fullmatch(r'test/game_box[^/]*_test\.dart', p))
        self.assertGreaterEqual(len(boxes), 19)
        self.assertTrue(set(boxes) <= set(flutter['flutter-behavior']))
        for root in ('packages/rpcs3_internal_bridge/lib', 'lib/services/game_box', 'lib/screens/game_box',
                     'lib/widgets/game_box', 'lib/l10n/game_box_locale.dart', 'lib/repositories/game_repository.dart',
                     'lib/screens/game_screen/game_settings_dialog/game_settings_scrapping_tab.dart'):
            self.assertIn(root, flutter['flutter-analysis'])
        for name, script in (('storage-contract', 'test/storage_contract_test.py'),
                             ('localization-12-locales', 'test/localization_12_locale_coverage_test.py'),
                             ('rpcs3-retroachievements', 'test/rpcs3_retroachievements_test.py')):
            self.assertEqual(flutter[name], ['python3', '-B', script])
        native = dict(sd.expand_commands('native', manifest['tests']['native'], reader.listing))
        self.assertEqual(native['rpcs3-retroachievements-apple-clang'], ['python3', '-B', 'test/rpcs3_retroachievements_test.py'])
        # 611's inputs changed since 610, so both groups first ran fresh; a recipe-only retry may then reuse
        # those passed jobs (AGENTS.md), which requires a complete pin to a 611 run on this branch.
        for group in sd.TEST_GROUPS:
            mode = manifest['tests'][group]['mode']
            self.assertIn(mode, ('fresh', 'reuse'))
            if mode == 'reuse':
                pin = manifest['tests'][group]['reuse']
                self.assertEqual(set(pin), {'source', 'manifest', 'run', 'attempt', 'job', 'artifact', 'artifactName',
                                            'sha256', 'bytes'})
                self.assertEqual(pin['manifest'], 'build-utils/delivery/611.json')
                self.assertTrue(pin['artifactName'].startswith('RewindBox-Build611-' + pin['source']))
                self.assertTrue(pin['artifactName'].endswith('-tests-' + group))

    def test_612_additions(self):
        build, manifest = current_manifest()
        if build != 612:
            self.skipTest('612-specific expectations')
        tree = effective_of_head()
        reader = sd.EffectiveReader(REPO, tree['effective'])
        for group, name in (('flutter', 'rpcs3-graphics-tests-612'), ('native', 'rpcs3-graphics-tests-612-apple')):
            commands = dict(sd.expand_commands(group, manifest['tests'][group], reader.listing))
            self.assertEqual(commands[name], ['python3', '-B', 'test/rpcs3_graphics_tests612_test.py'])
            self.assertEqual(manifest['tests'][group]['mode'], 'fresh', '612 changes product inputs of both groups')

    def test_a_group_runs_an_identical_command_once(self):
        """616..718: test/rpcs3_diagnostics546_native_test.py ran twice in the native job, as
        rpcs3-timeline-613-foundation and rpcs3-timeline-616-foundation, with the same log bytes in 694 and
        718 (cbed30fc...). An addition repeating an argv of its own group (base or added) is refused; the
        same script in the other group stays allowed (another runner and toolchain)."""
        listing = lambda prefix: []
        for frozen in (sd.manifest_path(694), sd.manifest_path(718)):
            old = json.loads(REPO.show('91163e21caa224883ce9e39520f5b97f8407c7f8', frozen))
            with self.assertRaisesRegex(ValueError, 'rpcs3-timeline-616-foundation repeats the identical command '
                                                    'rpcs3-timeline-613-foundation'):
                sd.expand_commands('native', old['tests']['native'], listing)
        base = sd.base_groups()['native'][0]
        with self.assertRaisesRegex(ValueError, 'repeats the identical command ' + base[0]):
            sd.expand_commands('native', {'additions': {'commands': [['again', list(base[1])]]}}, listing)
        spec = {'additions': {'commands': [['one', ['python3', '-B', 'test/x_test.py']],
                                           ['two', ['python3', '-B', 'test/x_test.py', '--other']]]}}
        self.assertEqual([n for n, _ in sd.expand_commands('native', spec, listing)][-2:], ['one', 'two'])
        flutter = sd.base_groups()['flutter']
        script = next(argv for _, argv in flutter if argv[:2] == ['python3', '-B'])
        sd.expand_commands('native', {'additions': {'commands': [['cross', list(script)]]}}, listing)

    def test_recipe_reads_of_the_groups(self):
        """The reuse guard compares every recipe file a group may read (scripts it runs, diagnostics
        modules its tests import, recipe paths quoted there); the always-rerun contract is excluded."""
        _, manifest = current_manifest()
        tree = effective_of_head()
        reader = sd.EffectiveReader(REPO, tree['effective'])
        for group in sd.TEST_GROUPS:
            commands = sd.expand_commands(group, manifest['tests'][group], reader.listing)
            reads = sd.recipe_reads(REPO, 'HEAD', commands)
            if manifest['tests'][group]['mode'] == 'not-run':
                self.assertEqual(commands, [])
                self.assertEqual(reads, [])
                continue
            self.assertEqual(reads, sorted(set(reads)))
            self.assertTrue(all(sd.is_recipe(path) for path in reads))
            for excluded in ('test/standard_delivery_contract_test.py', '.github/diagnostics/standard_delivery.py',
                             sd.WORKFLOW, sd.manifest_path(manifest['build'])):
                self.assertNotIn(excluded, reads, group)
            if group == 'native':
                self.assertIn('.github/diagnostics/rewind608_checks.py', reads)
                self.assertIn('.github/diagnostics/rewind610_checks.py', reads)
            print(f'\n{group}: the reuse guard compares {len(reads)} recipe files read by its commands', flush=True)


class ReuseGuard(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix='standard-reuse-')
        self.git = Git(self.directory.name)
        self.repo = sd.Repo(self.directory.name)
        g = self.git
        g.write('lib/a.dart', 'a')
        g.write('.github/diagnostics/helper.py', 'import other\n')
        g.write('.github/diagnostics/other.py', 'VALUE = 1\n')
        self.commands = [['helper', ['python3', '-B', '.github/diagnostics/helper.py']],
                         ['unit', ['python3', '-B', 'test/unit_test.py']]]
        g.write('test/unit_test.py', 'print(1)\n')
        self.tested = dict(schema=1, build=900, product=dict(effectiveDigest='e' * 64),
                           tests=dict(flutter=dict(mode='fresh', commands=self.commands)))
        g.write('build-utils/delivery/900.json', json.dumps(self.tested))
        self.source = g.commit('tested run')
        self.current = copy.deepcopy(self.tested)
        self.current['tests']['flutter'].update(mode='reuse', reuse=dict(
            source=self.source, run=7, attempt=1, job=8, artifact=9, bytes=100, sha256='a' * 64,
            artifactName=sd.artifact_name(900, self.source, 1, 'tests-flutter'), manifest='build-utils/delivery/900.json'))
        g.write('build-utils/delivery/900.json', json.dumps(self.current))
        g.write('docs/retry.md', 'recipe-only retry')
        self.head = g.commit('retry')

    def tearDown(self):
        self.directory.cleanup()

    def api(self, **changes):
        responses = {
            'actions/runs/7/attempts/1': dict(id=7, head_sha=self.source, head_branch='Claude', path=sd.WORKFLOW,
                                              run_attempt=1, event='push'),
            'actions/jobs/8': dict(id=8, name='flutter', head_sha=self.source, run_id=7, run_attempt=1,
                                   status='completed', conclusion='success',
                                   steps=[dict(name=n, conclusion='success') for n in sd.REQUIRED_STEPS['flutter']]),
            'actions/artifacts/9': dict(id=9, name=sd.artifact_name(900, self.source, 1, 'tests-flutter'),
                                        digest='sha256:' + 'a' * 64, size_in_bytes=100, expired=False,
                                        workflow_run=dict(id=7, head_sha=self.source)),
        }
        for endpoint, update in changes.items():
            responses[endpoint] = dict(responses[endpoint], **update)
        return lambda endpoint: copy.deepcopy(responses[endpoint])

    def guard(self, manifest=None, get=None, head=None):
        return sd.reuse_guard('flutter', manifest or self.current, self.repo, get or self.api(), head or self.head)

    def test_identical_effective_tree_is_reused(self):
        value = self.guard()
        self.assertEqual(value['evidenceMode'], 'reused-identical-effective-tree')
        self.assertEqual(sorted(value['recipeReads']), ['.github/diagnostics/helper.py', '.github/diagnostics/other.py'])

    def test_refusals(self):
        steps_missing = [dict(name='Run source contracts and Flutter behavior', conclusion='success')]
        for get in (self.api(**{'actions/jobs/8': dict(conclusion='failure')}),
                    self.api(**{'actions/jobs/8': dict(name='native')}),
                    self.api(**{'actions/jobs/8': dict(steps=steps_missing)}),
                    self.api(**{'actions/artifacts/9': dict(expired=True)}),
                    self.api(**{'actions/artifacts/9': dict(digest='sha256:' + 'b' * 64)}),
                    self.api(**{'actions/runs/7/attempts/1': dict(path='.github/workflows/other.yml')})):
            with self.assertRaises(ValueError):
                self.guard(get=get)
        other = copy.deepcopy(self.current)
        other['product']['effectiveDigest'] = 'f' * 64
        with self.assertRaises(ValueError):
            self.guard(manifest=other)
        other = copy.deepcopy(self.current)
        other['tests']['flutter']['commands'] = self.commands[:1]
        with self.assertRaises(ValueError):
            self.guard(manifest=other)
        self.git.write('.github/diagnostics/other.py', 'VALUE = 2\n')
        changed = self.git.commit('a recipe module the group reads changed')
        with self.assertRaises(ValueError):
            self.guard(head=changed)

    def test_the_tested_source_must_be_an_ancestor(self):
        self.git.run('checkout', '-q', '--orphan', 'unrelated')
        self.git.write('build-utils/delivery/900.json', json.dumps(self.current))
        unrelated = self.git.commit('unrelated history')
        with self.assertRaises(ValueError):
            self.guard(head=unrelated)


class Republication(unittest.TestCase):
    def test_republished_bundle_is_accepted_only_for_the_original_bytes(self):
        with tempfile.TemporaryDirectory(prefix='standard-republish-') as directory:
            root = Path(directory)
            original = root / 'original-download.zip'
            with zipfile.ZipFile(original, 'w') as archive:
                archive.writestr('identity.json', '{}')
            origin = dict(workflow='.github/workflows/producer.yml', source='1' * 40, run=11, attempt=1, job=12,
                          artifact=13, name='Producer-archive', bytes=original.stat().st_size,
                          sha256=retained.sha_file(original))
            republisher = dict(build=900, source='2' * 40, run=21, attempt=1, workflow=sd.WORKFLOW, job='republish')
            record = retained.stage_republication('dolphin', origin, original, republisher, root)
            self.assertEqual(record['contentSHA256'], origin['sha256'])
            bundle = root / 'bundle.zip'
            folder = root / retained.REPUBLISH_ROOT / 'dolphin'

            def build(record_value=None, content=None):
                with zipfile.ZipFile(bundle, 'w') as archive:
                    archive.writestr('original.zip', content if content is not None else (folder / 'original.zip').read_bytes())
                    archive.writestr('republication.json', json.dumps(record_value or record))
                return dict(build=900, source='2' * 40, run=21, attempt=1, job=22, artifact=23, name='Republished',
                            bytes=bundle.stat().st_size, sha256=retained.sha_file(bundle))

            def api(republished, **changes):
                responses = {
                    'actions/runs/21': dict(id=21, head_sha='2' * 40, path=sd.WORKFLOW, head_branch='Claude', run_attempt=1),
                    'actions/jobs/22': dict(run_id=21, head_sha='2' * 40, run_attempt=1, name='republish',
                                            steps=[dict(name=retained.republish_step('dolphin'), conclusion='success')]),
                    'actions/artifacts/23': dict(id=23, name='Republished', size_in_bytes=republished['bytes'],
                                                 digest='sha256:' + republished['sha256'], expired=False,
                                                 workflow_run=dict(id=21, head_sha='2' * 40)),
                }
                for endpoint, update in changes.items():
                    responses[endpoint] = dict(responses[endpoint], **update)
                return lambda endpoint: copy.deepcopy(responses[endpoint])

            def download(artifact, path):
                shutil.copy2(bundle, path)

            target = root / 'restored/dolphin.zip'
            republished = build()
            value = retained.republished_archive('dolphin', origin, republished, target, api(republished), download)
            self.assertEqual(retained.sha_file(target), origin['sha256'])
            self.assertEqual(value['record']['original'], retained.original_binding(origin))
            cases = (
                (build(content=b'other bytes'), {}),
                (build(record_value=dict(record, original=dict(record['original'], run=99))), {}),
                (build(record_value=dict(record, republisher=dict(republisher, run=99))), {}),
            )
            for case, changes in cases:
                target.unlink(missing_ok=True)
                with self.assertRaises(ValueError):
                    retained.republished_archive('dolphin', origin, case, target, api(case, **changes), download)
            republished = build()
            with self.assertRaises(ValueError):
                retained.republished_archive('dolphin', origin, republished, target,
                                             api(republished, **{'actions/jobs/22': dict(steps=[])}), download)
            with self.assertRaises(ValueError):
                retained.republished_archive('dolphin', origin, republished, target,
                                             api(republished, **{'actions/jobs/22': dict(name='application')}), download)
            with self.assertRaises(ValueError):
                retained.stage_republication('dolphin', dict(origin, sha256='0' * 64), original, republisher, root)

    def test_purged_original_archive_needs_its_republication(self):
        """GitHub purges an expired artifact (Not Found); a pinned republication then stands for it."""
        origin = dict(workflow='.github/workflows/producer.yml', branch='Claude', source='1' * 40, run=11, attempt=1,
                      runConclusion='success', artifact=13, name='LibretroCores-' + '1' * 40, bytes=10, sha256='a' * 64,
                      expiresAt='2026-11-03T16:19:42Z')

        def api(endpoint):
            if endpoint == 'actions/runs/11':
                return dict(id=11, head_sha='1' * 40, path=origin['workflow'], head_branch='Claude', status='completed',
                            conclusion='success')
            raise subprocess.CalledProcessError(1, ['gh', 'api', endpoint])

        spec = dict(mode='retain-archive', destination='build/libretro', inputs=[], origin=origin)
        with self.assertRaises(ValueError):
            retained.archive_origin('libretro', spec, api)
        value = retained.archive_origin('libretro', dict(spec, republished=dict(run=21)), api)
        self.assertTrue(value['originPurged'])
        self.assertEqual((value['sha256'], value['bytes']), (origin['sha256'], origin['bytes']))


class DownloadedDelivery(unittest.TestCase):
    """The offline verifier's transport, recipient and decryption checks on a synthetic delivery produced by
    the real build-utils/delivery_cipher.py and split_encrypted_delivery.py (throwaway key)."""

    def test_transport_recipient_and_decryption(self):
        sys.path.insert(0, str(ROOT / 'build-utils'))
        import verify_downloaded_delivery as verifier
        with tempfile.TemporaryDirectory(prefix='standard-download-') as directory:
            work = Path(directory)
            key, public, other = work / 'key.pem', work / 'public.pem', work / 'other.pem'
            for path in (key, other):
                subprocess.run(['openssl', 'genpkey', '-algorithm', 'RSA', '-pkeyopt', 'rsa_keygen_bits:2048',
                                '-out', str(path)], check=True, capture_output=True)
            subprocess.run(['openssl', 'pkey', '-in', str(key), '-pubout', '-out', str(public)], check=True,
                           capture_output=True)
            source, run, build = 'c' * 40, 55, 900
            delivery = work / 'delivery-artifact'
            delivery.mkdir()
            ipa_name = f'RewindBox-Build{build}-{source}-cold.ipa'
            (delivery / ipa_name).write_bytes(b'PK synthetic ipa')
            (delivery / 'SHA256SUMS').write_text(sha(b'PK synthetic ipa') + '  build/delivery-artifact/' + ipa_name + '\n')
            environment = dict(os.environ, DELIVERY_RECIPIENT=str(public), GITHUB_SHA=source, GITHUB_RUN_ID=str(run),
                               BUILD_NUMBER=str(build))
            subprocess.run([sys.executable, 'build-utils/delivery_cipher.py', 'artifact', str(delivery),
                            str(work / 'encrypted')], cwd=ROOT, env=environment, check=True, capture_output=True)
            subprocess.run([sys.executable, 'build-utils/split_encrypted_delivery.py', str(work / 'encrypted'),
                            str(work / 'parts')], cwd=ROOT, env=environment, check=True, capture_output=True)
            downloads = work / 'downloads'
            downloads.mkdir()
            name = sd.artifact_name(build, source, 1, 'cold')
            artifacts = {}
            for index in range(verifier.PARTS):
                archive = downloads / f'part{index:02d}.zip'
                with zipfile.ZipFile(archive, 'w') as output:
                    for member in sorted((work / 'parts' / f'part{index:02d}').iterdir()):
                        output.write(member, member.name)
                artifacts[f'{name}-part{index:02d}'] = dict(id=100 + index, size_in_bytes=archive.stat().st_size,
                                                            digest='sha256:' + sha(archive.read_bytes()))
            manifest, pieces, payload, envelope = verifier.transport(downloads, artifacts, name, source, run, build)
            self.assertEqual(len(pieces), verifier.PARTS)
            self.assertEqual(manifest['files']['artifact.tar.enc']['sha256'], sha(payload))
            verifier.recipient_matches(public, key)
            with self.assertRaises(SystemExit):
                verifier.recipient_matches(public, other)
            output = work / 'out'
            output.mkdir()
            folder, members, removed = verifier.decrypt(payload, envelope, key, output)
            self.assertEqual(members, sorted([ipa_name, 'SHA256SUMS']))
            self.assertTrue(removed)
            self.assertEqual((folder / ipa_name).read_bytes(), b'PK synthetic ipa')
            tampered = copy.deepcopy(artifacts)
            tampered[f'{name}-part02']['digest'] = 'sha256:' + '0' * 64
            with self.assertRaises(SystemExit):
                verifier.transport(downloads, tampered, name, source, run, build)
            with self.assertRaises(SystemExit):
                verifier.transport(downloads, artifacts, name, source, run + 1, build)

    def test_pieces_hold_a_payload_over_the_former_256_mib(self):
        """722, 10 November 2026: the encrypted IPA passed 4 x 64 MiB (run 42848698413, split_encrypted_delivery.py
        refused it after the application was built and sealed). Four pieces of at most 96 MiB carry it."""
        with tempfile.TemporaryDirectory(prefix='standard-split-') as directory:
            work = Path(directory)
            encrypted = work / 'encrypted'
            encrypted.mkdir()
            payload_bytes = 4 * 64 * 1024 * 1024 + 4096
            with (encrypted / 'artifact.tar.enc').open('wb') as output:
                output.truncate(payload_bytes)
            (encrypted / 'format.json').write_text(json.dumps({'cipher': 'AES-256-CBC PBKDF2 200000', 'keyEnvelope': 'RSA OAEP SHA256',
                                                               'content': 'tar', 'publication': 'encrypted delivery only'}))
            (encrypted / 'password.rsa').write_bytes(b'envelope')
            environment = dict(os.environ, GITHUB_SHA='d' * 40, GITHUB_RUN_ID='77', BUILD_NUMBER='901')
            result = subprocess.run([sys.executable, 'build-utils/split_encrypted_delivery.py', str(encrypted), str(work / 'parts')],
                                    cwd=ROOT, env=environment, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr[-2000:])
            manifest = json.loads(result.stdout)
            self.assertEqual([part['index'] for part in manifest['parts']], [0, 1, 2, 3])
            self.assertEqual(sum(part['bytes'] for part in manifest['parts']), payload_bytes)
            self.assertTrue(all(64 * 1024 * 1024 < part['bytes'] <= 96 * 1024 * 1024 for part in manifest['parts']))


class TriggerCommit(unittest.TestCase):
    def test_subject_parsing(self):
        self.assertEqual(sd.subject_build('[ipa-delivery:611] build(delivery): request'), 611)
        with self.assertRaises(ValueError):
            sd.subject_build('build(delivery): request [ipa-delivery:611]')
        self.assertIsNone(sd.subject_build('docs: mention the tag in the body only'))
        with self.assertRaises(ValueError):
            sd.subject_build('[ipa-delivery:611] [ipa-delivery:612]')

    def test_expression_evaluator(self):
        status = dict(success=False, failure=False, cancelled=False, always=True)
        context = dict(github=dict(ref='refs/heads/Claude', event_name='push',
                                   event=dict(head_commit=dict(message='[ipa-delivery:611] x'))),
                       inputs={}, needs={'preflight': dict(result='skipped', outputs={})})
        cases = (("github.ref == 'refs/heads/Claude' && startsWith(github.event.head_commit.message, '[ipa-delivery:')", True),
                 ("startsWith(github.event.head_commit.message, '[x]')", False),
                 ("contains(github.event.head_commit.message, '[rewind610-delivery]')", False),
                 ("!(inputs.reuse_0279198 || (github.event_name == 'push' && contains(github.event.head_commit.message, '[x]')))", True),
                 ("always() && !cancelled() && needs.preflight.result == 'success'", False),
                 ("needs.preflight.outputs.build != ''", True))
        for expression, expected in cases:
            self.assertEqual(sd.truthy(sd.evaluate(expression, context, status)), expected, expression)
        with self.assertRaises(sd.Unevaluated):
            sd.evaluate("format('{0}', github.ref) == 'x'", context, status)

    def synthetic_root(self, other):
        directory = tempfile.TemporaryDirectory(prefix='standard-trigger-')
        root = Path(directory.name)
        (root / '.github/workflows').mkdir(parents=True)
        shutil.copy2(WORKFLOW, root / sd.WORKFLOW)
        (root / '.github/workflows/other.yml').write_text(other)
        return directory, root

    def test_trigger_paths_on_synthetic_workflows(self):
        quiet = ("'on':\n  push:\n    branches:\n    - Claude\njobs:\n  job:\n    if: ${{ contains(github.event.head_commit.message, '[other]') }}\n"
                 "    runs-on: ubuntu-latest\n    steps:\n    - run: 'true'\n")
        loud = ("'on':\n  push:\n    branches:\n    - Claude\n    paths:\n    - 'build-utils/delivery/**'\njobs:\n  job:\n"
                "    runs-on: ubuntu-latest\n    steps:\n    - run: 'true'\n")
        ignored = ("'on':\n  push:\n    paths-ignore:\n    - 'build-utils/**'\njobs:\n  job:\n    runs-on: ubuntu-latest\n"
                   "    steps:\n    - run: 'true'\n")
        for text, refused in ((quiet, False), (loud, True), (ignored, False)):
            directory, root = self.synthetic_root(text)
            with directory:
                if refused:
                    with self.assertRaises(ValueError):
                        sd.trigger_paths(611, ['build-utils/delivery/611.json'], root=root, loader=sd.load_yaml_subset)
                else:
                    report = sd.trigger_paths(611, ['build-utils/delivery/611.json'], root=root, loader=sd.load_yaml_subset)
                    self.assertEqual(report['otherWorkflowsStarted'], {})
                with self.assertRaises(ValueError):
                    sd.trigger_paths(611, ['lib/a.dart'], root=root, loader=sd.load_yaml_subset)
                with self.assertRaises(ValueError):
                    sd.trigger_paths(611, ['build-utils/delivery/611.json'], root=root, loader=sd.load_yaml_subset,
                                     message='[ipa-delivery:611] request [skip ci]')
                with self.assertRaises(ValueError):
                    sd.trigger_paths(611, ['build-utils/delivery/611.json'], root=root, loader=sd.load_yaml_subset,
                                     message='[ipa-delivery:612] request')

    def test_expected_trigger_commit_of_this_repository(self):
        if yaml is None:
            self.skipTest('trigger-paths is a local operation; it parses every workflow with PyYAML')
        build, _ = current_manifest()
        report = sd.trigger_paths(build, [sd.manifest_path(build)])
        self.assertEqual(report['otherWorkflowsStarted'], {})
        self.assertIn('preflight', report['standardDeliveryJobs'])
        with self.assertRaises(ValueError):
            sd.trigger_paths(build, ['test/rewind610_delivery_contract_test.py'])

    def test_globs(self):
        self.assertTrue(sd.filter_match(['build-utils/delivery/**'], 'build-utils/delivery/611.json'))
        self.assertFalse(sd.filter_match(['build-utils/*'], 'build-utils/delivery/611.json'))
        self.assertTrue(sd.filter_match(['test/rewind*test*'], 'test/rewind610_delivery_contract_test.py'))
        self.assertFalse(sd.filter_match(['test/rewind*test*'], 'test/standard_delivery_contract_test.py'))
        self.assertFalse(sd.filter_match(['docs/**', '!docs/keep.md'], 'docs/keep.md'))
        self.assertFalse(sd.push_triggers({'tags': ['v*']}, 'Claude', ['a']))
        self.assertTrue(sd.push_triggers({'branches-ignore': ['main']}, 'Claude', ['a']))



class TransientGitHubAnswers(unittest.TestCase):
    """IPA 733 run 43312487102: GitHub answered 503 for unexpired artifacts twice. Every read of the recipe retries a
    transient failure (no answer, 5xx, rate limit) a bounded number of times and raises a definitive answer at once:
    a purged artifact's 404 must still reach archive_origin(), which then requires its pinned republication."""

    class Done:
        def __init__(self, code, out=b'', err=b''):
            self.returncode, self.stdout, self.stderr = code, out, err

    @staticmethod
    def scripted(*answers):
        calls = []

        def run(command, **_):
            answer = answers[len(calls)]
            calls.append(command)
            if isinstance(answer, BaseException):
                raise answer
            return answer
        return run, calls

    def test_api_reads_retry_transient_failures_only(self):
        quiet = contextlib.redirect_stderr(io.StringIO())
        for read in (sd.api, retained.gh_api):
            with self.subTest(read=read.__module__), quiet:
                run, calls = self.scripted(self.Done(1, err=b'gh: HTTP 503\n'), subprocess.TimeoutExpired('gh', 120),
                                           self.Done(1, err=b'gh: API rate limit exceeded (HTTP 403)\n'),
                                           self.Done(0, out=b'{"id": 7}'))
                self.assertEqual(read('actions/runs/7', run=run, sleep=lambda _: None), {'id': 7})
                self.assertEqual(len(calls), 4)
                for definitive in (b'gh: Not Found (HTTP 404)\n', b'gh: Resource not accessible (HTTP 403)\n'):
                    run, calls = self.scripted(self.Done(1, err=definitive))
                    with self.assertRaises(subprocess.CalledProcessError):
                        read('actions/artifacts/1', run=run, sleep=lambda _: None)
                    self.assertEqual(len(calls), 1, definitive)
                run, calls = self.scripted(*[self.Done(1, err=b'gh: HTTP 502\n')] * 5)
                with self.assertRaises(subprocess.CalledProcessError):
                    read('actions/runs/7', run=run, sleep=lambda _: None)
                self.assertEqual(len(calls), 5, 'bounded: the fifth failure is raised')

    def test_artifact_downloads_retry_and_stay_bounded(self):
        quiet = contextlib.redirect_stderr(io.StringIO())
        for download in (sd.download_artifact, retained.gh_download):
            with self.subTest(download=download.__module__), quiet, tempfile.TemporaryDirectory() as folder:
                path = Path(folder) / 'a.zip'
                calls = []

                def flaky(command, stdout=None, **_):
                    calls.append(command)
                    if len(calls) < 3:
                        raise subprocess.CalledProcessError(1, command)
                    stdout.write(b'zip')
                download(5, path, run=flaky, sleep=lambda _: None)
                self.assertEqual((len(calls), path.read_bytes()), (3, b'zip'))

                def broken(command, **_):
                    raise subprocess.CalledProcessError(1, command)
                with self.assertRaises(subprocess.CalledProcessError):
                    download(5, path, run=broken, sleep=lambda _: None)

    def test_the_pinned_release_asset_retries_transient_failures_only(self):
        import http.client
        import urllib.error

        class Answer(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *_):
                return False
        url = 'https://github.com/owner/name/releases/download/tag/asset'

        def opener(*answers):
            calls = []

            def open_url(_, timeout):
                answer = answers[len(calls)]
                calls.append(timeout)
                if isinstance(answer, BaseException):
                    raise answer
                return Answer(answer)
            return open_url, calls
        with contextlib.redirect_stderr(io.StringIO()):
            open_url, calls = opener(urllib.error.HTTPError(url, 503, 'busy', {}, None), urllib.error.URLError('reset'),
                                     http.client.IncompleteRead(b''), b'bytes')
            self.assertEqual(sd.fetch_url(url, opener=open_url, sleep=lambda _: None), b'bytes')
            self.assertEqual(len(calls), 4)
            open_url, calls = opener(urllib.error.HTTPError(url, 404, 'gone', {}, None))
            with self.assertRaises(urllib.error.HTTPError):
                sd.fetch_url(url, opener=open_url, sleep=lambda _: None)
            self.assertEqual(len(calls), 1)

    def test_a_job_log_request_without_a_complete_answer_is_retried(self):
        import urllib.error
        answers = [urllib.error.URLError('reset'), TimeoutError('read'), 'SHA256 digest of uploaded artifact zip is x']

        def answer(_):
            value = answers.pop(0)
            if isinstance(value, BaseException):
                raise value
            return value
        with mock_attribute(sd, 'api_text', answer), mock_attribute(sd.time, 'sleep', lambda _: None), \
                contextlib.redirect_stderr(io.StringIO()):
            self.assertIn('SHA256 digest', sd.job_log(1))


class HistoryReanchor20261213(unittest.TestCase):
    """Verified re-anchoring after the 13 Dec 2026 branding rewrite on Claude: closed allow-list,
    exact tree binding, retired preview image forbidden, and branding paths refused on re-anchored reads."""

    def test_every_pinned_anchor_resolves_to_exact_tree_without_retired_preview(self):
        self.assertNotEqual(REPO.run('cat-file', '-e', 'HEAD:' + sd.RETIRED_BRANDING_PREVIEW, check=False).returncode, 0)
        for original, anchor in sd.HISTORY_REANCHOR_2026_12_13.items():
            resolved, tree = sd.resolve_git_commit(REPO, original, anchor['originalTree'])
            self.assertEqual(resolved, anchor['rewrittenCommit'])
            self.assertEqual(tree, anchor['rewrittenTree'])
            self.assertTrue(REPO.is_ancestor(resolved, 'HEAD'))
            self.assertNotEqual(
                REPO.run('cat-file', '-e', f'{resolved}:{sd.RETIRED_BRANDING_PREVIEW}', check=False).returncode, 0)

    def test_unlisted_commit_wrong_tree_and_branding_reads_are_refused(self):
        import melonx_reads_core_component as melonx_reads
        import rpcs3_core_component as rpcs3
        base_old = '3ecfad28d70c62aaa5db161a56dd712615a77776'
        with self.assertRaisesRegex(ValueError, 'originalTree differs'):
            sd.resolve_git_commit(REPO, base_old, '0' * 40)
        tampered = copy.deepcopy(sd.HISTORY_REANCHOR_2026_12_13)
        tampered[base_old]['rewrittenTree'] = '0' * 40
        with self.assertRaisesRegex(ValueError, 'pinned rewritten tree'):
            sd.resolve_git_commit(REPO, base_old, tampered[base_old]['originalTree'], anchors=tampered)
        with self.assertRaises(subprocess.CalledProcessError):
            sd.resolve_git_commit(REPO, 'f' * 40)
        for path in sorted(sd.REWRITE_BRANDING_ALL_PATHS):
            with self.assertRaisesRegex(ValueError, 'branding path'):
                rpcs3.git_show('fc9709204898c979057d84b99b8578587b7bb4c0', path)
            with self.assertRaisesRegex(ValueError, 'branding path'):
                melonx_reads.original_bytes('8fec3ffdfc5a5042e46e6390febb337688366b4f', path)
        import helper_initialization as helper_init
        verified = helper_init.verify()
        self.assertTrue(verified['exactBlockRelocation'])
        self.assertEqual(verified['baseline'], 'd042eefbaf5544e58faac91bf1680f7ff2f6dc93')
        self.assertEqual(verified['resolvedBaseline'], '780c0404bdd85c55b837d06c4807b442e8a12e91')


@contextlib.contextmanager
def mock_attribute(owner, name, value):
    saved = getattr(owner, name)
    setattr(owner, name, value)
    try:
        yield
    finally:
        setattr(owner, name, saved)

if __name__ == '__main__':
    unittest.main(verbosity=2)
