"""The standard private IPA delivery recipe (AGENTS.md "Same recipe for every build").

Every private IPA is produced by this script and .github/workflows/standard-delivery.yml from the
last verified delivered IPA, adding only what the build's manifest build-utils/delivery/<N>.json
declares:

- replaced components are authenticated from their own producer route (rpcs3_core_component.py, and
  the MeloNX Core verifier the manifest names: melonx_reads_core_component.py,
  melonx_arrays_core_component.py or melonx_dma_core_component.py), retained components keep their authenticated identity
  (retained_components.py), with every pin in the manifest or in the component's pin file;
- a test group reruns only when the manifest says fresh; otherwise its pinned evidence is
  authenticated and labelled reused; the delivery contract always reruns;
- a failed delivery is retried by changing only the recipe and reusing its successful test jobs.

Effective tree. The branch may carry concurrent product work that is not part of the build. The
local freeze replays base..HEAD commit by commit from the tree the base delivery compiled (its source
tree with the restore records of its frozen manifest, so work the base deferred stays deferred until
a later build classifies it) and keeps exactly the product changes of the reviewed commits (a reviewed commit must start from the bytes already in the
effective tree, so nothing unreviewed is absorbed); source-only commits are deferred. CI restores
that tree first in every job (operation materialize) and recomputes its digest; nothing may
check out again afterwards. Recipe paths (RECIPE_* below) are not product: they may change after
the freeze, except the recipe-pattern files the application embeds, which the freeze binds.

Local operations (never in CI): freeze, contract, trigger-paths, record.
CI operations: materialize, source-contract, baseline, contract, tests, await-tests and the
application steps (donor, RPCS3, Dolphin/ARMSX2, libretro, MeloNX, embed, structure, seal,
validate, diff-check, republish).
"""
from __future__ import annotations

import argparse
import ast
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import fnmatch
import hashlib
import importlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import zipfile

ROOT = Path(__file__).resolve().parents[2]
for _part in ('.github/diagnostics', 'build-utils', 'build-utils/melonx'):
    if str(ROOT / _part) not in sys.path:
        sys.path.insert(0, str(ROOT / _part))

REPOSITORY = 'TarbleFR/RewindBox'
BRANCH = 'Claude'
WORKFLOW = '.github/workflows/standard-delivery.yml'
MANIFESTS = 'build-utils/delivery'
OUT = ROOT / 'build/delivery'
COMPONENTS = ROOT / 'build/standard-components'
VALIDATION = ROOT / 'build/validation'
CONTRACT_DIR = ROOT / 'build/standard-delivery/contract'
CONTRACT_TEST = ('python3', '-B', 'test/standard_delivery_contract_test.py')
IDENTITY = 'RewindBox-build-identity.json'
EMULATOR_METADATA = 'EmulatorBuildMetadata.json'
APP_ROOT = 'Payload/NeoStation.app/'
TRIGGER = re.compile(r'\[ipa-delivery:(\d{3,4})\]')
TRIGGER_MARKER = '[ipa-delivery:'
SKIP_TOKENS = ('[skip ci]', '[ci skip]', '[no ci]', '[skip actions]', '[actions skip]', 'skip-checks:true',
               'skip-checks: true')
TEST_GROUPS = ('flutter', 'native')
JOB_NAMES = ('preflight', 'flutter', 'native', 'republish', 'application')
MATERIALIZE_STEP = 'Materialize the frozen effective product tree'
REQUIRED_STEPS = {
    'preflight': {MATERIALIZE_STEP, 'Run the delivery contract', 'Preserve the delivery contract log'},
    'flutter': {MATERIALIZE_STEP, 'Run source contracts and Flutter behavior', 'Preserve actual command results'},
    'native': {MATERIALIZE_STEP, 'Run actual Xcode16.4 tests and host compilation', 'Preserve actual command results'},
}
APP = 'Frameworks/App.framework/App'
RUNNER = 'Runner'
# Recipe paths: read by the recipe, never compiled into the IPA. Every other path is product.
RECIPE_PREFIXES = ('.github/', 'docs/', '.claude/', 'build-utils/delivery/')
RECIPE_FILES = ('build-utils/rpcs3/core-pin.json', 'build-utils/melonx/reads-core-pin.json',
                'build-utils/melonx/arrays-core-pin.json', 'build-utils/melonx/dma-core-pin.json',
                'test/standard_delivery_contract_test.py', 'build-utils/verify_downloaded_delivery.py')
RECIPE_GLOBS = ('build-utils/delivery-*-recipient.pem',)
RECIPE_DEFINITION = dict(prefixes=list(RECIPE_PREFIXES), files=list(RECIPE_FILES), globs=list(RECIPE_GLOBS),
                         rootMarkdown=True)
# Recipe-pattern files whose bytes reach the IPA or its delivery (legal bundle, source notices, delivery
# notes): bound by the freeze although they are recipe paths. The contract test checks that this list
# covers every file embed_legal_bundle.py and collect_build_source_evidence.py read there.
EMBEDDED_RECIPE_FILES = (
    'LICENSE.md', 'NOTICE.md', 'docs/LEGAL_AND_CREDITS.md', 'docs/CHEAT_CATALOG_SOURCES.md',
    'docs/OVERLAY_SOURCES_AND_CREDITS.md', 'docs/HD_TEXTURE_CATALOG_SOURCES.md',
    'docs/HD_TEXTURE_SOURCES_AND_CREDITS.md', 'docs/SOURCE_CODE_ACCESS.md', 'docs/PACKAGE_SOURCES_AND_LICENSES.md',
    'docs/ENGINE_CORRESPONDING_SOURCES.md', 'docs/PPSSPP_SOURCE_AND_LICENSE_AUDIT.md',
    'docs/evidence/package-sources-license-audit-2026-10-21.json',
    'docs/evidence/engine-source-license-audit-2026-10-21.json',
    'docs/evidence/ppsspp-source-license-audit-2026-10-21.json',
    'docs/evidence/modified-sources-since-0.0.8-2026-10-21.json',
    'docs/evidence/achievement-translation-declarations-2026-10-31.json',
    'docs/evidence/retro-achievements-session-declarations-2026-11-01.json',
    'docs/evidence/rpcs3-retroachievements-declarations-2026-11-02.json',
    'docs/evidence/rewindbox-glacier-declarations-2026-11-02.json',
    'docs/evidence/pocket-originals-declarations-2026-11-03.json',
    'docs/evidence/wiimmfi-playlist-declarations-2026-11-27.json',
    'docs/retroarch-rollback-2026-10-08.md',
)
EMBEDDED_RECIPE_FOLDERS = ('docs/licenses/',)
# App extensions built from a package whose name differs from the image.
PLUGIN_IMAGES = {
    'melonx_jit_helper': 'PlugIns/MeloNXJITHelper.appex/MeloNXJITHelper',
    'rpcs3_jit_helper': 'PlugIns/RPCS3JITHelper.appex/RPCS3JITHelper',
    'dolphin_jit_helper': 'PlugIns/DolphinJITHelper.appex/DolphinJITHelper',
    'armsx2_jit_helper': 'PlugIns/ARMSX2JITHelper.appex/ARMSX2JITHelper',
}
COMPONENT_MODES = {'replace', 'retain', 'retain-archive', 'pinned-source', 'pinned-release', 'pinned-engine'}
REPUBLISHED_KINDS = ('rpcs3-core', 'rpcs3-host-tests', 'melonx-core', 'dolphin', 'armsx2', 'libretro',
                     'melonx-dependencies')
# The MeloNX Core verifier a manifest names (components.melonx.verifier); each owns its pin and contract.
MELONX_VERIFIERS = {
    '.github/diagnostics/melonx_reads_core_component.py': 'melonx_reads_core_component',
    '.github/diagnostics/melonx_arrays_core_component.py': 'melonx_arrays_core_component',
    '.github/diagnostics/melonx_dma_core_component.py': 'melonx_dma_core_component',
}
HEX40 = re.compile(r'[0-9a-f]{40}')
HEX64 = re.compile(r'[0-9a-f]{64}')
# Verified re-anchoring after the 13 December 2026 branding history rewrite on Claude (replacing
# assets/readme/rewindbox-preview.png with assets/readme/rewindbox-banner.png and its five branding
# references from 6d1c9bfc0 through 7d0c8e201). Closed allow-list: only the eight pre-rewrite commits
# referenced by delivered IPA 921 and unchanged verified engine pins are mapped, each bound to both its
# original tree SHA-1 and its exact rewritten tree SHA-1 on Claude. The retired preview image must be
# absent at every mapped commit and at HEAD; branding paths are never read through a re-anchored lookup.
RETIRED_BRANDING_PREVIEW = 'assets/readme/rewindbox-preview.png'
REWRITE_BRANDING_PRODUCT_PATHS = frozenset({
    'assets/readme/rewindbox-banner.png',
    RETIRED_BRANDING_PREVIEW,
    'test/rewindbox_branding_followup_test.py',
})
REWRITE_BRANDING_ALL_PATHS = REWRITE_BRANDING_PRODUCT_PATHS | frozenset({
    'README.md',
    'docs/REBRANDING.md',
    'docs/evidence/rewindbox-followup-2026-10-21.json',
})
HISTORY_REANCHOR_2026_12_13 = {
    '3ecfad28d70c62aaa5db161a56dd712615a77776': dict(
        role='base-921',
        rewrittenCommit='2df1ea353bc19f563c349deabd4a69a3f443ba46',
        originalTree='3870af6fc6ad25674aa069735b105f09238b8c5e',
        rewrittenTree='84416dfcf98c24c742b7465fcf225a35a56eae00',
        originalEffectiveDigest='bd13026c19f8b81366123ec1eb740d73b6b03db862b355a9d7ed0a0dc5bb5630',
        rewrittenEffectiveDigest='6019a7b045bab34de840b9aa1ba68a928c974c469bb7a0b1ce76afc6aa22b280',
        nonBrandingEffectiveDigest='2117bd5d11f2812f1cf33dce4cbcdc50b4e961fadf7032be603b8fb5bbe605ec',
    ),
    '8fec3ffdfc5a5042e46e6390febb337688366b4f': dict(
        role='melonx',
        rewrittenCommit='928b86e2f1ef53302d7a5bf94310d8fd113bccaa',
        originalTree='eab7ac3e62395689d4abcc73e22fa384722a3503',
        rewrittenTree='e897958ed565cfd4ba1615371100ff7714b2a085',
    ),
    '7004f5d20ffe355d4501a97829cb99c5210ae0b6': dict(
        role='xenia',
        rewrittenCommit='6bdcfd437ee2b74caef9a4a021b7120b1c69a523',
        originalTree='4e60a7aea25af8337ad824a1e9e77d383bbbd082',
        rewrittenTree='c65f3d60dd146073f993d92e7a8e5f627b3751b5',
    ),
    'f299358c05efe50cc182775902bffbeb96f46f0f': dict(
        role='s2arm-prepare',
        rewrittenCommit='c11aca4262c9595aee203884794a8dbaaf4e5412',
        originalTree='7fab5ed14877684bc7a58db7435c1c86be15f4a5',
        rewrittenTree='8cc453d306ca7863e598b0201d1bb77e05626c00',
    ),
    '0e9008f0d07b67f1fdd038b9fd916d211ba3d7a7': dict(
        role='s2arm-sysdata',
        rewrittenCommit='78a03b9f6657ac03ce910166f6c505c4160590f5',
        originalTree='320cc15779d1d987c8f7af1c88a110de419fcb1b',
        rewrittenTree='12bc5f41e1a55c8f1a8d27cdd73150324afa5f09',
    ),
    '4463458fdcd4adb083063ba24379a70ebe18ee63': dict(
        role='beetle-metal',
        rewrittenCommit='4d5f56c93cc937a2dadb2d6e240706660aa58093',
        originalTree='2aaa582a3609aaed953c85b386d220b98aa83bef',
        rewrittenTree='355128efba253651f7aa200bcb4097491a66698d',
    ),
    '7fbe993f9abb5a59c62374574363f52486f0195d': dict(
        role='armsx2',
        rewrittenCommit='db2b6f5f5299429cddf104cc20823ec78358a66a',
        originalTree='5464ca346ca8c4968cf9b33a99960315c4893115',
        rewrittenTree='1a3d62244580fb0dcf3247160175b1171b5db557',
    ),
    'fc9709204898c979057d84b99b8578587b7bb4c0': dict(
        role='rpcs3',
        rewrittenCommit='91bbc484d2e21785b42ee10244fecad019a37f52',
        originalTree='ec3d6bf01ed3f35826f44b5f88426a8050d79806',
        rewrittenTree='4360f32314b667c5cebbd11f7302f2927deb0c29',
    ),
    'd042eefbaf5544e58faac91bf1680f7ff2f6dc93': dict(
        role='melonx-helper-base',
        rewrittenCommit='780c0404bdd85c55b837d06c4807b442e8a12e91',
        originalTree='d694c3f508e8e4f8033ef89f37486f0e66d93411',
        rewrittenTree='6ac5698871e52cda96af40cabdba3be0a158f61b',
    ),
}
# Pinned engine components (components.<key>.mode == 'pinned-engine'; XeniaCore is the first). Closed allow-lists:
# the verifier run on the artifact (`<verifier> verify <zip> --pin <pin>`), the scripts run on the embedded app, and
# the pinned sources a side image (a binary the artifact never carries) may be fetched from.
PINNED_ENGINE_VERIFIERS = ('build-utils/xenia/core_pin.py', 'build-utils/s2arm/engine_pin.py',
                           'build-utils/azahar_metal/core_pin.py', 'build-utils/beetle_metal/core_pin.py',
                           'build-utils/desmume_metal/core_pin.py', 'build-utils/hinoki/core_pin.py',
                           'build-utils/mupen_metal/core_pin.py')
PINNED_ENGINE_CHECKS = ('build-utils/xenia/check_app_shader_converter.py', 'build-utils/s2arm/check_app.py',
                        'build-utils/azahar_metal/check_app.py', 'build-utils/beetle_metal/check_app.py',
                        'build-utils/desmume_metal/check_app.py', 'build-utils/hinoki/check_app.py',
                        'build-utils/mupen_metal/check_app.py')
PINNED_ENGINE_SIDE_SOURCES = ('build-utils/xenia/source.json#shader_converter.upstream_mirror',)
PINNED_ENGINE_FIELDS = ('mode', 'pin', 'verifier', 'identityFile', 'frameworks', 'image', 'sideImages', 'extensions',
                        'legalFolders', 'checks')
# Optional, reserved for a second engine; accepted with these shapes and never read by the XeniaCore recipe:
#   podLibraries: [non-empty name]            CocoaPods libraries the engine's host plugin links (validators)
#   appResources: [{path, binary}]            data files shipped in the app root: app-relative path, key of pin binaries
#   exportsList:  {image path: [symbol]}      exact exported symbols of an image (validators)
PINNED_ENGINE_RESERVED = ('podLibraries', 'appResources', 'exportsList')


def require(value, message):
    if not value:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def sha_file(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as handle:
        for block in iter(lambda: handle.read(1 << 20), b''):
            digest.update(block)
    return digest.hexdigest()


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':')).encode()


def in_ci():
    return bool(os.environ.get('CI') or os.environ.get('GITHUB_ACTIONS'))


def save(name, value):
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / name).write_text(json.dumps(value, indent=2, default=str) + '\n')
    return value


def write_outputs(**values):
    target = os.environ.get('GITHUB_OUTPUT')
    if target:
        with open(target, 'a') as output:
            for key, value in values.items():
                print(f'{key}={value}', file=output)


def write_environment(**values):
    target = os.environ.get('GITHUB_ENV')
    if target:
        with open(target, 'a') as output:
            for key, value in values.items():
                print(f'{key}={value}', file=output)


def purged_native_originals():
    """retained_components.native_origin() reads the original archive of a retained native Core as its manifest pins
    it when GitHub no longer serves that record and a republication is pinned.

    GitHub purges an artifact some time after it expires (Not Found). archive_origin() already reads a purged original
    of a retained archive that way; native_origin() reads the record unguarded. The Dolphin and ARMSX2 archives of 608
    expired on 15 November 2026 (09:41Z, 09:57Z) and delivery 752's contract stopped on that 404. The reading belongs
    in retained_components.py, but that file is a frozen producer input of the pinned MeloNX Core
    (build-utils/melonx/dma-core-contract.json, inputs_match): its bytes cannot change until that Core is produced
    again, so the reading is installed from here until then, once, for every caller (the contract, fetch_native and
    the sealed inventory read native_origin through the module).

    What stands in for the record is exactly what native_origin() compares it with (the manifest's id, name, size,
    digest, run and source), so it proves nothing by itself: the bytes are authenticated by republished_archive(),
    which fetch_native() runs whenever a republication is pinned and which binds the republication record to this
    original's id, name, size and SHA-256. Without a republication a purged original is refused. The result is marked
    originPurged, as archive_origin() marks its own."""
    import retained_components as retained
    if getattr(retained.native_origin, 'purgedOriginals', False):
        return retained
    original = retained.native_origin

    def native_origin(kind, spec, api=None):
        api = api or retained.gh_api
        origin, republished, purged = spec['origin'], spec.get('republished'), []

        def reading(endpoint):
            if endpoint != 'actions/artifacts/' + str(origin['artifact']):
                return api(endpoint)
            try:
                return api(endpoint)
            except subprocess.CalledProcessError:
                retained.require(republished is not None,
                                 'Original producer archive purged without a republication: ' + kind)
                purged.append(endpoint)
                return dict(id=origin['artifact'], name=origin['name'], size_in_bytes=origin['bytes'],
                            digest='sha256:' + origin['sha256'], expired=True, expires_at=origin.get('expiresAt'),
                            workflow_run=dict(id=origin['run'], head_sha=origin['source']))

        value = original(kind, spec, reading)
        if purged:
            value['originPurged'] = True
        return value

    native_origin.purgedOriginals = True
    retained.native_origin = native_origin
    return retained


purged_native_originals()


def resolve_git_commit(repo, commit, expected_tree=None, head='HEAD', anchors=None):
    """Map a commit in the closed 2026-12-13 branding anchor table to its verified rewritten commit on Claude.

    Unlisted commits are returned untouched (with expected_tree checked when provided). A mapped commit is
    accepted only when its expected originalTree matches the pinned record, the rewritten commit exists with
    its exact pinned rewrittenTree, the retired preview image is absent there, and the rewritten commit is an
    ancestor of `head`."""
    anchors = HISTORY_REANCHOR_2026_12_13 if anchors is None else anchors
    anchor = anchors.get(commit)
    if anchor is None:
        tree = repo.tree_of(commit)
        require(expected_tree is None or tree == expected_tree,
                f'Commit {commit[:12]} tree differs from expected {expected_tree}')
        return commit, tree
    require(expected_tree is None or expected_tree == anchor['originalTree'],
            f'Re-anchored commit {commit[:12]} originalTree differs from pinned anchor')
    rewritten = anchor['rewrittenCommit']
    require(repo.commit(rewritten) == rewritten and repo.tree_of(rewritten) == anchor['rewrittenTree'],
            f'Re-anchored commit {rewritten[:12]} differs from its pinned rewritten tree')
    require(repo.run('cat-file', '-e', f'{rewritten}:{RETIRED_BRANDING_PREVIEW}', check=False).returncode != 0,
            f'Retired branding image is present at re-anchored commit {rewritten[:12]}')
    require(repo.is_ancestor(rewritten, head),
            f'Re-anchored commit {rewritten[:12]} is not an ancestor of {head}')
    return rewritten, anchor['rewrittenTree']


def base_git_source(repo, base, head='HEAD'):
    """Git commit and tree of `base` on the current branch history (re-anchored only for pinned 2026-12-13 base)."""
    return resolve_git_commit(repo, base['source'], base.get('tree'), head)


def reanchor_component_readers():
    """Translate the eight pinned pre-rewrite commits in frozen component verifiers without modifying their
    pinned source files (armsx2_core_component.py is a frozen ARMSX2 input; melonx_reads_core_component.py
    and rpcs3_core_component.py keep their exact digest checks on every file read)."""
    import rpcs3_core_component as rpcs3
    if not getattr(rpcs3.git_show, 'historyReanchored', False):
        orig_rpcs3_show = rpcs3.git_show

        def rpcs3_git_show(commit, path):
            if commit in HISTORY_REANCHOR_2026_12_13:
                require(path not in REWRITE_BRANDING_ALL_PATHS, 'Re-anchored read refused for branding path: ' + path)
                commit, _ = resolve_git_commit(Repo(), commit)
            return orig_rpcs3_show(commit, path)

        rpcs3_git_show.historyReanchored = True
        rpcs3.git_show = rpcs3_git_show

    import melonx_reads_core_component as melonx_reads
    if not getattr(melonx_reads.original_bytes, 'historyReanchored', False):
        orig_melonx_bytes = melonx_reads.original_bytes

        def melonx_original_bytes(source, path):
            if source in HISTORY_REANCHOR_2026_12_13:
                require(path not in REWRITE_BRANDING_ALL_PATHS, 'Re-anchored read refused for branding path: ' + path)
                source, _ = resolve_git_commit(Repo(), source)
            return orig_melonx_bytes(source, path)

        melonx_original_bytes.historyReanchored = True
        melonx_reads.original_bytes = melonx_original_bytes

    import armsx2_core_component as armsx2
    if not getattr(armsx2.input_hashes, 'historyReanchored', False):
        orig_armsx2_hashes = armsx2.input_hashes

        def armsx2_input_hashes(tree=None):
            if tree in HISTORY_REANCHOR_2026_12_13:
                tree, _ = resolve_git_commit(Repo(), tree)
            return orig_armsx2_hashes(tree)

        armsx2_input_hashes.historyReanchored = True
        armsx2.input_hashes = armsx2_input_hashes

    import helper_initialization as helper_init
    if not getattr(helper_init.verify, 'historyReanchored', False):
        orig_helper_verify = helper_init.verify

        def helper_init_verify(original_digest=helper_init.ORIGINAL_SHA256):
            orig_base = helper_init.BASE
            if orig_base in HISTORY_REANCHOR_2026_12_13:
                require(helper_init.SCRIPT not in REWRITE_BRANDING_ALL_PATHS,
                        'Re-anchored read refused for branding path: ' + helper_init.SCRIPT)
                resolved, _ = resolve_git_commit(Repo(), orig_base)
                helper_init.BASE = resolved
                try:
                    result = orig_helper_verify(original_digest=original_digest)
                finally:
                    helper_init.BASE = orig_base
                result['baseline'] = orig_base
                result['resolvedBaseline'] = resolved
                return result
            return orig_helper_verify(original_digest=original_digest)

        helper_init_verify.historyReanchored = True
        helper_init.verify = helper_init_verify


reanchor_component_readers()


GH_ATTEMPTS = 5


def transient_gh_failure(stderr):
    """A gh api failure worth another request: no HTTP status (no response), a 5xx, or a rate limit."""
    codes = re.findall(r'HTTP (\d{3})', stderr or '')
    if not codes:
        return True
    code = int(codes[-1])
    return code >= 500 or code == 429 or (code == 403 and 'rate limit' in stderr.lower())


def api(endpoint, attempts=GH_ATTEMPTS, run=subprocess.run, sleep=time.sleep):
    """JSON of a REST endpoint.

    A transient failure (no response, 5xx, rate limit: GitHub answered 503 during IPA 733 run 43312487102) is retried
    with a growing delay. A definitive answer is raised at once, as before: a purged artifact's 404 is how
    retained_components.archive_origin knows that its pinned republication stands in for it."""
    command = ['gh', 'api', f'repos/{REPOSITORY}/' + endpoint]
    for attempt in range(1, attempts + 1):
        try:
            done = run(command, cwd=ROOT, timeout=120, capture_output=True)
        except subprocess.TimeoutExpired:
            if attempt == attempts:
                raise
        else:
            if done.returncode == 0:
                return json.loads(done.stdout)
            stderr = done.stderr.decode(errors='replace') if isinstance(done.stderr, bytes) else (done.stderr or '')
            print(stderr, end='', file=sys.stderr)
            if attempt == attempts or not transient_gh_failure(stderr):
                raise subprocess.CalledProcessError(done.returncode, command, done.stdout, done.stderr)
        print(f'{endpoint}: request {attempt} of {attempts} failed; retrying', file=sys.stderr)
        sleep(15 * attempt)


def api_text(endpoint):
    """Raw text of a REST endpoint that redirects to a blob (job logs).

    Recent gh versions refuse to print a response containing terminal escape sequences, which job logs with
    coloured output always have (run 41377459800). With a token (CI), the redirect is resolved directly and the
    blob is read as bytes, without forwarding the token to the blob host; locally, gh's own login is used.
    """
    import urllib.error
    import urllib.request
    token = os.environ.get('GH_TOKEN') or os.environ.get('GITHUB_TOKEN')
    if not token:
        return subprocess.check_output(['gh', 'api', f'repos/{REPOSITORY}/' + endpoint], cwd=ROOT,
                                       timeout=300).decode(errors='replace')

    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *args, **kwargs):
            return None

    request = urllib.request.Request(f'https://api.github.com/repos/{REPOSITORY}/' + endpoint, headers={
        'Authorization': 'Bearer ' + token, 'Accept': 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28'})
    try:
        with urllib.request.build_opener(NoRedirect).open(request, timeout=300) as response:
            return response.read().decode(errors='replace')
    except urllib.error.HTTPError as error:
        location = error.headers.get('Location') if error.code in (301, 302, 303, 307, 308) else None
        if not location:
            raise subprocess.CalledProcessError(error.code, ['GET', endpoint]) from error
    require(location.startswith('https://'), 'Unexpected log redirect for ' + endpoint)
    with urllib.request.urlopen(location, timeout=300) as response:
        return response.read().decode(errors='replace')


def download_artifact(artifact, path, attempts=GH_ATTEMPTS, run=subprocess.run, sleep=time.sleep):
    """Download an artifact zip; a failed request (GitHub answered 503 for unexpired artifacts in IPA 733 run
    43312487102) is retried with a growing delay. Every caller still checks the bytes by size and SHA-256."""
    for attempt in range(1, attempts + 1):
        try:
            with open(path, 'wb') as output:
                run(['gh', 'api', f'repos/{REPOSITORY}/actions/artifacts/{artifact}/zip'], stdout=output,
                    cwd=ROOT, check=True, timeout=600)
            return
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
            if attempt == attempts:
                raise
            print(f'artifact {artifact}: download attempt {attempt} of {attempts} failed ({error}); retrying',
                  file=sys.stderr)
            sleep(15 * attempt)


# --- Git -----------------------------------------------------------------------------------------------

class Repo:
    """Read-only git queries on one checkout (the repository or a synthetic test repository)."""

    def __init__(self, root=ROOT):
        self.root = Path(root)

    def run(self, *args, input=None, env=None, check=True):
        return subprocess.run(['git', *args], cwd=self.root, input=input, env=env, capture_output=True,
                              timeout=900, check=check)

    def text(self, *args, env=None):
        return self.run(*args, env=env).stdout.decode()

    def commit(self, ref):
        result = self.run('rev-parse', '--verify', '--quiet', ref + '^{commit}', check=False)
        require(result.returncode == 0, 'Unknown commit: ' + ref)
        return result.stdout.decode().strip()

    def tree_of(self, ref):
        return self.text('rev-parse', ref + '^{tree}').strip()

    def is_ancestor(self, ancestor, descendant):
        return self.run('merge-base', '--is-ancestor', ancestor, descendant, check=False).returncode == 0

    def merges(self, base, head):
        return self.text('rev-list', '--merges', f'{base}..{head}').split()

    def commits(self, base, head):
        return self.text('rev-list', '--reverse', '--topo-order', f'{base}..{head}').split()

    def first_parent_commits(self, base, head):
        """base..head along the first-parent line of head (the delivery branch's own history). A merge of a
        reviewed side branch is one commit there; its change is its diff against its first parent."""
        return self.text('rev-list', '--reverse', '--first-parent', f'{base}..{head}').split()

    def on_first_parent_line(self, ancestor, head):
        """The commit is head or one of head's first-parent ancestors."""
        return ancestor in self.text('rev-list', '--first-parent', head).split()

    def is_merge(self, commit):
        return len(self.text('rev-list', '--parents', '-n', '1', commit).split()) > 2

    def subject(self, ref):
        return self.text('show', '-s', '--format=%s', ref).strip()

    def entries(self, ref):
        """{path: (mode, blob)} of a commit tree; submodules are refused."""
        result = {}
        for item in self.run('ls-tree', '-r', '-z', '--full-tree', ref).stdout.split(b'\0'):
            if not item:
                continue
            header, path = item.split(b'\t', 1)
            mode, kind, obj = header.decode().split()
            require(kind == 'blob', 'Unsupported tracked entry: ' + path.decode())
            result[path.decode()] = (mode, obj)
        return result

    def changes(self, commit):
        """[(path, old, new)] of a commit against its first parent, old/new = (mode, blob) or None. For a merge on the
        delivery line this is everything the merged side brings, the change its review classifies."""
        parents = self.text('rev-list', '--parents', '-n', '1', commit).split()[1:]
        arguments = ['diff-tree', '-r', '-z', '--no-renames', '--no-commit-id', '--no-abbrev']
        arguments += [parents[0], commit] if parents else ['--root', commit]
        tokens = self.run(*arguments).stdout.split(b'\0')
        result, index = [], 0
        while index < len(tokens) - 1:
            meta = tokens[index].decode()
            if not meta.startswith(':'):
                index += 1
                continue
            path = tokens[index + 1].decode()
            index += 2
            old_mode, new_mode, old_obj, new_obj, _ = meta[1:].split()
            old = None if set(old_obj) == {'0'} else (old_mode, old_obj)
            new = None if set(new_obj) == {'0'} else (new_mode, new_obj)
            result.append((path, old, new))
        return result

    def show(self, ref, path):
        return self.run('show', f'{ref}:{path}').stdout

    def blob(self, obj):
        return self.run('cat-file', 'blob', obj).stdout

    def export(self, entries, target):
        """Write {path: (mode, blob)} into the empty directory `target` (modes and symlinks kept)."""
        by_object = {}
        for path, (mode, obj) in entries.items():
            safe_relative(path)
            by_object.setdefault(obj, []).append((path, mode))

        def write(obj, data):
            for path, mode in by_object[obj]:
                destination = Path(target) / path
                destination.parent.mkdir(parents=True, exist_ok=True)
                if mode == '120000':
                    os.symlink(os.fsdecode(data), destination)
                else:
                    destination.write_bytes(data)
                    destination.chmod(0o755 if mode == '100755' else 0o644)
        self.blob_digests(by_object, sink=write)
        return len(entries)

    def blob_digests(self, objects, sink=None):
        """sha256 of the content of every blob, streamed through one cat-file process."""
        objects = sorted(set(objects))
        if not objects:
            return {}
        process = subprocess.Popen(['git', 'cat-file', '--batch'], cwd=self.root, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE)

        def feed():
            process.stdin.write(''.join(obj + '\n' for obj in objects).encode())
            process.stdin.close()
        writer = threading.Thread(target=feed)
        writer.start()
        result = {}
        for obj in objects:
            header = process.stdout.readline().decode().split()
            require(len(header) == 3 and header[0] == obj and header[1] == 'blob', 'Missing git object ' + obj)
            remaining, digest, chunks = int(header[2]), hashlib.sha256(), []
            while remaining:
                chunk = process.stdout.read(min(remaining, 1 << 20))
                require(chunk, 'Truncated git object ' + obj)
                digest.update(chunk)
                if sink:
                    chunks.append(chunk)
                remaining -= len(chunk)
            process.stdout.read(1)
            result[obj] = digest.hexdigest()
            if sink:
                sink(obj, b''.join(chunks))
        writer.join()
        process.stdout.close()
        require(process.wait() == 0, 'git cat-file failed')
        return result


# --- Recipe and product paths --------------------------------------------------------------------------

def is_recipe(path):
    if '/' not in path and path.endswith('.md'):
        return True
    if path.startswith(RECIPE_PREFIXES) or path in RECIPE_FILES:
        return True
    return any(fnmatch.fnmatchcase(path, pattern) and path.count('/') == pattern.count('/') for pattern in RECIPE_GLOBS)


def is_product(path):
    return not is_recipe(path)


def recipe_definition_sha():
    return sha(canonical(RECIPE_DEFINITION))


def is_embedded_recipe_input(path):
    return path in EMBEDDED_RECIPE_FILES or path.startswith(EMBEDDED_RECIPE_FOLDERS)


def safe_relative(path):
    pure = PurePosixPath(path)
    require(bool(path) and not pure.is_absolute() and '..' not in pure.parts and '\\' not in path and
            pure.parts[0] != '.git', 'Unsafe repository path: ' + path)
    return pure


# --- Manifest ------------------------------------------------------------------------------------------

def manifest_path(build):
    return f'{MANIFESTS}/{int(build)}.json'


def load_manifest(build, ref=None, repo=None):
    path = manifest_path(build)
    raw = (repo or Repo()).show(ref, path) if ref else (ROOT / path).read_bytes()
    value = json.loads(raw)
    require(value.get('schema') == 1 and value.get('build') == int(build), 'Wrong delivery manifest: ' + path)
    return value


def manifest_sha(build, root=ROOT):
    return sha_file(Path(root) / manifest_path(build))


def manifest_errors(value):
    """Schema problems of a draft or frozen manifest (empty list = valid)."""
    errors = []

    def check(condition, message):
        if not condition:
            errors.append(message)
    check(value.get('schema') == 1 and isinstance(value.get('build'), int), 'schema/build')
    check(isinstance(value.get('s2armAsyncPSOTestDefault', False), bool), 's2armAsyncPSOTestDefault must be a Boolean')
    check(value.get('status') in ('draft', 'frozen'), 'status must be draft or frozen')
    for key in ('base', 'components', 'product', 'images', 'tests', 'recipient', 'republish'):
        check(key in value, 'missing section ' + key)
    if errors:
        return errors
    base = value['base']
    for key in ('build', 'source', 'tree', 'run', 'attempt', 'workflow', 'jobs', 'receipt', 'identity', 'ipa'):
        check(key in base, 'base.' + key)
    check(HEX40.fullmatch(str(base.get('source'))) and HEX40.fullmatch(str(base.get('tree'))), 'base source/tree')
    check(set(base.get('jobs', {})) == {'preflight', 'application'}, 'base.jobs must name the preflight and application')
    for key, spec in value['components'].items():
        check(spec.get('mode') in COMPONENT_MODES, f'components.{key}.mode')
    for key in ('rpcs3', 'melonx'):
        check(value['components'].get(key, {}).get('mode') == 'replace' and value['components'][key].get('pin'),
              f'components.{key} must be a replaced component with a pin file')
        if value['components'].get(key, {}).get('unchangedFromBase', False) is not False:
            # The build installs the base's pinned Core again: its image is retained, never replaced.
            spec = value['components'][key]
            check(spec['unchangedFromBase'] is True and key not in value.get('images', {}).get('replaced', {}) and
                  spec.get('image') in value.get('images', {}).get('retained', {}).get(key, []),
                  f'components.{key}.unchangedFromBase needs its image retained under images.retained.{key}, not replaced')
    check(value['components'].get('melonx', {}).get('verifier') in MELONX_VERIFIERS,
          'components.melonx.verifier must name a known MeloNX Core verifier')
    for key, spec in value['components'].items():
        if spec.get('mode') == 'pinned-engine':
            errors.extend(engine_spec_errors(key, spec, value))
    dolphin = value['components'].get('dolphin', {})
    if dolphin.get('origin', {}).get('workflow') == '.github/workflows/achievement-translation-dolphin.yml':
        import dolphin_core_component as component
        mode = dolphin.get('mode')
        allowed_inputs = (component.INPUTS, component.HISTORICAL_INPUTS) if value.get('status') == 'frozen' else (component.INPUTS,)
        check(mode in ('retain', 'replace') and dolphin.get('image') == component.IMAGE and
              tuple(dolphin.get('inputs', ())) in allowed_inputs and
              HEX40.fullmatch(str(dolphin.get('upstreamRevision'))) and
              HEX64.fullmatch(str(dolphin.get('payloadFingerprint'))), 'Invalid Dolphin producer pin')
        replaced = value['images'].get('replaced', {}).get('dolphin')
        retained_images = value['images'].get('retained', {}).get('dolphin', [])
        check((mode == 'replace' and replaced == component.IMAGE and not retained_images) or
              (mode == 'retain' and replaced is None and retained_images == [component.IMAGE]),
              'Dolphin image policy differs from the component mode')
    else:
        check(dolphin.get('mode') == 'retain', 'The legacy Dolphin component must be retained')
    armsx2 = value['components'].get('armsx2', {})
    if armsx2.get('origin', {}).get('workflow') == '.github/workflows/armsx2-core.yml':
        import armsx2_core_component as component
        mode = armsx2.get('mode')
        historical_inputs = tuple(
            p for p in component.INPUTS
            if p != 'packages/armsx2_internal_bridge/ios/Classes/ARMSX2MetalSettings.h'
        )
        allowed_inputs = (component.INPUTS, historical_inputs) if value.get('status') == 'frozen' else (component.INPUTS,)
        check(mode in ('retain', 'replace') and armsx2.get('image') == component.IMAGE and
              tuple(armsx2.get('inputs', ())) in allowed_inputs and
              HEX40.fullmatch(str(armsx2.get('upstreamRevision'))) and
              HEX64.fullmatch(str(armsx2.get('payloadFingerprint'))), 'Invalid ARMSX2 producer pin')
        replaced = value['images'].get('replaced', {}).get('armsx2')
        retained_images = value['images'].get('retained', {}).get('armsx2', [])
        check((mode == 'replace' and replaced == component.IMAGE and not retained_images) or
              (mode == 'retain' and replaced is None and retained_images == [component.IMAGE]),
              'ARMSX2 image policy differs from the component mode')
    else:
        check(armsx2.get('mode') == 'retain', 'The legacy ARMSX2 component must be retained')
    for key in ('libretro', 'melonx-dependencies'):
        check(value['components'].get(key, {}).get('mode') == 'retain-archive', f'components.{key} must be a retained archive')
    check(isinstance(value['components'].get('libretro', {}).get('jitHelper', False), bool),
          'components.libretro.jitHelper (optional) must be a Boolean')
    seen = set()
    for key, spec in value['components'].items():
        if 'changedInputs' not in spec:
            continue
        entries = spec['changedInputs']
        check(spec.get('mode') in RETAINED_RULE_MODES and spec.get('inputs'),
              f'components.{key}.changedInputs only on a component with checked inputs')
        check(isinstance(entries, list), f'components.{key}.changedInputs must be a list')
        for entry in entries if isinstance(entries, list) else ():
            ok = (isinstance(entry, dict) and set(entry) == CHANGED_INPUT_KEYS and
                  isinstance(entry['path'], str) and entry['path'] and
                  all(HEX40.fullmatch(str(entry[name])) for name in ('baseBlob', 'newBlob', 'commit')) and
                  entry['baseBlob'] != entry['newBlob'])
            check(ok, f'components.{key}.changedInputs entries need exactly path, baseBlob, newBlob (different, '
                      'lowercase hex) and commit')
            if ok:
                check(entry['path'] not in seen, f'changed input listed twice: {entry["path"]}')
                seen.add(entry['path'])
    for key, spec in value['components'].items():
        if 'inheritedChangedInputs' not in spec:
            continue
        entries = spec['inheritedChangedInputs']
        check(spec.get('mode') in RETAINED_RULE_MODES and spec.get('inputs'),
              f'components.{key}.inheritedChangedInputs only on a component with checked inputs')
        check(isinstance(entries, list), f'components.{key}.inheritedChangedInputs must be a list')
        for entry in entries if isinstance(entries, list) else ():
            ok = (isinstance(entry, dict) and set(entry) == CHANGED_INPUT_KEYS | {'build'} and
                  isinstance(entry['path'], str) and entry['path'] and isinstance(entry['build'], int) and
                  all(HEX40.fullmatch(str(entry[name])) for name in ('baseBlob', 'newBlob', 'commit')) and
                  entry['baseBlob'] != entry['newBlob'])
            check(ok, f'components.{key}.inheritedChangedInputs entries need exactly path, baseBlob, newBlob '
                      '(different, lowercase hex), commit and the integer build that declared it')
            if ok:
                check(entry['path'] not in seen, f'changed input listed twice: {entry["path"]}')
                seen.add(entry['path'])
    product = value['product']
    check(isinstance(product.get('reviewedCommits'), list) and isinstance(product.get('sourceOnly'), list),
          'product.reviewedCommits and product.sourceOnly lists')
    for item in product.get('sourceOnly', []):
        check(isinstance(item.get('targetBuild'), int) and item.get('note'), 'sourceOnly entries need targetBuild and note')
    for item in product.get('promotedCommits', []):
        check(HEX40.fullmatch(str(item.get('commit'))) and item.get('note') and
              (item.get('paths') is None or (isinstance(item['paths'], list) and item['paths'] and
                                             all(isinstance(path, str) for path in item['paths']))),
              'promotedCommits entries need a full commit, a note and optionally a non-empty paths list')
    images = value['images']
    for key in ('mustChange', 'added', 'removed', 'retained', 'replaced'):
        check(key in images, 'images.' + key)
    for group in TEST_GROUPS:
        spec = value['tests'].get(group, {})
        check(spec.get('mode') in ('fresh', 'reuse', 'not-run'), f'tests.{group}.mode')
        if spec.get('mode') == 'not-run':
            check(bool(spec.get('reason')) and spec.get('commands') == [] and not spec.get('reuse') and
                  not spec.get('additions'), f'tests.{group}: unexecuted suites need a reason and no evidence claim')
        if spec.get('mode') == 'reuse':
            check(set(spec.get('reuse', {})) >= {'source', 'run', 'attempt', 'job', 'artifact', 'artifactName',
                                                  'sha256', 'bytes', 'manifest'}, f'tests.{group}.reuse pins')
    check(set(value['recipient']) >= {'path', 'sha256'}, 'recipient path and sha256')
    check(set(value['republish']) <= set(REPUBLISHED_KINDS), 'republish lists unknown archives')
    if value['status'] == 'frozen':
        for key in ('freezeCommit', 'freezeTree', 'effective', 'restore', 'effectiveDigest', 'productFiles',
                    'recipeDefinitionSHA256', 'embeddedRecipeInputs', 'commits'):
            check(key in product, 'frozen product.' + key)
        for key in ('baseImages', 'retainedFingerprints', 'replacedFingerprints', 'derivedMustChange'):
            check(key in images, 'frozen images.' + key)
        for group in TEST_GROUPS:
            check(isinstance(value['tests'][group].get('commands'), list), f'frozen tests.{group}.commands')
        check(isinstance(value.get('frozen'), dict) and value['frozen'].get('inCI') is False, 'frozen record')
        for key in ('rpcs3', 'melonx'):
            check(HEX64.fullmatch(str(value['components'][key].get('pinSha256'))), f'frozen components.{key}.pinSha256')
        for key in engine_components(value):
            check(HEX64.fullmatch(str(value['components'][key].get('pinSha256'))), f'frozen components.{key}.pinSha256')
    return errors


def engine_components(manifest):
    """{key: spec} of the pinned-engine components (empty for a manifest without that kind)."""
    return {key: spec for key, spec in manifest['components'].items() if spec.get('mode') == 'pinned-engine'}


def engine_producers(spec):
    """{name: {workflow, branch?}} of a pinned engine: `producers`, or the single `producer` named 'engine'."""
    if 'producers' in spec:
        return spec['producers']
    return {'engine': spec['producer']} if 'producer' in spec else {}


def engine_spec_errors(key, spec, manifest):
    errors = []
    label = f'components.{key}'

    def check(condition, message):
        if not condition:
            errors.append(f'{label}.{message}')

    def text(value):
        return isinstance(value, str) and bool(value)

    def relative(value):
        return text(value) and not value.startswith('/') and '..' not in value.split('/') and '\\' not in value

    def texts(value):
        return isinstance(value, list) and all(relative(item) for item in value)
    for field in PINNED_ENGINE_FIELDS:
        check(field in spec, f'{field} is required')
    if 'pin' in spec:
        check(relative(spec['pin']) and spec['pin'].endswith('.json'), 'pin must be a relative .json path')
    check('pinSha256' not in spec or HEX64.fullmatch(str(spec['pinSha256'])), 'pinSha256 must be lowercase sha256 hex')
    check(spec.get('verifier') in PINNED_ENGINE_VERIFIERS, 'verifier must be in PINNED_ENGINE_VERIFIERS')
    check(relative(spec.get('identityFile')) and '/' not in str(spec.get('identityFile')),
          'identityFile must be a file name at the app root')
    frameworks = spec.get('frameworks')
    check(texts(frameworks) and bool(frameworks) and all(
        item.startswith('Frameworks/') and item.endswith('.framework') for item in frameworks),
          'frameworks must be a non-empty list of Frameworks/<name>.framework')
    check(relative(spec.get('image')) and any(
        str(spec.get('image')).startswith(item + '/') for item in (frameworks if isinstance(frameworks, list) else ())),
          'image must be inside one of the frameworks')
    side = spec.get('sideImages')
    check(isinstance(side, list) and all(
        isinstance(item, dict) and set(item) == {'path', 'source'} and relative(item['path']) and
        item['path'].startswith('Frameworks/') and item['source'] in PINNED_ENGINE_SIDE_SOURCES for item in side),
          'sideImages must be [{path: Frameworks/..., source: one of PINNED_ENGINE_SIDE_SOURCES}]')
    check(texts(spec.get('extensions')) and all(item.endswith('.appex') for item in spec.get('extensions') or ()),
          'extensions must be a list of .appex names')
    check(texts(spec.get('legalFolders')) and all(item.startswith('Legal/') for item in spec.get('legalFolders') or ()),
          'legalFolders must be a list of Legal/... folders')
    checks = spec.get('checks')
    check(isinstance(checks, list) and all(item in PINNED_ENGINE_CHECKS for item in checks),
          'checks must come from PINNED_ENGINE_CHECKS')
    check(('producer' in spec) != ('producers' in spec), 'needs exactly one of producer or producers')
    producers = engine_producers(spec)
    check(isinstance(producers, dict) and bool(producers) and all(
        text(name) and isinstance(item, dict) and set(item) <= {'workflow', 'branch', 'subdir'} and
        relative(item.get('workflow')) and (item.get('branch') is None or text(item['branch'])) and
        (item.get('subdir') is None or (relative(item['subdir']) and '/' not in item['subdir']))
        for name, item in producers.items()), 'producers must be {name: {workflow, branch?, subdir?}}')
    pods = spec.get('podLibraries')
    check(pods is None or (isinstance(pods, list) and all(text(item) for item in pods)), 'podLibraries must be a list of names')
    resources = spec.get('appResources')
    check(resources is None or (isinstance(resources, list) and all(
        isinstance(item, dict) and set(item) == {'path', 'binary'} and relative(item['path']) and text(item['binary'])
        for item in resources)), 'appResources must be [{path, binary}]')
    exports = spec.get('exportsList')
    check(exports is None or (isinstance(exports, dict) and all(
        relative(path) and isinstance(names, list) and all(text(n) for n in names) for path, names in exports.items())),
          'exportsList must be {image path: [symbol]}')
    images = manifest.get('images', {})
    if spec.get('unchangedFromBase') is True:
        held = set(images.get('retained', {}).get(key, []))
        introduced = 'retained.' + key
    else:
        held = set(images.get('added', []))
        introduced = 'added'
    wanted = [spec.get('image')] + [item.get('path') for item in side if isinstance(item, dict)] \
        if isinstance(side, list) else [spec.get('image')]
    for image in wanted:
        if (spec.get('unchangedFromBase') is not True and image == spec.get('image')
                and image in images.get('mustChange', [])):
            continue
        check(not isinstance(image, str) or image in held, f'image {image} must be listed in images.{introduced}')
    return errors


# --- Pinned engine components --------------------------------------------------------------------------
# A built and pinned engine (XeniaCore first): its producer run is authenticated, its artifact downloaded by id and
# checked against the pin (zip digest, the pin's own verifier), extracted to dist/<key>/; its side images (binaries the
# artifact never carries, such as Apple's shader converter) are fetched from their pinned source to dist/<key>-side/,
# byte for byte, never uploaded and never modified. Nothing here runs for a manifest without the kind.

ENGINE_CACHE = 'build/standard-engine'


def engine_spec(manifest, key):
    spec = manifest['components'].get(key)
    require(spec is not None and spec.get('mode') == 'pinned-engine', f'components.{key} is not a pinned-engine component')
    return spec


def engine_dist(key, root=ROOT):
    return Path(root) / 'dist' / key


def engine_side_dist(key, root=ROOT):
    return Path(root) / 'dist' / (key + '-side')


def engine_member(path):
    """The path of an app image below dist/<key>/ (the artifact holds Frameworks/<x> at its root as <x>)."""
    require(path.startswith('Frameworks/'), 'Not a Frameworks path: ' + path)
    return path[len('Frameworks/'):]


def engine_pin_errors(spec, pin):
    """Problems of a pin file against the component that names it (empty list = usable)."""
    errors = []

    def check(condition, message):
        if not condition:
            errors.append(message)
    check(pin.get('status') == 'verified', 'the pin is not verified')
    binaries = pin.get('binaries')
    check(isinstance(binaries, dict) and binaries and all(
        isinstance(item, dict) and HEX64.fullmatch(str(item.get('sha256'))) and isinstance(item.get('bytes'), int) and
        (item.get('fingerprint') is None or HEX64.fullmatch(str(item['fingerprint']))) for item in binaries.values()),
          'binaries must be {path: {sha256, bytes}} (a Mach-O entry may add fingerprint)')
    check(HEX64.fullmatch(str(pin.get('packagedFingerprint'))), 'packagedFingerprint')
    check(pin.get('headSha') is None or HEX40.fullmatch(str(pin['headSha'])), 'headSha must be a full commit')
    producers = engine_producers(spec)
    entries = {}
    for name in producers:
        entry = pin['producers'].get(name) if isinstance(pin.get('producers'), dict) else (pin if name == 'engine' else None)
        entries[name] = entry
        check(isinstance(entry, dict) and all(isinstance(entry.get(field), int) for field in ('run', 'attempt', 'artifact', 'bytes')) and
              isinstance(entry.get('name'), str) and HEX64.fullmatch(str(entry.get('sha256'))) and
              (entry.get('headSha') is None or HEX40.fullmatch(str(entry['headSha']))),
              f'producer {name}: run, attempt, artifact, name, bytes and sha256 are required')
    if isinstance(pin.get('producers'), dict):
        check(set(pin['producers']) == set(producers), 'the pin and the component name different producers')
    for item in spec.get('appResources') or ():
        check(isinstance(binaries, dict) and item.get('binary') in binaries,
              f"appResources {item.get('path')}: its binary is not listed by the pin")
    extra = pin.get('identity')
    check(extra is None or (isinstance(extra, dict) and not set(extra) & {
        'component', 'pin', 'pinSha256', 'producers', 'binaries', 'packagedFingerprint', 'sideImages', 'run', 'artifact'}),
          'identity (optional) must be an object that does not redefine the generic identity fields')
    zips = pin.get('zips')
    if zips is not None:
        check(isinstance(zips, dict) and all(HEX64.fullmatch(str(value)) for value in zips.values()) and
              all(isinstance(entries.get(name), dict) and entries[name].get('sha256') == value
                  for name, value in zips.items()), 'zips must be {producer: sha256} equal to the producers\' artifact digests')
    return errors


def engine_pin(spec, root=ROOT):
    """The pin file a component names, authenticated by pinSha256 when the manifest carries it."""
    raw = (Path(root) / spec['pin']).read_bytes()
    require('pinSha256' not in spec or sha(raw) == spec['pinSha256'], 'The pinned engine pin changed after the freeze')
    pin = json.loads(raw)
    errors = engine_pin_errors(spec, pin)
    require(not errors, 'Wrong pinned engine pin: ' + '; '.join(errors))
    return pin


def engine_entry(spec, pin, name):
    return pin['producers'][name] if isinstance(pin.get('producers'), dict) else pin


def authenticate_engine_producer(spec, pin, name, get=None, repo=None):
    """The producer run is the pinned one: expected branch, concluded success, its head commit an ancestor of HEAD,
    exactly one unexpired artifact named after that commit with the pinned id, and its digest equal to the pin."""
    get = get or api
    entry, producer = engine_entry(spec, pin, name), engine_producers(spec)[name]
    branch = producer.get('branch') or BRANCH
    run = get('actions/runs/' + str(entry['run']))
    label = f'Pinned engine producer {name}: '
    require(run['id'] == entry['run'] and run['path'] == producer['workflow'] and run['head_branch'] == branch and
            run['status'] == 'completed' and run['conclusion'] == 'success' and run['run_attempt'] == entry['attempt'],
            label + 'not the successful pinned run of the expected workflow and branch')
    head = run['head_sha']
    require(HEX40.fullmatch(str(head)) and entry.get('headSha', head) == head and pin.get('headSha', head) == head,
            label + 'the run was built from another commit than the pin names')
    active_repo = repo or Repo()
    checked_head = resolve_git_commit(active_repo, head)[0] if head in HISTORY_REANCHOR_2026_12_13 else head
    require(active_repo.is_ancestor(checked_head, 'HEAD'), label + f'commit {head} is not an ancestor of HEAD')
    require(entry['name'].endswith('-' + head), label + 'the artifact is not named after the run commit')
    named = [item for item in get(f"actions/runs/{entry['run']}/artifacts")['artifacts'] if item['name'] == entry['name']]
    require(len(named) == 1 and named[0]['id'] == entry['artifact'] and not named[0]['expired'] and
            named[0].get('digest') == 'sha256:' + entry['sha256'] and named[0].get('size_in_bytes') == entry['bytes'],
            label + 'not exactly one unexpired artifact with the pinned id, size and digest')
    return dict(producer=name, run=entry['run'], attempt=entry['attempt'], artifact=entry['artifact'], head=head,
                archiveSHA256=entry['sha256'])


def extract_engine_zip(path, target, taken):
    """Extract safe regular members only; a member two zips both hold is refused."""
    with zipfile.ZipFile(path) as archive:
        for info in archive.infolist():
            pure = PurePosixPath(info.filename)
            require(info.filename and not pure.is_absolute() and '..' not in pure.parts and '\\' not in info.filename and
                    not stat.S_ISLNK(info.external_attr >> 16), 'Unsafe member in the engine artifact: ' + info.filename)
            if info.is_dir():
                continue
            require(info.filename not in taken, 'Two engine artifacts hold the same member: ' + info.filename)
            taken.add(info.filename)
            destination = Path(target) / pure
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(archive.read(info))
            mode = (info.external_attr >> 16) & 0o777
            if mode:
                destination.chmod(mode)


def run_engine_verifier(spec, archive, root=ROOT):
    process = subprocess.run([sys.executable, '-B', str(Path(root) / spec['verifier']), 'verify', str(archive),
                              '--pin', str(Path(root) / spec['pin'])], capture_output=True, timeout=600)
    output = (process.stdout + process.stderr).decode(errors='replace').strip()
    require(process.returncode == 0, 'The engine verifier refused the artifact: ' + output[-500:])
    return output.splitlines()[-1] if output else ''


def converter_module(root=ROOT):
    import importlib.util
    path = Path(root) / 'build-utils/xenia/validate_shader_converter.py'
    found = importlib.util.spec_from_file_location('engine_validate_shader_converter', path)
    module = importlib.util.module_from_spec(found)
    found.loader.exec_module(module)
    return module


def engine_side_source(source, root=ROOT):
    """The pinned record of a side image: {repository, release_tag, asset, bytes, sha256, signature_free_sha256}."""
    require(source in PINNED_ENGINE_SIDE_SOURCES, 'Side image source is not allow-listed: ' + str(source))
    path, _, pointer = source.partition('#')
    value = json.loads((Path(root) / path).read_text())
    for part in pointer.split('.'):
        value = value[part]
    require(all(field in value for field in ('repository', 'release_tag', 'asset', 'bytes', 'sha256',
                                             'signature_free_sha256')), 'Incomplete side image pin: ' + source)
    return value


def engine_side_url(pinned):
    return f"https://github.com/{pinned['repository']}/releases/download/{pinned['release_tag']}/{pinned['asset']}"


def fetch_url(url, attempts=GH_ATTEMPTS, opener=None, sleep=time.sleep):
    """The pinned release asset; a transient failure (no complete answer, 5xx, 429) is retried with a growing delay,
    a definitive HTTP answer (404) is raised at once. check_side_image() checks the bytes."""
    import http.client
    import urllib.error
    import urllib.request
    require(url.startswith('https://github.com/'), 'Unexpected side image host: ' + url)
    opener = opener or urllib.request.urlopen
    for attempt in range(1, attempts + 1):
        try:
            with opener(url, timeout=900) as response:
                return response.read()
        except urllib.error.HTTPError as error:
            if attempt == attempts or not (error.code >= 500 or error.code == 429):
                raise
            reason = error
        except (OSError, http.client.HTTPException) as error:
            if attempt == attempts:
                raise
            reason = error
        print(f'{url}: download attempt {attempt} of {attempts} failed ({reason}); retrying', file=sys.stderr)
        sleep(15 * attempt)


def check_side_image(data, pinned, root=ROOT):
    """Bytes and digests of the pinned side image; its signature-free digest is the unmodified-redistribution proof."""
    require(len(data) == pinned['bytes'] and sha(data) == pinned['sha256'],
            'The side image differs from its pinned bytes or sha256')
    digest = converter_module(root).signature_free_digest(data)
    require(digest == pinned['signature_free_sha256'], 'The side image differs from its pin beyond its code signature')
    return digest


def engine_download(key, manifest, root=ROOT, get=None, download=None, fetch=None, verify=None, repo=None):
    """Authenticate the producers, download and verify the artifacts, extract them, fetch the side images."""
    spec = engine_spec(manifest, key)
    root = Path(root)
    pin = engine_pin(spec, root)
    download = download or download_artifact
    fetch = fetch or fetch_url
    verify = verify or run_engine_verifier
    target = engine_dist(key, root)
    if target.exists():
        shutil.rmtree(target)
    target.mkdir(parents=True)
    taken, producers = {}, {}
    cache = root / ENGINE_CACHE / key
    cache.mkdir(parents=True, exist_ok=True)
    for name in engine_producers(spec):
        entry = engine_entry(spec, pin, name)
        producers[name] = authenticate_engine_producer(spec, pin, name, get=get, repo=repo)
        archive = cache / (name + '.zip')
        download(entry['artifact'], archive)
        data = archive.read_bytes()
        require(len(data) == entry['bytes'] and sha(data) == entry['sha256'],
                f'Downloaded engine artifact {name} differs from the pinned size or sha256')
        producers[name]['verifier'] = verify(spec, archive, root)
        subdir = engine_producers(spec)[name].get('subdir')
        place = target / subdir if subdir else target
        extract_engine_zip(archive, place, taken.setdefault(subdir, set()))
        for member in entry.get('unpack', ()):
            # Optional pin field: archives the artifact carries that hold the real tree (S2Arm's framework zips).
            nested = place / member
            require(nested.is_file(), f'The engine artifact {name} has no archive to unpack: {member}')
            extract_engine_zip(nested, place, taken[subdir])
            nested.unlink()
    side_target = engine_side_dist(key, root)
    if side_target.exists():
        shutil.rmtree(side_target)
    side = []
    for item in spec['sideImages']:
        pinned = engine_side_source(item['source'], root)
        data = fetch(engine_side_url(pinned))
        digest = check_side_image(data, pinned, root)
        destination = side_target / engine_member(item['path'])
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_bytes(data)
        side.append(dict(path=item['path'], sha256=sha(data), signatureFreeSha256=digest, url=engine_side_url(pinned)))
    return dict(component=key, pinSha256=sha(Path(root, spec['pin']).read_bytes()), producers=producers, sideImages=side,
                directory=str(target.relative_to(root)))


MACHO_MAGICS = (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf')


def engine_authenticate(key, manifest, get=None, repo=None):
    spec = engine_spec(manifest, key)
    pin = engine_pin(spec)
    return {name: authenticate_engine_producer(spec, pin, name, get=get, repo=repo) for name in engine_producers(spec)}


def engine_evidence(key, manifest, base=None, root=ROOT):
    """The extracted engine and fetched side images are the pinned bytes (read from dist/, nothing downloaded).

    The engine image carries the pin's payload fingerprint (signing keeps it) and, given the delivered base images,
    differs from the base (or equals it when the component is declared unchangedFromBase). A binary the pin lists by
    path is compared by bytes; only a Mach-O one that names a fingerprint also gets the payload-fingerprint rule. A side
    image is compared by its signature-free digest (signing changes only the signature)."""
    from delivery_benchmark import payload_fingerprint
    spec = engine_spec(manifest, key)
    root = Path(root)
    pin = engine_pin(spec, root)
    dist = engine_dist(key, root)
    image = (dist / engine_member(spec['image'])).read_bytes()
    labels = [label for label, item in pin['binaries'].items()
              if item['sha256'] == sha(image) and item['bytes'] == len(image)]
    require(labels, 'The extracted engine image is not a pinned binary')
    fingerprint = payload_fingerprint(image)
    require(fingerprint == pin['packagedFingerprint'], 'The extracted engine image differs from the pinned fingerprint')
    require(base is None or pinned_payload_rule(manifest, key, pin['packagedFingerprint'], base.get(spec['image'])),
            f'The {key} engine payload must be new to the delivery (or equal to the delivered one when declared unchanged)')
    for label, item in pin['binaries'].items():
        if '/' not in label:
            continue
        data = (dist / label).read_bytes()
        require(sha(data) == item['sha256'] and len(data) == item['bytes'], 'A pinned engine file differs: ' + label)
        if data[:4] in MACHO_MAGICS and item.get('fingerprint'):
            require(payload_fingerprint(data) == item['fingerprint'], 'A pinned engine Mach-O differs: ' + label)
    side = []
    for item in spec['sideImages']:
        pinned = engine_side_source(item['source'], root)
        data = (engine_side_dist(key, root) / engine_member(item['path'])).read_bytes()
        side.append(dict(path=item['path'], sha256=sha(data), signatureFreeSha256=check_side_image(data, pinned, root)))
    return dict(component=key, pin=spec['pin'], pinSha256=sha_file(root / spec['pin']), payloadFingerprint=fingerprint,
                packagedFingerprint=pin['packagedFingerprint'], binaries={label: item['sha256'] for label, item in
                                                                         pin['binaries'].items()}, sideImages=side)


def engine_identity(key, manifest, root=ROOT):
    """The record written at the app root (identityFile) after the engine is embedded."""
    spec = engine_spec(manifest, key)
    pin = engine_pin(spec, root)
    evidence = engine_evidence(key, manifest, root=root)
    producers = {name: {field: engine_entry(spec, pin, name)[field] for field in ('run', 'attempt', 'artifact')}
                 for name in engine_producers(spec)}
    record = dict(component=key, pin=spec['pin'], pinSha256=evidence['pinSha256'], producers=producers,
                  binaries=evidence['binaries'], packagedFingerprint=evidence['packagedFingerprint'],
                  sideImages=evidence['sideImages'])
    if len(producers) == 1:
        record.update(run=next(iter(producers.values()))['run'], artifact=next(iter(producers.values()))['artifact'])
    # Optional pin field `identity`: facts the pin authenticated that other validators read from the identity file.
    record.update(pin.get('identity') or {})
    return record


def engine_tree(folder):
    return {str(path.relative_to(folder)): path.read_bytes() for path in sorted(Path(folder).rglob('*'))
            if path.is_file()}


def engine_exports(data):
    """Exported symbols (dyld export trie) of a Mach-O image; a fat image is read through its arm64 slice."""
    sys.path.insert(0, str(Path(ROOT) / 'build-utils'))
    from validate_shader_compiler_ipa import exported_symbols
    if data[:4] in (b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'):
        wide = data[:4] == b'\xca\xfe\xba\xbf'
        stride, size = (32, 8) if wide else (20, 4)
        for index in range(int.from_bytes(data[4:8], 'big')):
            at = 8 + index * stride
            if int.from_bytes(data[at:at + 4], 'big') == 0x0100000C:
                offset = int.from_bytes(data[at + 8:at + 8 + size], 'big')
                data = data[offset:offset + int.from_bytes(data[at + 8 + size:at + 8 + 2 * size], 'big')]
                break
        else:
            raise ValueError('The image has no arm64 slice')
    return sorted(exported_symbols(data))


def engine_pods(spec, lock_text):
    """podLibraries (optional): each CocoaPods library the engine's host plugin links is in the Podfile.lock."""
    listed = set(re.findall(r'^  - ([A-Za-z0-9_.+-]+) \(', lock_text, re.M))
    missing = [name for name in spec.get('podLibraries') or () if name not in listed]
    require(not missing, f'The Podfile.lock lacks the engine pod libraries: {missing}')


def engine_extras(spec, pin, read):
    """appResources (data files byte for byte from the pin) and exportsList (exact exported symbols) of an app or IPA;
    read(relative path) -> bytes. Both are optional fields of the component."""
    for item in spec.get('appResources') or ():
        data, expected = read(item['path']), pin['binaries'][item['binary']]
        require(sha(data) == expected['sha256'] and len(data) == expected['bytes'],
                f"The app resource {item['path']} is not the pinned {item['binary']}")
    for image, names in (spec.get('exportsList') or {}).items():
        require(engine_exports(read(image)) == sorted(names), f'The exported symbols of {image} differ from exportsList')


def engine_embed(key, manifest, app, root=ROOT, run_checks=True):
    """After the workflow copied the engine into the app (ditto of the frameworks, side images byte for byte):
    prove the copies are the pinned bytes, write the identity file and run the component's checks on the app."""
    spec = engine_spec(manifest, key)
    root, app = Path(root), Path(app)
    record = engine_identity(key, manifest, root)
    dist = engine_dist(key, root)
    for framework in spec['frameworks']:
        embedded = engine_tree(app / framework)
        require(embedded and embedded == engine_tree(dist / engine_member(framework)),
                f'The embedded {framework} is not the verified engine artifact')
    for item in spec['sideImages']:
        require((app / item['path']).read_bytes() == (engine_side_dist(key, root) / engine_member(item['path'])).read_bytes(),
                f"The embedded {item['path']} is not the fetched side image")
    for folder in spec['legalFolders']:
        require((app / folder).is_dir() and any(path.is_file() for path in (app / folder).rglob('*')),
                f'{folder} is not embedded (embed the legal bundle before the engine checks)')
    pin = engine_pin(spec, root)
    engine_extras(spec, pin, lambda relative: (app / relative).read_bytes())
    lock = root / 'ios/Podfile.lock'
    if spec.get('podLibraries') and lock.is_file():
        engine_pods(spec, lock.read_text())
    (app / spec['identityFile']).write_text(json.dumps(record, indent=2) + '\n')
    results = {}
    for script in spec['checks'] if run_checks else ():
        process = subprocess.run([sys.executable, '-B', str(root / script), str(app)], capture_output=True, timeout=900)
        output = (process.stdout + process.stderr).decode(errors='replace').strip()
        require(process.returncode == 0, f'{script} refused the app: ' + output[-500:])
        results[script] = output.splitlines()[-1] if output else 'ok'
    return dict(component=key, identityFile=spec['identityFile'], identity=record, checks=results)


def engine_ipa(archive, prefix, key, manifest, evidence, root=ROOT):
    """The packaged engine of the final IPA: the image carries the pinned fingerprint, every side image its pinned
    signature-free digest (only the signature may differ), and the identity file says what the delivery embedded."""
    from delivery_benchmark import payload_fingerprint
    spec = engine_spec(manifest, key)
    pin = engine_pin(spec, root)
    require(payload_fingerprint(archive.read(prefix + spec['image'])) == pin['packagedFingerprint'],
            f'The packaged {key} engine differs from its pinned payload')
    for item in spec['sideImages']:
        pinned = engine_side_source(item['source'], root)
        digest = converter_module(root).signature_free_digest(archive.read(prefix + item['path']))
        require(digest == pinned['signature_free_sha256'], f"The packaged {item['path']} differs beyond its code signature")
    engine_extras(spec, pin, lambda relative: archive.read(prefix + relative))
    identity = json.loads(archive.read(prefix + spec['identityFile']))
    require(identity.get('component') == key and identity.get('pinSha256') == evidence['pinSha256'] and
            identity.get('packagedFingerprint') == pin['packagedFingerprint'] and
            [item['signatureFreeSha256'] for item in identity.get('sideImages', [])] ==
            [item['signatureFreeSha256'] for item in evidence['sideImages']], f'The packaged {key} identity differs')
    return dict(component=key, packagedFingerprint=pin['packagedFingerprint'],
                sideImages=[item['path'] for item in spec['sideImages']])


def engine_inventory(manifest, images):
    """Sealed native inventory {name: fingerprint}: each engine image is present with its pinned payload fingerprint
    (signing keeps it), each side image is present (its digest is compared on the IPA bytes by engine_ipa)."""
    for key, spec in engine_components(manifest).items():
        fingerprint = engine_pin(spec)['packagedFingerprint']
        require(images.get(spec['image']) == fingerprint, f'The sealed {key} engine image is not its pinned payload')
        for item in spec['sideImages']:
            require(item['path'] in images, f"The sealed inventory lacks {item['path']}")
    return len(engine_components(manifest))


def engine_receipts(manifest, base=None):
    engines = list(engine_components(manifest))
    if not engines:
        return {}
    import delivery_benchmark  # noqa: F401
    with ThreadPoolExecutor(max_workers=min(4, len(engines))) as pool:
        results = list(pool.map(lambda key: engine_evidence(key, manifest, base), engines))
    return dict(zip(engines, results))


def engine_operation(operation, key=None, app=None):
    manifest = ci_manifest()
    if operation == 'engines':
        keys = sorted(engine_components(manifest))
        helper = {'libretro-jit-helper': 'true'} if libretro_jit_helper(manifest) else {}
        write_outputs(**{name: 'true' for name in keys}, **helper)
        return dict(engines=keys, **({'libretroJitHelper': True} if helper else {}))
    if operation == 'engine-present':
        return dict(present=key in engine_components(manifest))
    if operation == 'download-engine':
        return save(f'standard-engine-{key}-download.json', engine_download(key, manifest))
    if operation == 'verify-engine':
        return save(f'standard-engine-{key}-evidence.json', engine_evidence(key, manifest))
    if operation == 'embed-engine':
        return save(f'standard-engine-{key}-embedded.json', engine_embed(key, manifest, app))
    raise ValueError('Unsupported engine operation: ' + operation)


def prepare_engines():
    manifest = ci_manifest()
    engines = engine_components(manifest)
    keys = sorted(engines)
    if not keys:
        return save('standard-engines-prepared.json', dict(engines=[], s2armPrepareInstalled=False))
    OUT.mkdir(parents=True, exist_ok=True)
    # Pre-import modules before launching worker threads.
    import delivery_benchmark  # noqa: F401
    downloads, evidences = {}, {}

    def prepare_one(key):
        dl = engine_download(key, manifest)
        ev = engine_evidence(key, manifest)
        return dl, ev

    with ThreadPoolExecutor(max_workers=min(4, len(keys))) as pool:
        results = list(pool.map(prepare_one, keys))
    for key, (dl, ev) in zip(keys, results):
        downloads[key] = save(f'standard-engine-{key}-download.json', dl)
        evidences[key] = save(f'standard-engine-{key}-evidence.json', ev)
    if 's2arm' in engines:
        subprocess.run([sys.executable, '-B', str(ROOT / 'build-utils/s2arm/engine_pin.py'), 'install-prepare'],
                       cwd=ROOT, check=True, timeout=600)
    return save('standard-engines-prepared.json', dict(
        engines=keys,
        s2armPrepareInstalled='s2arm' in engines,
        downloads={k: v['pinSha256'] for k, v in downloads.items()},
        fingerprints={k: v['payloadFingerprint'] for k, v in evidences.items()},
    ))


def embed_engines(app):
    manifest = ci_manifest()
    engines = engine_components(manifest)
    keys = sorted(engines)
    app = Path(app)
    require(app.is_dir(), 'Built application directory missing: ' + str(app))
    (app / 'Frameworks').mkdir(parents=True, exist_ok=True)
    embedded = {}
    for key in keys:
        spec = engines[key]
        dist = engine_dist(key, ROOT)
        for framework in spec['frameworks']:
            destination = app / framework
            if destination.exists():
                shutil.rmtree(destination)
            shutil.copytree(dist / engine_member(framework), destination, symlinks=True)
        if key == 'xenia' and not spec['sideImages']:
            (app / 'Frameworks/libmetalirconverter.dylib').unlink(missing_ok=True)
        for side_item in spec['sideImages']:
            side_src = engine_side_dist(key, ROOT) / engine_member(side_item['path'])
            if side_src.is_file():
                side_dst = app / side_item['path']
                side_dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(side_src, side_dst)
        if key == 's2arm':
            for src_name, dst_rel in (('sysdata', 'S2ArmSystemData'), ('licenses', 'Legal/S2Arm')):
                dst = app / dst_rel
                if dst.exists():
                    shutil.rmtree(dst)
                shutil.copytree(dist / src_name, dst, symlinks=True)
        else:
            asset_license = ROOT / 'assets/legal' / key / 'LICENSE.txt'
            if asset_license.is_file() and spec['legalFolders']:
                legal_dir = app / spec['legalFolders'][0]
                legal_dir.mkdir(parents=True, exist_ok=True)
                shutil.copy2(asset_license, legal_dir / 'LICENSE.txt')
        embedded[key] = save(f'standard-engine-{key}-embedded.json', engine_embed(key, manifest, app))
    if 's2arm' in engines:
        dolphin_sha = os.environ.get('DOLPHIN_SHA') or manifest['components']['dolphin']['upstreamRevision']
        subprocess.run([sys.executable, 'build-utils/embed_legal_bundle.py', '--validate-only',
                        '--app', str(app), '--dolphin-sha', dolphin_sha], cwd=ROOT, check=True, timeout=600)
    return save('standard-engines-embedded.json', dict(
        engines=keys,
        identityFiles={k: v['identityFile'] for k, v in embedded.items()},
    ))


# --- libretro JIT helper (opt-in) ----------------------------------------------------------------------
# components.libretro.jitHelper: true adds the libretro cores' JIT helper extension (packages/libretro_jit_helper,
# configured by build-utils/configure_libretro_ios.py and compiled with the application). Absent, nothing of it runs
# and the delivery is the one of before. After compilation its identity file is written at the app root where, like an
# engine's, it adds the helper to the validators' closed extension sets (validate_single_ipa_distribution
# IDENTITY_ENGINES).
LIBRETRO_JIT_SOURCE = 'packages/libretro_jit_helper'
LIBRETRO_JIT_SCRIPT = 'libretro-universal.js'


def libretro_jit_helper(manifest):
    """Whether the manifest opts in to the libretro JIT helper (components.libretro.jitHelper is true)."""
    return manifest['components'].get('libretro', {}).get('jitHelper') is True


def libretro_jit_helper_identity(app, manifest=None, root=ROOT):
    """libretro-jit-helper APP, after compilation: the application carries the helper with its contract and the script
    of its package; its identity file is then written at the app root (the package files by digest)."""
    from validate_single_ipa_distribution import LIBRETRO_JIT_EXTENSIONS, LIBRETRO_JIT_IDENTITY
    manifest = ci_manifest() if manifest is None else manifest
    require(libretro_jit_helper(manifest), 'The manifest does not opt in to the libretro JIT helper')
    root, app = Path(root), Path(app)
    (bundle, contract), = LIBRETRO_JIT_EXTENSIONS.items()
    helper = app / 'PlugIns' / bundle
    require((helper / 'Info.plist').is_file(), f'The application does not carry {bundle}')
    host, info = plistlib.loads((app / 'Info.plist').read_bytes()), plistlib.loads((helper / 'Info.plist').read_bytes())
    require(info.get('CFBundleIdentifier') == host.get('CFBundleIdentifier', '') + contract['bundleSuffix'] and
            info.get(contract['marker']) == '1' and
            info.get('NSExtension', {}).get('NSExtensionPrincipalClass') == contract['principalClass'],
            f'{bundle} does not carry the libretro JIT helper contract')
    script = (helper / LIBRETRO_JIT_SCRIPT).read_bytes()
    require(script == (root / LIBRETRO_JIT_SOURCE / 'ios/Resources' / LIBRETRO_JIT_SCRIPT).read_bytes(),
            f'{bundle}/{LIBRETRO_JIT_SCRIPT} differs from its package source')
    sources = {path.relative_to(root).as_posix(): sha_file(path)
               for path in sorted((root / LIBRETRO_JIT_SOURCE).rglob('*')) if path.is_file()}
    record = dict(component='libretro', build=manifest['build'], jitHelper=dict(bundle=bundle, **contract),
                  scriptSHA256=sha(script), sources=sources, physicalDeviceTested=False)
    (app / LIBRETRO_JIT_IDENTITY).write_text(json.dumps(record, indent=2) + '\n')
    return dict(identityFile=LIBRETRO_JIT_IDENTITY, identity=record)


def melonx_component(manifest):
    """The MeloNX Core verifier module the manifest names, bound to the pin it declares."""
    spec = manifest['components']['melonx']
    name = MELONX_VERIFIERS.get(spec.get('verifier'))
    require(name is not None, 'Unknown MeloNX Core verifier: ' + repr(spec.get('verifier')))
    module = importlib.import_module(name)
    require(spec.get('pin') == module.PIN, 'The MeloNX Core pin does not belong to its verifier')
    return module


def ci_build():
    value = os.environ.get('BUILD_NUMBER', '')
    require(value.isdecimal(), 'BUILD_NUMBER must come from the preflight outputs')
    return int(value)


def ci_manifest():
    value = load_manifest(ci_build())
    require(value['status'] == 'frozen' and not manifest_errors(value), 'The delivery manifest is not frozen: ' +
            '; '.join(manifest_errors(value)))
    return value


def artifact_prefix(build, source):
    return f'RewindBox-Build{int(build)}-{source}'


def artifact_name(build, source, attempt, suffix):
    return f'{artifact_prefix(build, source)}-attempt{attempt}-{suffix}'


def subject_build(subject):
    """The build requested by `[ipa-delivery:NNN]` at the start of the commit subject (None when absent).

    The workflow gate is startsWith(head_commit.message, '[ipa-delivery:'), so a tag quoted in a body or
    later in a subject never starts a delivery."""
    found = TRIGGER.findall(subject)
    require(len(found) <= 1, 'The commit subject requests several builds: ' + subject)
    if not found:
        return None
    require(subject.startswith('[ipa-delivery:%s]' % found[0]),
            'The delivery tag must start the commit subject: ' + subject)
    return int(found[0])


def execution():
    source = os.environ['GITHUB_SHA']
    repo = Repo()
    require(HEX40.fullmatch(source) and source == repo.commit('HEAD'), 'Checkout differs from the workflow SHA')
    return dict(source=source, tree=repo.tree_of('HEAD'), run=int(os.environ['GITHUB_RUN_ID']),
                attempt=int(os.environ['GITHUB_RUN_ATTEMPT']))


# --- Base (last verified delivered IPA) -----------------------------------------------------------------

def read_worktree(path):
    target = ROOT / path
    return target.read_bytes() if target.is_file() else None


def verify_base(value, read=None):
    """The committed receipts of the base delivery, bound by digest (offline). Returns the base images."""
    read = read or read_worktree
    base = value['base']
    receipt_raw = read(base['receipt']['path'])
    require(receipt_raw is not None and sha(receipt_raw) == base['receipt']['sha256'], 'The base delivery receipt changed')
    receipt = json.loads(receipt_raw)
    run = receipt['execution']
    jobs = {job['name']: job['id'] for job in base['jobs'].values()}
    require(receipt['result'] == 'delivered-and-verified' and receipt['build'] == base['build'] and
            run['source'] == base['source'] and run['tree'] == base['tree'] and run['run'] == base['run'] and
            run['attempt'] == base['attempt'] and run['branch'] == BRANCH and run['runConclusion'] == 'success' and
            set(jobs) <= set(run['jobs']) and
            all(run['jobs'][name]['id'] == job and run['jobs'][name]['conclusion'] == 'success'
                for name, job in jobs.items()) and
            # A standard-recipe base also lists its republish and test jobs; a test job is skipped
            # when its passed evidence was reused (611), never failed.
            all(value['conclusion'] in ('success', 'skipped') for value in run['jobs'].values()),
            'The base receipt differs from the pinned delivery run')
    require(all(receipt['ipa'][key] == base['ipa'][key] for key in ('name', 'producerName', 'bytes', 'sha256')),
            'The base receipt names another IPA')
    folder = PurePosixPath(base['receipt']['path']).parent
    proofs = receipt['proofFiles']
    require(len(proofs) == base['receipt']['proofFiles'], 'The base receipt proof inventory changed')
    for name, digest in proofs.items():
        safe_relative(name)
        raw = read(str(folder / name))
        require(raw is not None and sha(raw) == digest, 'Base proof file differs: ' + name)
    identity_raw = read(base['identity']['path'])
    require(identity_raw is not None and sha(identity_raw) == base['identity']['sha256'] ==
            proofs[PurePosixPath(base['identity']['path']).name], 'The base signed payload identity changed')
    identity = json.loads(identity_raw)
    require(len(identity['images']) == base['identity']['images'] and identity['ipaSha256'] == base['ipa']['sha256'] and
            identity['ipaBytes'] == base['ipa']['bytes'], 'The base image inventory differs from the delivered IPA')
    return identity['images']


def authenticate_base(value, get=None):
    get = get or api
    base = value['base']
    run = get(f"actions/runs/{base['run']}/attempts/{base['attempt']}")
    require(run['id'] == base['run'] and run['head_sha'] == base['source'] and run['conclusion'] == 'success' and
            run['run_attempt'] == base['attempt'] and run['head_branch'] == BRANCH and run['path'] == base['workflow'],
            'Wrong delivered base run')
    jobs = {}
    for key, job in base['jobs'].items():
        actual = get('actions/jobs/' + str(job['id']))
        require(actual['id'] == job['id'] and actual['name'] == job['name'] and actual['run_id'] == base['run'] and
                actual['head_sha'] == base['source'] and actual['run_attempt'] == base['attempt'] and
                actual['conclusion'] == 'success', 'Wrong delivered base job: ' + key)
        jobs[key] = dict(id=job['id'], name=job['name'], conclusion=actual['conclusion'])
    return dict(result='authenticated', build=base['build'], source=base['source'], run=base['run'],
                attempt=base['attempt'], workflow=base['workflow'], jobs=jobs, ipa=base['ipa'])


# --- Effective tree ------------------------------------------------------------------------------------

def apply_promoted(repo, base, effective, promoted, restored, records, conflicts):
    """Apply, before the replay, product changes that the base delivery deferred.

    A promoted commit precedes the base; the base delivery restored its product paths (they are in its
    restore records), so its work is absent from the base effective tree. The listed commits are applied
    in history order, optionally limited to some of their product paths, with the rule of a reviewed
    commit: every change must start from the bytes already in the effective tree. Paths left out stay
    deferred."""
    previous = None
    restored = set(restored or ())
    for item in promoted:
        commit = repo.commit(item['commit'])
        require(commit != repo.commit(base) and repo.is_ancestor(commit, base),
                'A promoted commit must precede the base delivery: ' + commit[:12])
        require(previous is None or repo.is_ancestor(previous, commit),
                'Promoted commits must be listed in history order: ' + commit[:12])
        previous = commit
        changes = [change for change in repo.changes(commit) if is_product(change[0])]
        changed = {path for path, _, _ in changes}
        scope = set(item['paths']) if item.get('paths') is not None else changed
        require(scope and scope <= changed, 'A promoted path is not a product change of its commit: ' +
                repr(sorted(scope - changed)[:5]))
        require(scope <= restored, 'A promoted path was not deferred by the base delivery: ' +
                repr(sorted(scope - restored)[:5]))
        for path, old, new in changes:
            if path not in scope:
                continue
            if effective.get(path) != old:
                conflicts.append(dict(commit=commit, path=path, parent=list(old) if old else None,
                                      effective=list(effective[path]) if path in effective else None, promoted=True))
            elif new is None:
                effective.pop(path, None)
            else:
                effective[path] = new
        records.append(dict(commit=commit, subject=repo.subject(commit), role='promoted', productPaths=len(scope),
                            partial=item.get('paths') is not None))


def replay(repo, base, head, reviewed, source_only, base_entries=None, promoted=(), restored=None):
    """Replay base..head from the base tree, applying only the reviewed commits' product changes.

    `base_entries` is the product tree the base delivery compiled (base_effective_entries); the raw
    base source tree when omitted. `promoted` (with the base's `restored` paths) applies deferred work
    that precedes the base first (apply_promoted)."""
    # Maintainer decision, 4 November 2026: merges already integrated on the delivery branch are accepted after
    # review. The delivery history is the first-parent line of HEAD; each commit on it, a merge included, is
    # classified on its own (a merge as the one change its side branch brings; side-branch commits cannot be
    # classified separately) and a reviewed change must still start from the effective bytes.
    require(repo.on_first_parent_line(repo.commit(base), head), 'The base is not on the first-parent line of HEAD')
    reviewed = {repo.commit(c) for c in reviewed}
    source_only = {repo.commit(c) for c in source_only}
    require(not reviewed & source_only, 'A commit is both reviewed and source-only')
    base_entries = (dict(base_entries) if base_entries is not None else
                    {p: e for p, e in repo.entries(base).items() if is_product(p)})
    effective = dict(base_entries)
    commits = repo.first_parent_commits(base, head)
    records, deferred, conflicts, unclassified = [], {}, [], []
    apply_promoted(repo, base, effective, promoted, restored, records, conflicts)
    for commit in commits:
        changes = [change for change in repo.changes(commit) if is_product(change[0])]
        role = ('reviewed' if commit in reviewed else 'sourceOnly' if commit in source_only else
                'recipe' if not changes else 'unclassified')
        records.append(dict(commit=commit, subject=repo.subject(commit), role=role, productPaths=len(changes)))
        if repo.is_merge(commit):
            records[-1]['merge'] = True
        if role == 'reviewed':
            for path, old, new in changes:
                if effective.get(path) != old:
                    conflicts.append(dict(commit=commit, path=path,
                                          parent=list(old) if old else None,
                                          effective=list(effective[path]) if path in effective else None))
                elif new is None:
                    effective.pop(path, None)
                else:
                    effective[path] = new
        elif role == 'sourceOnly':
            deferred[commit] = sorted(path for path, _, _ in changes)
        elif role == 'unclassified':
            unclassified.append(dict(records[-1], paths=sorted(path for path, _, _ in changes)))
    present = set(commits)
    missing = sorted((reviewed | source_only) - present)
    return dict(base=base, head=head, baseEntries=base_entries, effective=effective, commits=records,
                deferred=deferred, conflicts=conflicts, unclassified=unclassified, missing=missing)


def delta(before, after):
    """{path: after-entry or None} for every path whose entry differs."""
    return {path: after.get(path) for path in sorted(set(before) | set(after)) if before.get(path) != after.get(path)}


def entry_record(entry, digests):
    return None if entry is None else dict(mode=entry[0], gitBlob=entry[1], sha256=digests[entry[1]])


def digest_records(records):
    digest = hashlib.sha256()
    for path, mode, value in sorted(records):
        digest.update(f'{path}\0{mode}\0{value}\n'.encode())
    return digest.hexdigest()


def base_manifest_at(repo, base):
    """The frozen manifest of the base delivery as committed at its source, or None for a base that an
    earlier recipe delivered (no standard manifest there, e.g. 610)."""
    base_git, _ = base_git_source(repo, base)
    path = manifest_path(base['build'])
    if repo.run('cat-file', '-e', f'{base_git}:{path}', check=False).returncode:
        return None
    value = json.loads(repo.show(base_git, path))
    product = value.get('product', {})
    require(value.get('build') == base['build'] and value.get('status') == 'frozen' and
            isinstance(product.get('restore'), dict) and HEX64.fullmatch(str(product.get('effectiveDigest'))),
            'The base delivery manifest at its source is not the frozen manifest of the base build')
    return value


def base_effective_entries(repo, manifest):
    """The product tree the base delivery compiled, rebuilt from git objects.

    A base delivered by this recipe compiled its frozen effective tree: its source tree with the restore
    records of its manifest applied. The raw source tree can carry product work that the base deferred
    (611 deferred b06888a9 and restored its 83 product paths); replaying from it would absorb that work
    without review. The rebuilt tree is bound to the base manifest's effectiveDigest."""
    base = manifest['base']
    base_git, _ = base_git_source(repo, base)
    entries = {path: entry for path, entry in repo.entries(base_git).items() if is_product(path)}
    frozen = base_manifest_at(repo, base)
    if frozen is None:
        return dict(entries=entries, digest=None, restored=[])
    restore = frozen['product']['restore']
    for path, record in restore.items():
        safe_relative(path)
        require(is_product(path), 'A base restore path is a recipe path: ' + path)
        if record is None:
            entries.pop(path, None)
        else:
            entries[path] = (record['mode'], record['gitBlob'])
    digests = repo.blob_digests(obj for _, obj in entries.values())
    digest = digest_records((path, mode, digests[obj]) for path, (mode, obj) in entries.items())
    anchor = HISTORY_REANCHOR_2026_12_13.get(base['source'])
    if anchor is not None and 'nonBrandingEffectiveDigest' in anchor:
        require(RETIRED_BRANDING_PREVIEW not in entries,
                'Retired branding image is present in the re-anchored base effective tree')
        require(frozen['product']['effectiveDigest'] == anchor['originalEffectiveDigest'],
                'The base frozen manifest effectiveDigest differs from the pinned anchor')
        non_branding = digest_records(
            (path, mode, digests[obj]) for path, (mode, obj) in entries.items()
            if path not in REWRITE_BRANDING_PRODUCT_PATHS)
        require(non_branding == anchor['nonBrandingEffectiveDigest'],
                'The re-anchored base non-branding product tree differs from the delivered IPA')
        require(digest == anchor['rewrittenEffectiveDigest'],
                'The re-anchored base effective tree differs from its pinned rewrittenEffectiveDigest')
    else:
        require(digest == frozen['product']['effectiveDigest'],
                'The delivered base effective tree cannot be rebuilt from its frozen manifest')
    return dict(entries=entries, digest=digest, restored=sorted(restore))


def base_effective_paths(repo, manifest):
    """Product paths of the delivered base tree (paths only: the freeze bound its digest)."""
    base = manifest['base']
    base_git, _ = base_git_source(repo, base)
    paths = {path for path in repo.entries(base_git) if is_product(path)}
    frozen = base_manifest_at(repo, base)
    recorded = manifest['product'].get('baseEffectiveDigest')
    if frozen is None:
        require(recorded is None, 'The manifest names a base effective tree that the base did not freeze')
        return paths
    anchor = HISTORY_REANCHOR_2026_12_13.get(base['source'])
    if anchor is not None and 'rewrittenEffectiveDigest' in anchor:
        require(frozen['product']['effectiveDigest'] == anchor['originalEffectiveDigest'],
                'The base frozen manifest effectiveDigest differs from the pinned anchor')
        expected_base_digest = anchor['rewrittenEffectiveDigest']
    else:
        expected_base_digest = frozen['product']['effectiveDigest']
    require(recorded == expected_base_digest,
            'The frozen manifest was not replayed from the delivered base effective tree')
    for path, record in frozen['product']['restore'].items():
        if record is None:
            paths.discard(path)
        else:
            paths.add(path)
    return paths


def manifest_effective_tree(repo, manifest, head):
    """effective_tree() of a draft or frozen manifest, replayed from its delivered base tree."""
    base = base_effective_entries(repo, manifest)
    base_git, _ = base_git_source(repo, manifest['base'], head)
    product = manifest['product']
    tree = effective_tree(repo, base_git, head,
                          [item['commit'] for item in product['reviewedCommits']],
                          [item['commit'] for item in product['sourceOnly']], base['entries'],
                          product.get('promotedCommits', []), base['restored'])
    tree.update(baseEffectiveDigest=base['digest'], baseRestored=base['restored'])
    return tree


def effective_tree(repo, base, head, reviewed, source_only, base_entries=None, promoted=(), restored=None):
    """The replay plus everything the manifest records about the effective tree."""
    result = replay(repo, base, head, reviewed, source_only, base_entries, promoted, restored)
    effective = result['effective']
    head_entries = {p: e for p, e in repo.entries(head).items() if is_product(p)}
    changed = delta(result['baseEntries'], effective)
    restore = delta(head_entries, effective)
    # Every changed or restored entry is an entry of the effective tree, so one pass hashes them all.
    digests = repo.blob_digests(obj for _, obj in effective.values())
    result.update(
        headEntries=head_entries,
        effectiveRecords={path: entry_record(entry, digests) for path, entry in changed.items()},
        restoreRecords={path: entry_record(entry, digests) for path, entry in restore.items()},
        effectiveDigest=digest_records((path, mode, digests[obj]) for path, (mode, obj) in effective.items()),
        productFiles=len(effective))
    return result


class EffectiveReader:
    """Read files of an effective tree from git objects (local checks, synthetic tests)."""

    def __init__(self, repo, effective):
        self.repo, self.effective = repo, effective

    def read(self, path):
        entry = self.effective.get(path)
        return None if entry is None else self.repo.blob(entry[1])

    def exists(self, path):
        prefix = path.rstrip('/') + '/'
        return path in self.effective or any(p.startswith(prefix) for p in self.effective)

    def listing(self, prefix):
        return sorted(p for p in self.effective if p.startswith(prefix))


def worktree_record(root, path):
    target = Path(root) / path
    info = os.lstat(target)
    if stat.S_ISLNK(info.st_mode):
        return '120000', sha(os.fsencode(os.readlink(target)))
    require(stat.S_ISREG(info.st_mode), 'Not a regular product file: ' + path)
    return ('100755' if info.st_mode & stat.S_IXUSR else '100644'), sha_file(target)


def restore_paths(manifest):
    return manifest['product']['restore']


def expected_product_paths(repo, manifest, head):
    """Product paths of the effective tree, computed two ways that must agree."""
    product = manifest['product']
    base_paths = base_effective_paths(repo, manifest)
    from_base = (base_paths | {p for p, e in product['effective'].items() if e}) - \
        {p for p, e in product['effective'].items() if e is None}
    head_paths = {p for p in repo.entries(head) if is_product(p)}
    from_head = (head_paths | {p for p, e in product['restore'].items() if e}) - \
        {p for p, e in product['restore'].items() if e is None}
    require(from_base == from_head, 'The manifest effective and restore records disagree: ' +
            repr(sorted(from_base ^ from_head)[:20]))
    return from_base


def recipe_only_since(repo, freeze, head):
    require(repo.is_ancestor(freeze, head), 'The freeze commit is not an ancestor of this checkout')
    require(not repo.merges(freeze, head), 'Merge commit after the freeze')
    later = []
    for commit in repo.commits(freeze, head):
        product = [path for path, _, _ in repo.changes(commit) if is_product(path)]
        require(not product, f'Commit {commit} after the freeze changes product paths: {product[:10]}')
        later.append(commit)
    return later


def effective_index(repo, manifest, head='HEAD'):
    """A temporary index holding HEAD with the manifest restore applied (the effective tree)."""
    handle, name = tempfile.mkstemp(prefix='effective-index-')
    os.close(handle)
    os.unlink(name)
    environment = dict(os.environ, GIT_INDEX_FILE=name)
    repo.run('read-tree', head, env=environment)
    lines = []
    for path, entry in sorted(restore_paths(manifest).items()):
        lines.append(f'0 {"0" * 40}\t{path}' if entry is None else f"{entry['mode']} {entry['gitBlob']}\t{path}")
    if lines:
        repo.run('update-index', '--index-info', input=('\n'.join(lines) + '\n').encode(), env=environment)
    repo.run('update-index', '-q', '--refresh', env=environment, check=False)
    return name, environment


def verify_materialized(repo, manifest, head=None):
    """The working tree is exactly the effective tree: digest recomputed from the files themselves."""
    product = manifest['product']
    head = head or repo.commit('HEAD')
    later = recipe_only_since(repo, product['freezeCommit'], head)
    paths = expected_product_paths(repo, manifest, head)
    for path, entry in product['restore'].items():
        if entry is None:
            require(not os.path.lexists(repo.root / path), 'A path absent from the effective tree exists: ' + path)
    records = [(path, *worktree_record(repo.root, path)) for path in sorted(paths)]
    digest = digest_records(records)
    if digest != product['effectiveDigest']:
        index, environment = effective_index(repo, manifest, head)
        try:
            changed = repo.text('diff', '--name-only', env=environment).split()
        finally:
            Path(index).unlink(missing_ok=True)
        raise ValueError('The working tree is not the frozen effective tree; differing paths: ' + repr(changed[:30]))
    index, environment = effective_index(repo, manifest, head)
    try:
        changed = repo.text('diff', '--name-only', env=environment).split()
    finally:
        Path(index).unlink(missing_ok=True)
    require(not changed, 'Tracked files differ from the effective tree: ' + repr(changed[:30]))
    return dict(result='verified', effectiveDigest=digest, productFiles=len(records), restored=len(product['restore']),
                freezeCommit=product['freezeCommit'], laterRecipeOnlyCommits=later)


def materialize_tree(repo, manifest, head=None):
    """Restore the effective tree in the working tree from git objects, then verify it."""
    head = head or repo.commit('HEAD')
    product = manifest['product']
    recipe_only_since(repo, product['freezeCommit'], head)
    restore = product['restore']
    head_entries = repo.entries(head)
    for path, entry in sorted(restore.items()):
        safe_relative(path)
        require(is_product(path), 'A restore path is a recipe path: ' + path)
        if entry is None:
            require(path in head_entries, 'A restore deletion is not tracked at HEAD: ' + path)
    real_root = os.path.realpath(repo.root)

    def inside(path):
        # No parent folder of a restored path may be a symlink leading out of (or around) the tree.
        parent = os.path.realpath((repo.root / path).parent)
        require(parent == os.path.join(real_root, os.path.dirname(path)).rstrip(os.sep) and
                os.path.commonpath([real_root, parent]) == real_root, 'A restore path crosses a symlinked folder: ' + path)

    for path, entry in sorted(restore.items()):
        if os.path.lexists((repo.root / path).parent):
            inside(path)
        if entry is None and os.path.lexists(repo.root / path):
            (repo.root / path).unlink()
    for path, entry in sorted(restore.items()):
        if entry is None:
            continue
        data = repo.blob(entry['gitBlob'])
        require(sha(data) == entry['sha256'], 'Effective blob digest differs: ' + path)
        target = repo.root / path
        if os.path.lexists(target):
            require(not target.is_dir() or target.is_symlink(), 'A restore target is a directory: ' + path)
            target.unlink()
        target.parent.mkdir(parents=True, exist_ok=True)
        inside(path)
        if entry['mode'] == '120000':
            os.symlink(os.fsdecode(data), target)
        else:
            target.write_bytes(data)
            target.chmod(0o755 if entry['mode'] == '100755' else 0o644)
    return verify_materialized(repo, manifest, head)


# --- Test groups ---------------------------------------------------------------------------------------

def base_groups():
    """The delivered 610 groups (rewind610_checks.GROUPS) with the standard delivery contract."""
    import rewind610_checks as checks610
    groups = {}
    for group in TEST_GROUPS:
        commands = []
        for name, argv in checks610.GROUPS[group]:
            commands.append([name, list(CONTRACT_TEST) if name == 'delivery-contract-tests' else list(argv)])
        groups[group] = commands
    return groups


def expand_commands(group, spec, listing):
    """Frozen command list of one group: the base commands plus the manifest additions."""
    if spec.get('mode') == 'not-run':
        require(spec.get('reason') and spec.get('commands') == [] and not spec.get('reuse') and
                not spec.get('additions'), 'Unexecuted suites cannot claim commands or reused evidence')
        return []
    commands = [[name, list(argv)] for name, argv in base_groups()[group]]
    additions = spec.get('additions', {})
    tests = list(additions.get('flutterTests', []))
    for pattern in additions.get('flutterTestGlobs', []):
        tests += [p for p in listing(pattern.split('*')[0]) if fnmatch.fnmatchcase(p, pattern) and
                  p.count('/') == pattern.count('/') and p not in tests]
    for command in commands:
        if command[0] == 'flutter-analysis':
            command[1] += [path for path in additions.get('analyze', []) if path not in command[1]]
        elif command[0] == 'flutter-behavior':
            command[1] += [path for path in tests if path not in command[1]]
    names = {name for name, _ in commands}
    argvs = {tuple(argv): name for name, argv in commands}
    for name, argv in additions.get('commands', []):
        require(name not in names, 'Duplicated test command name: ' + name)
        # One job runs a command once: the same argv on the same tree and runner repeats the same check
        # (616..718 ran test/rpcs3_diagnostics546_native_test.py twice, under two names, same log bytes).
        require(tuple(argv) not in argvs, f'{name} repeats the identical command {argvs.get(tuple(argv))} of its group')
        names.add(name)
        argvs[tuple(argv)] = name
        commands.append([name, list(argv)])
    return commands


INPUT_ROOTS = ('lib/', 'test/', 'packages/', '.github/', 'build-utils/', 'tools/', 'native/', 'assets/')


def command_inputs(commands):
    """Repository paths named by group commands (inputs; outputs live under build/)."""
    paths = []
    for _, argv in commands:
        for token in argv[1:]:
            if token.startswith(INPUT_ROOTS) and token not in paths:
                paths.append(token)
    return paths


def missing_command_inputs(commands, exists):
    return [path for path in command_inputs(commands) if not exists(path)]


def recipe_reads(repo, ref, commands):
    """Recipe-path files the group commands actually read, besides the always-rerun contract test.

    Scripts named by the commands, the .github/diagnostics modules they import (transitively), and
    exact recipe paths quoted in the Python or Dart test sources the commands run.
    """
    entries = repo.entries(ref)
    contract = CONTRACT_TEST[-1]
    # Analysed folders are not executed; executed files are named one by one.
    queue = [path for path in command_inputs(commands) if path in entries and path != contract]
    seen, reads = set(), set()
    quoted = re.compile(r"""['"]([A-Za-z0-9_./-]+)['"]""")
    while queue:
        path = queue.pop()
        if path in seen or path not in entries or path == contract:
            continue
        seen.add(path)
        if is_recipe(path):
            reads.add(path)
        if path.endswith('.py'):
            try:
                tree = ast.parse(repo.show(ref, path))
            except SyntaxError:
                continue
            for node in ast.walk(tree):
                names = []
                if isinstance(node, ast.Import):
                    names = [alias.name.split('.')[0] for alias in node.names]
                elif isinstance(node, ast.ImportFrom) and node.module and not node.level:
                    names = [node.module.split('.')[0]]
                elif isinstance(node, ast.Constant) and isinstance(node.value, str) and node.value in entries and \
                        is_recipe(node.value):
                    queue.append(node.value)
                queue += [f'.github/diagnostics/{name}.py' for name in names]
        elif path.endswith('.dart'):
            for literal in quoted.findall(repo.show(ref, path).decode(errors='replace')):
                if literal in entries and is_recipe(literal):
                    queue.append(literal)
    return sorted(reads)


def recipe_read_digests(repo, ref, commands):
    entries = repo.entries(ref)
    return {path: entries[path][1] for path in recipe_reads(repo, ref, commands)}


def run_group(group):
    """Fresh test job: run every frozen command of the group on the materialized effective tree."""
    import rewind608_checks as checks608
    manifest = ci_manifest()
    require(group in TEST_GROUPS and manifest['tests'][group]['mode'] == 'fresh', 'This group is not fresh: ' + group)
    contract = verify_source()
    commands = manifest['tests'][group]['commands']
    directory = VALIDATION / group
    directory.mkdir(parents=True, exist_ok=True)
    repo = Repo()
    receipt = dict(schema=1, result='running', group=group, build=manifest['build'], execution=execution(),
                   effectiveDigest=manifest['product']['effectiveDigest'],
                   manifestSHA256=manifest_sha(manifest['build']),
                   recipeReads=recipe_read_digests(repo, 'HEAD', commands), sourceContract=contract['effective'],
                   commands=[], physicalDeviceTested=False, translationModelsDownloaded=False)
    if group == 'native':
        receipt['xcodeVersion'] = subprocess.check_output(['xcodebuild', '-version'], text=True).strip()
        receipt['swiftVersion'] = subprocess.check_output(['xcrun', 'swift', '--version'], text=True).strip()
        require(receipt['xcodeVersion'].startswith('Xcode 16.4\n'), 'Select Xcode16.4 before targeted tests')
    first_failure = 0
    for name, arguments in commands:
        start = time.monotonic()
        log = directory / (name + '.log')
        print('+ ' + ' '.join(arguments), flush=True)
        with log.open('wb') as output:
            try:
                code = subprocess.run(arguments, cwd=ROOT, stdout=output, stderr=subprocess.STDOUT,
                                      timeout=1800).returncode
            except subprocess.TimeoutExpired:
                code = 124
        raw = log.read_bytes()
        print(raw.decode(errors='replace')[-18000:], flush=True)
        receipt['commands'].append(dict(name=name, argv=list(arguments), exitCode=code,
                                        seconds=round(time.monotonic() - start, 3), log=log.name, logSHA256=sha(raw)))
        if code:
            first_failure = first_failure or code
            receipt['result'] = 'failed'
        (directory / 'validation.json').write_text(json.dumps(receipt, indent=2) + '\n')
    if first_failure:
        raise SystemExit(first_failure)
    receipt['result'] = 'passed'
    if group == 'native':
        result = json.loads((ROOT / 'build/ra-session-validation/validation.json').read_bytes())
        receipt['centralSessionXCTest'] = checks608.validate_central_receipt(result)
    (directory / 'validation.json').write_text(json.dumps(receipt, indent=2) + '\n')
    return receipt


def check_group_receipt(receipt, group, execution_value, manifest, directory, reads):
    import rewind608_checks as checks608
    require(receipt['result'] == 'passed' and receipt['group'] == group and receipt['build'] == manifest['build'] and
            receipt['execution'] == execution_value, 'Wrong test execution receipt: ' + group)
    require(receipt['effectiveDigest'] == manifest['product']['effectiveDigest'],
            'Tests ran on another effective product tree: ' + group)
    expected = manifest['tests'][group]['commands']
    require([[c['name'], c['argv']] for c in receipt['commands']] == expected,
            'A required test command was omitted, replaced or reordered: ' + group)
    require(all(c['exitCode'] == 0 for c in receipt['commands']), 'A required test command did not succeed: ' + group)
    for command in receipt['commands']:
        require(sha((directory / command['log']).read_bytes()) == command['logSHA256'], 'Test command log changed')
    require(receipt['recipeReads'] == reads, 'A recipe file the test group reads changed: ' + group)
    if group == 'native':
        require(receipt['xcodeVersion'].startswith('Xcode 16.4\n'), 'Wrong targeted native compiler')
        require('Apple Swift version 6.' in receipt['swiftVersion'], 'Translation was not compiled with Swift6')
        checks608.validate_central_receipt(receipt['centralSessionXCTest'])
    return receipt


def run_jobs(current, get=None):
    get = get or api
    value = get(f"actions/runs/{current['run']}/attempts/{current['attempt']}/jobs?per_page=100")
    require(value['total_count'] == len(value['jobs']) <= 100, 'Unexpected job pagination')
    jobs = {}
    for job in value['jobs']:
        require(job['name'] not in jobs, 'Duplicated job name in this run: ' + job['name'])
        jobs[job['name']] = job
    return jobs


def check_job(job, current, group):
    require(job['head_sha'] == current['source'] and job['run_id'] == current['run'] and
            job['run_attempt'] == current['attempt'] and job['status'] == 'completed' and
            job['conclusion'] == 'success', f'The {group} job of this run did not succeed')
    require(REQUIRED_STEPS[group] <= {s['name'] for s in job['steps'] if s['conclusion'] == 'success'},
            f'The {group} job omitted a required step')


def upload_binding(log, name, artifact, digest, size):
    """The job log line upload-artifact prints for this exact artifact (job-level binding)."""
    require(f'SHA256 digest of uploaded artifact zip is {digest}' in log and
            f'Artifact {name} has been successfully uploaded! Final size is {size} bytes. Artifact ID is {artifact}' in log,
            'The job log does not show this artifact upload: ' + name)


def fetch_evidence(artifact, size, digest, folder):
    archive = COMPONENTS / f'{folder}.zip'
    archive.parent.mkdir(parents=True, exist_ok=True)
    if not archive.is_file() or sha_file(archive) != digest:
        temporary = archive.with_suffix('.part')
        download_artifact(artifact, temporary)
        require(temporary.stat().st_size == size and sha_file(temporary) == digest, 'Evidence archive bytes differ')
        temporary.replace(archive)
    from rewind606_engine import safe_members
    target = COMPONENTS / folder
    if target.exists():
        shutil.rmtree(target)
    with zipfile.ZipFile(archive) as z:
        safe_members(z)
        z.extractall(target)
    return target


def fresh_evidence(group, job, current, manifest, get=None, log=None):
    get = get or api
    check_job(job, current, group)
    name = artifact_name(manifest['build'], current['source'], current['attempt'], 'tests-' + group)
    found = get(f"actions/runs/{current['run']}/artifacts?name={name}&per_page=100")
    matching = [a for a in found['artifacts'] if a['name'] == name]
    require(len(matching) == 1, 'Missing or duplicated test evidence artifact: ' + name)
    artifact = matching[0]
    digest = (artifact.get('digest') or '').removeprefix('sha256:')
    require(HEX64.fullmatch(digest) and not artifact['expired'] and artifact['workflow_run']['id'] == current['run'] and
            artifact['workflow_run']['head_sha'] == current['source'], 'Wrong test evidence artifact binding: ' + name)
    text = log(job['id']) if log else job_log(job['id'])
    upload_binding(text, name, artifact['id'], digest, artifact['size_in_bytes'])
    directory = fetch_evidence(artifact['id'], artifact['size_in_bytes'], digest, 'tests-' + group)
    receipt = json.loads((directory / 'validation.json').read_bytes())
    reads = recipe_read_digests(Repo(), 'HEAD', manifest['tests'][group]['commands'])
    check_group_receipt(receipt, group, current, manifest, directory, reads)
    return dict(result='authenticated', evidenceMode='fresh', kind=group, execution=current, job=job['id'],
                artifact=artifact['id'], artifactName=name, archiveSHA256=digest,
                archiveBytes=artifact['size_in_bytes'], receipt=receipt, testsExecutedInThisRun=True)


def job_log(job_id, attempts=8):
    import http.client
    for attempt in range(attempts):
        try:
            text = api_text(f'actions/jobs/{job_id}/logs')
            if 'SHA256 digest of uploaded artifact zip is' in text:
                return text
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError, http.client.HTTPException) as error:
            # A request that got no complete answer (the blob redirect's urlopen raises urllib/socket errors, which
            # are OSError) is retried like a log that is not yet complete.
            print(f'job {job_id} log: request {attempt + 1} of {attempts} failed ({error})', file=sys.stderr)
        time.sleep(15 * (attempt + 1))
    raise ValueError(f'The log of job {job_id} is not available')


def reuse_guard(group, manifest, repo=None, get=None, head=None):
    """Reused test evidence: the 610 reuse guard, pinned by the manifest, both scopes read from commits."""
    get = get or api
    repo = repo or Repo()
    head = head or repo.commit('HEAD')
    pin = manifest['tests'][group]['reuse']
    require(HEX40.fullmatch(pin['source']) and repo.is_ancestor(pin['source'], head),
            'The reused test source is not an ancestor of this checkout: ' + group)
    tested_raw = repo.show(pin['source'], pin['manifest'])
    current_raw = repo.show(head, manifest_path(manifest['build']))
    tested, current = json.loads(tested_raw), json.loads(current_raw)
    require(tested['product']['effectiveDigest'] == current['product']['effectiveDigest'] ==
            manifest['product']['effectiveDigest'], 'The effective product tree differs from the tested one: ' + group)
    require(tested['tests'][group]['commands'] == current['tests'][group]['commands'] ==
            manifest['tests'][group]['commands'], 'The tested commands differ: ' + group)
    reads_tested = recipe_read_digests(repo, pin['source'], current['tests'][group]['commands'])
    reads_now = recipe_read_digests(repo, head, current['tests'][group]['commands'])
    require(reads_tested == reads_now, 'A recipe file the tests read changed since the tested run: ' +
            repr(sorted(k for k in set(reads_tested) | set(reads_now) if reads_tested.get(k) != reads_now.get(k))))
    run = get(f"actions/runs/{pin['run']}/attempts/{pin['attempt']}")
    require(run['id'] == pin['run'] and run['head_sha'] == pin['source'] and run['head_branch'] == BRANCH and
            run['path'] == WORKFLOW and run['run_attempt'] == pin['attempt'] and run['event'] == 'push',
            'Wrong reused test run: ' + group)
    job = get('actions/jobs/' + str(pin['job']))
    require(job['id'] == pin['job'] and job['name'] == group and job['head_sha'] == pin['source'] and
            job['run_id'] == pin['run'] and job['run_attempt'] == pin['attempt'] and job['status'] == 'completed' and
            job['conclusion'] == 'success', 'The reused test job did not succeed: ' + group)
    require(REQUIRED_STEPS[group] <= {s['name'] for s in job['steps'] if s['conclusion'] == 'success'},
            'The reused test job omitted a required step: ' + group)
    artifact = get('actions/artifacts/' + str(pin['artifact']))
    expected_name = artifact_name(manifest['build'], pin['source'], pin['attempt'], 'tests-' + group)
    require(pin['artifactName'] == expected_name and artifact['id'] == pin['artifact'] and
            artifact['name'] == expected_name and artifact['digest'] == 'sha256:' + pin['sha256'] and
            artifact['size_in_bytes'] == pin['bytes'] and not artifact['expired'] and
            artifact['workflow_run']['id'] == pin['run'] and artifact['workflow_run']['head_sha'] == pin['source'],
            'Wrong reused test artifact binding: ' + group)
    execution_value = dict(source=pin['source'], tree=repo.tree_of(pin['source']), run=pin['run'],
                           attempt=pin['attempt'])
    return dict(result='authenticated', evidenceMode='reused-identical-effective-tree', kind=group,
                execution=execution_value, job=pin['job'], artifact=pin['artifact'], artifactName=expected_name,
                archiveSHA256=pin['sha256'], archiveBytes=pin['bytes'], recipeReads=reads_now,
                equivalence=dict(testedManifestSHA256=sha(tested_raw), currentManifestSHA256=sha(current_raw),
                                 effectiveDigest=manifest['product']['effectiveDigest'], commandsIdentical=True))


def reused_evidence(group, manifest):
    value = reuse_guard(group, manifest)
    directory = fetch_evidence(value['artifact'], value['archiveBytes'], value['archiveSHA256'], 'tests-' + group)
    receipt = json.loads((directory / 'validation.json').read_bytes())
    check_group_receipt(receipt, group, value['execution'], manifest, directory, value['recipeReads'])
    return dict(value, receipt=receipt, testsExecutedInThisRun=False)


def contract_evidence(current, manifest, jobs, get=None):
    """The delivery contract of this run's preflight, authenticated by its uploaded log digest."""
    get = get or api
    job = jobs['preflight']
    check_job(job, current, 'preflight')
    artifact_id = int(os.environ['CONTRACT_ARTIFACT_ID'])
    digest = os.environ['CONTRACT_ARTIFACT_DIGEST'].removeprefix('sha256:')
    require(HEX64.fullmatch(digest), 'Missing contract upload digest')
    name = artifact_name(manifest['build'], current['source'], current['attempt'], 'contract')
    artifact = get('actions/artifacts/' + str(artifact_id))
    require(artifact['id'] == artifact_id and artifact['name'] == name and artifact['digest'] == 'sha256:' + digest and
            not artifact['expired'] and artifact['workflow_run']['id'] == current['run'] and
            artifact['workflow_run']['head_sha'] == current['source'], 'Wrong delivery contract artifact')
    directory = fetch_evidence(artifact_id, artifact['size_in_bytes'], digest, 'contract')
    record = json.loads((directory / 'contract.json').read_bytes())
    require(record['result'] == 'passed' and record['exitCode'] == 0 and record['argv'] == list(CONTRACT_TEST) and
            record['execution'] == current and record['build'] == manifest['build'] and
            record['effectiveDigest'] == manifest['product']['effectiveDigest'] and
            sha((directory / 'contract.log').read_bytes()) == record['logSHA256'], 'The delivery contract record differs')
    return dict(result='authenticated', evidenceMode='fresh', command=' '.join(CONTRACT_TEST), rerunInThisRun=True,
                job=job['id'], artifact=artifact_id, archiveSHA256=digest, logSHA256=record['logSHA256'],
                execution=current)


def unexecuted_evidence(group, manifest, current, job):
    """Record an intentionally skipped suite without presenting it as passed or reused."""
    spec = manifest['tests'][group]
    require(spec['mode'] == 'not-run' and spec.get('reason') and spec.get('commands') == [],
            'Missing explicit unexecuted suite declaration: ' + group)
    require(job['name'] == group and job['head_sha'] == current['source'] and
            job['run_id'] == current['run'] and job['run_attempt'] == current['attempt'] and
            job['status'] == 'completed' and job['conclusion'] == 'skipped',
            'Unexecuted suite must match the skipped job of this delivery: ' + group)
    return dict(result='not-run', evidenceMode='not-run', kind=group, execution=current,
                job=job['id'], commands=[], reason=spec['reason'], fullRegressionSuiteExecuted=False)


def tests_summary(result, manifest):
    executed = [group for group in TEST_GROUPS if manifest['tests'][group]['mode'] == 'fresh'] + ['delivery-contract']
    run = {group: dict(mode=result[group]['evidenceMode'], run=result[group]['execution']['run'],
                       attempt=result[group]['execution']['attempt'], job=result[group]['job'],
                       source=result[group]['execution']['source']) for group in TEST_GROUPS}
    run['delivery-contract'] = dict(mode='fresh', run=result['deliveryContract']['execution']['run'],
                                    attempt=result['deliveryContract']['execution']['attempt'],
                                    job=result['deliveryContract']['job'])
    return executed, run


def reauthenticate_tests(tests, manifest, get=None):
    """The saved test evidence still names successful jobs and unexpired artifacts with the same digests."""
    get = get or api
    current = execution()
    jobs = run_jobs(current, get)
    for group in TEST_GROUPS:
        value = tests[group]
        if manifest['tests'][group]['mode'] == 'not-run':
            require(value == unexecuted_evidence(group, manifest, current, jobs[group]),
                    'Unexecuted suite evidence was altered: ' + group)
            continue
        if value['evidenceMode'] == 'fresh':
            check_job(jobs[group], current, group)
            require(jobs[group]['id'] == value['job'], 'Fresh test evidence names another job: ' + group)
        else:
            guard = reuse_guard(group, manifest, get=get)
            require(all(value[key] == guard[key] for key in ('execution', 'job', 'artifact', 'archiveSHA256')),
                    'Reused test evidence changed: ' + group)
        artifact = get('actions/artifacts/' + str(value['artifact']))
        require(artifact['digest'] == 'sha256:' + value['archiveSHA256'] and not artifact['expired'],
                'Test evidence artifact changed or expired: ' + group)
    contract = tests['deliveryContract']
    check_job(jobs['preflight'], current, 'preflight')
    require(jobs['preflight']['id'] == contract['job'] and
            int(os.environ['CONTRACT_ARTIFACT_ID']) == contract['artifact'] and
            os.environ['CONTRACT_ARTIFACT_DIGEST'].removeprefix('sha256:') == contract['archiveSHA256'],
            'The delivery contract evidence changed')
    return True


def await_tests(poll=True):
    """Application job, right before embedding the test identity: wait for and authenticate the tests."""
    manifest = ci_manifest()
    current = execution()
    deadline = time.monotonic() + 60 * int(manifest['tests'].get('awaitMinutes', 75))
    modes = {group: manifest['tests'][group]['mode'] for group in TEST_GROUPS}
    while True:
        jobs = run_jobs(current)
        pending = []
        for group, mode in modes.items():
            job = jobs.get(group)
            if job is None or job['status'] != 'completed':
                pending.append(group)
                continue
            if mode == 'fresh':
                require(job['conclusion'] == 'success', f"The {group} test job ended with {job['conclusion']}")
            else:
                require(job['conclusion'] == 'skipped', f'The {group} suite declared {mode} needs a skipped job')
        if not pending:
            break
        require(poll and time.monotonic() < deadline, 'Timed out waiting for the test jobs: ' + ', '.join(pending))
        print('Waiting for test jobs: ' + ', '.join(pending), flush=True)
        time.sleep(30)
    result = {group: fresh_evidence(group, jobs[group], current, manifest) if mode == 'fresh' else
              reused_evidence(group, manifest) if mode == 'reuse' else
              unexecuted_evidence(group, manifest, current, jobs[group]) for group, mode in modes.items()}
    result['deliveryContract'] = contract_evidence(current, manifest, jobs)
    executed, run = tests_summary(result, manifest)
    return save('standard-tests.json', dict(result, testsExecutedInThisRun=executed, testsRun=run))


# --- Source contract (every CI job) --------------------------------------------------------------------

def recipient_check(manifest, environment=None):
    environment = os.environ if environment is None else environment
    value = environment.get('DELIVERY_RECIPIENT', '')
    require(value, 'DELIVERY_RECIPIENT must be set: delivery_cipher.py would silently encrypt to the 422 key')
    require(value == manifest['recipient']['path'], 'DELIVERY_RECIPIENT is not the manifest recipient: ' + value)
    raw = (ROOT / value).read_bytes()
    require(sha(raw) == manifest['recipient']['sha256'] and raw.startswith(b'-----BEGIN PUBLIC KEY-----'),
            'The delivery recipient public key differs from the manifest')
    return dict(path=value, sha256=sha(raw))


def retained_inputs(manifest, listing, read):
    """Inputs of every retained/pinned-source component, read from one tree."""
    import retained_components as retained
    result = {}
    for kind, spec in manifest['components'].items():
        if spec['mode'] in ('retain', 'retain-archive', 'pinned-source') and spec.get('inputs'):
            for path in retained.input_paths(kind, spec, listing):
                result[path] = read(path)
    return result


RETAINED_RULE_MODES = ('retain', 'retain-archive', 'pinned-source')
CHANGED_INPUT_KEYS = {'path', 'baseBlob', 'newBlob', 'commit'}


def git_blob_id(data):
    """The git object id of file bytes."""
    return hashlib.sha1(b'blob %d\0' % len(data) + data).hexdigest()


def declared_input_changes(manifest):
    """[(component, entry)] of every components.<kind>.changedInputs entry."""
    return [(kind, entry) for kind, spec in manifest['components'].items()
            for entry in spec.get('changedInputs') or ()]


def retained_inputs_unchanged(manifest, repo, listing, read):
    """Retained components' inputs in the effective tree equal the base tree (no rebuild was needed).

    A component may declare `changedInputs` [{path, baseBlob, newBlob, commit}]: a reviewed first-parent commit
    changed that input, and exactly those bytes are accepted. Every other byte change stays refused."""
    import retained_components as retained
    base_git, _ = base_git_source(repo, manifest['base'])
    base = repo.entries(base_git)
    base_reader = EffectiveReader(repo, base)
    current = retained_inputs(manifest, listing, read)
    before = retained_inputs(manifest, base_reader.listing, base_reader.read)
    declared = {entry['path'] for _, entry in declared_input_changes(manifest)}
    changed = sorted(path for path in set(current) | set(before)
                     if is_product(path) and current.get(path) != before.get(path) and path not in declared)
    require(not changed, 'A retained component input changed since the base: ' + repr(changed[:20]))
    if declared:
        reviewed = {item['commit'] for item in manifest['product']['reviewedCommits']}
        first_parent = set(repo.first_parent_commits(base_git, repo.commit('HEAD')))
    for kind, entry in declared_input_changes(manifest):
        path, commit = entry['path'], entry['commit']
        label = f'Declared changed input {path} of {kind}: '
        spec = manifest['components'][kind]
        require(spec['mode'] in RETAINED_RULE_MODES and spec.get('inputs') and
                path in retained.input_paths(kind, spec, listing), label + 'not an input of that component')
        old, new = before.get(path), current.get(path)
        require(old != new, label + 'its bytes did not change since the base')
        require(old is not None and git_blob_id(old) == entry['baseBlob'],
                label + 'the base bytes are not baseBlob ' + entry['baseBlob'])
        require(new is not None and git_blob_id(new) == entry['newBlob'],
                label + 'the current bytes are not newBlob ' + entry['newBlob'])
        require(commit in reviewed, label + f'commit {commit} is not in product.reviewedCommits')
        require(commit in first_parent, label + f'commit {commit} is not on the first-parent line since the base')
        held = repo.entries(commit).get(path)
        require(held is not None and held[1] == entry['newBlob'],
                label + f'commit {commit} does not hold newBlob at that path')
    # An input change a delivered base already declared stays declared for the checks that compare with the Core's
    # compile-time inputs (retained608): the path is unchanged since the base (the rule above), it holds newBlob, and
    # the base delivery's own manifest lists the same entry, declared by that build or inherited by it.
    inherited = [(kind, entry) for kind, spec in manifest['components'].items()
                 for entry in spec.get('inheritedChangedInputs') or ()]
    base_manifest = base_manifest_at(repo, manifest['base']) if inherited else None
    for kind, entry in inherited:
        path = entry['path']
        label = f'Inherited changed input {path} of {kind}: '
        spec = manifest['components'][kind]
        require(spec['mode'] in RETAINED_RULE_MODES and spec.get('inputs') and
                path in retained.input_paths(kind, spec, listing), label + 'not an input of that component')
        new = current.get(path)
        require(new is not None and git_blob_id(new) == entry['newBlob'],
                label + 'the current bytes are not newBlob ' + entry['newBlob'])
        require(base_manifest is not None, label + 'the base delivery has no standard manifest')
        base_spec = base_manifest['components'].get(kind, {})
        core = {name: entry[name] for name in CHANGED_INPUT_KEYS}
        declared_there = entry['build'] == base_manifest['build'] and core in (base_spec.get('changedInputs') or [])
        inherited_there = entry in (base_spec.get('inheritedChangedInputs') or [])
        require(declared_there or inherited_there,
                label + f'the base delivery {base_manifest["build"]} does not declare this entry')
    return len(current)


def worktree_listing(prefix):
    folder = ROOT / prefix
    if not folder.is_dir():
        return []
    return sorted(str(p.relative_to(ROOT)) for p in folder.rglob('*') if p.is_file() and '__pycache__' not in p.parts)


def pins_check(manifest):
    import rpcs3_core_component as rpcs3
    melonx = melonx_component(manifest)
    components = manifest['components']
    rpcs3_pin = rpcs3.load_pin(ROOT / components['rpcs3']['pin'])
    rpcs3.pinned(rpcs3_pin)
    require(sha_file(ROOT / components['rpcs3']['pin']) == components['rpcs3']['pinSha256'],
            'The RPCS3 Core pin changed after the freeze')
    melonx_pin = melonx.pin()
    require(components['melonx']['pin'] == melonx.PIN and
            sha_file(ROOT / components['melonx']['pin']) == components['melonx']['pinSha256'],
            'The MeloNX Core pin changed after the freeze')
    return dict(rpcs3=rpcs3_pin['producer']['core']['source'], melonx=melonx_pin['source'])


def source_contract():
    manifest = ci_manifest()
    repo = Repo()
    require(os.environ.get('GITHUB_REF_NAME', BRANCH) == BRANCH, 'Wrong delivery branch')
    head = repo.commit('HEAD')
    require(head == os.environ.get('GITHUB_SHA', head), 'Checkout differs from the triggering source')
    require(repo.text('write-tree').strip() == repo.tree_of('HEAD'), 'The index changed after checkout')
    base = manifest['base']
    base_git, _ = base_git_source(repo, base, head)
    require(repo.is_ancestor(base_git, head) and
            repo.on_first_parent_line(repo.commit(base_git), head),
            'The base delivery source is not on the first-parent line of this run')
    require(repo.run('cat-file', '-e', f'{head}:{RETIRED_BRANDING_PREVIEW}', check=False).returncode != 0,
            'Retired branding image must not be reintroduced')
    require(manifest['product']['recipeDefinitionSHA256'] == recipe_definition_sha(),
            'The recipe path definition changed after the freeze')
    effective = verify_materialized(repo, manifest, head)
    images = verify_base(manifest)
    for path, digest in manifest['product']['embeddedRecipeInputs'].items():
        require(read_worktree(path) is not None and sha(read_worktree(path)) == digest,
                'An embedded recipe-pattern input changed after the freeze: ' + path)
    pins = pins_check(manifest)
    inputs = retained_inputs_unchanged(manifest, repo, worktree_listing, read_worktree)
    recipient = recipient_check(manifest)
    require(json.loads((ROOT / 'build-utils/armsx2/source.json').read_bytes())['abi_version'] in (9, 10, 11),
            'The ARMSX2 Core needs the launch-policy ABI9, ABI10 or ABI11')
    from helper_initialization import verify as verify_helper
    from collect_build_source_evidence import repository_inputs
    verify_helper()
    repository_inputs(ROOT)
    product = manifest['product']
    executed = [g for g in TEST_GROUPS if manifest['tests'][g]['mode'] == 'fresh'] + ['delivery-contract']
    return dict(result='passed', build=manifest['build'], source=head, tree=repo.tree_of('HEAD'),
                manifest=dict(path=manifest_path(manifest['build']), sha256=manifest_sha(manifest['build'])),
                base=dict(build=base['build'], source=base['source'], ipaSHA256=base['ipa']['sha256'],
                          images=len(images)),
                effective=effective, reviewedCommits=[c['commit'] for c in product['reviewedCommits']],
                sourceOnly=[dict(commit=c['commit'], targetBuild=c['targetBuild']) for c in product['sourceOnly']],
                componentPins=pins, retainedInputs=inputs, recipient=recipient,
                replacedComponents=sorted(k for k, v in manifest['components'].items() if v['mode'] == 'replace'),
                retainedComponents=sorted(k for k, v in manifest['components'].items() if v['mode'] != 'replace'),
                rebuiltForDelivery=['Flutter application and host plugins'],
                testsRun={g: manifest['tests'][g]['mode'] for g in TEST_GROUPS} | {'delivery-contract': 'fresh'},
                testsExecutedInThisRun=executed, physicalDeviceTested=False)


def verify_source():
    from delivery_contract_memo import reuse
    return reuse('standard-source', source_contract)


# --- CI operations ---------------------------------------------------------------------------------------

# --- Official repository and forks (16 November 2026, maintainer decision) -----------------------------------
# Test IPAs are built only by the official repository. In any other repository (a fork that enabled Actions),
# a run of this recipe may only rebuild a published release exactly: the commit its release tag points to
# requests the same build, the frozen manifest is the release's own except its recipient, and the only other
# change is the fork's recipient key. Everything else stops in materialize, the first step of every job,
# before any file is restored or compiled. The rest of the recipe still authenticates its own run through the
# official repository's API (REPOSITORY), so even an allowed rebuild needs those calls adapted to finish in a
# fork; the gate accepts the exact rebuild of a release tagged on its trigger commit while the official API
# answers, and refuses otherwise (fail closed). This is the project's default, not a licence
# term: the GPL rights are unchanged and anyone may edit this code (BRANDING.md). In the official repository
# nothing changes: the check is a pure comparison of the run's environment, without git, network or exception.
OFFICIAL_REPOSITORY_ID = '1329032710'
OFFICIAL_RELEASES = 'https://github.com/' + REPOSITORY + '/releases/latest'  # GitHub's page of the latest release
FORK_REFUSAL = ('RewindBox test IPAs are built only by the official repository ' + REPOSITORY + '. Outside it, '
                'this recipe stops unless the run is the exact rebuild of a published release (the commit its '
                'release tag points to, with only the recipient key changed). Latest official build: ' + OFFICIAL_RELEASES)


def run_repository(environ=None):
    """'local' outside GitHub Actions, 'official' in a run of the official repository, 'fork' in any other
    repository. GitHub sets GITHUB_REPOSITORY(_ID) itself; a workflow cannot overwrite them. A pull request run
    carries the official name even when it comes from a fork, and deliveries never run on pull requests, so it
    counts as a fork's run. Never raises."""
    environ = os.environ if environ is None else environ
    if environ.get('GITHUB_ACTIONS') != 'true':
        return 'local'
    if str(environ.get('GITHUB_EVENT_NAME') or '').startswith('pull_request'):
        return 'fork'
    if environ.get('GITHUB_REPOSITORY_ID') == OFFICIAL_REPOSITORY_ID or \
            str(environ.get('GITHUB_REPOSITORY') or '').casefold() == REPOSITORY.casefold():
        return 'official'
    return 'fork'


def official_pages(get, endpoint, pages=10):
    """Every item of a paginated list endpoint of the official repository (at most `pages` pages of 100)."""
    items = []
    for page in range(1, pages + 1):
        batch = get(f'{endpoint}?per_page=100&page={page}')
        require(isinstance(batch, list), 'Unexpected answer for ' + endpoint)
        items.extend(batch)
        if len(batch) < 100:
            return items
    raise ValueError('More than %d entries in %s' % (pages * 100, endpoint))


def published_release_commits(get=None):
    """[(tag, commit)] of the published releases (not draft, not pre-release) of the official repository, from
    its own REST answers (a fork cannot write them). /tags resolves annotated tags to their commit."""
    get = api if get is None else get
    releases = official_pages(get, 'releases')
    tags = {}
    for item in official_pages(get, 'tags'):
        commit = (item.get('commit') or {}).get('sha') if isinstance(item, dict) else None
        if isinstance(item, dict) and isinstance(item.get('name'), str) and isinstance(commit, str) and \
                HEX40.fullmatch(commit):
            tags[item['name']] = commit
    result = []
    for release in releases:
        if not isinstance(release, dict) or release.get('draft') is not False or release.get('prerelease') is not False:
            continue
        name = release.get('tag_name')
        if isinstance(name, str) and name in tags:
            result.append((name, tags[name]))
    return result


def release_rebuild(requested, head, repo, releases):
    """The published release that `head` rebuilds exactly, or None.

    `head` must descend along its first-parent line, without merges, from the commit a release tag points to;
    that commit's subject requests the same build; the frozen manifest is identical except its recipient; the
    only other path changed is the recipient key, a regular file matching the recipient pattern."""
    for tag, commit in releases:
        if repo.run('cat-file', '-e', commit + '^{commit}', check=False).returncode != 0:
            continue
        try:
            if subject_build(repo.subject(commit)) != requested:
                continue
        except ValueError:
            continue
        if not repo.on_first_parent_line(commit, head) or repo.merges(commit, head):
            continue
        try:
            released = load_manifest(requested, ref=commit, repo=repo)
            current = load_manifest(requested, ref=head, repo=repo)
        except (ValueError, subprocess.CalledProcessError):
            continue
        recipient = (current.get('recipient') or {}).get('path')
        if released.get('status') != 'frozen' or not isinstance(recipient, str):
            continue
        without = lambda value: canonical({key: item for key, item in value.items() if key != 'recipient'})
        if without(current) != without(released):
            continue
        changed = {path for path in repo.text('diff', '--name-only', '-z', '--no-renames', commit, head).split('\0')
                   if path}
        if not changed <= {manifest_path(requested), recipient}:
            continue
        if recipient in changed:
            if not any(fnmatch.fnmatchcase(recipient, pattern) and recipient.count('/') == pattern.count('/')
                       for pattern in RECIPE_GLOBS):
                continue
            listing = repo.text('ls-tree', head, '--', recipient).split()
            if not listing or listing[0] != '100644':
                continue
        return dict(release=tag, releaseCommit=commit, build=requested)
    return None


def fork_gate(requested, head, repo, environ=None, get=None):
    """In a fork, stop the run unless it rebuilds a published release; elsewhere return at once."""
    kind = run_repository(environ)
    if kind != 'fork' or requested is None:
        return dict(repository=kind)
    try:
        releases = published_release_commits(get)
    except Exception as error:  # the run fails closed when the official releases cannot be read
        raise ValueError(FORK_REFUSAL + ' (the published releases could not be read: %s)' % error) from error
    rebuild = release_rebuild(requested, head, repo, releases)
    require(rebuild is not None, FORK_REFUSAL)
    return dict(repository=kind, **rebuild)


def materialize():
    """First step after checkout in every job: restore and verify the frozen effective tree."""
    repo = Repo()
    head = repo.commit('HEAD')
    require(head == os.environ.get('GITHUB_SHA', head), 'Checkout differs from the triggering source')
    subject = repo.subject(head)
    requested = subject_build(subject)
    gate = fork_gate(requested, head, repo)
    if gate['repository'] == 'fork' and requested is not None:
        save('standard-fork-gate.json', gate)
        print('Fork run allowed: it rebuilds published release %s (build %d).' % (gate['release'], requested))
    if os.environ.get('BUILD_NUMBER'):
        require(requested == ci_build(), 'The commit subject does not request build ' + os.environ['BUILD_NUMBER'])
    if requested is None:
        write_outputs(build='')
        print('No delivery requested: the commit subject has no [ipa-delivery:NNN] tag; later jobs are skipped.')
        return dict(result='no-delivery-requested', subject=subject)
    manifest = load_manifest(requested)
    require(manifest['status'] == 'frozen' and not manifest_errors(manifest),
            'The requested build has no frozen manifest: ' + '; '.join(manifest_errors(manifest)))
    value = materialize_tree(repo, manifest, head)
    write_outputs(build=str(requested), recipient=manifest['recipient']['path'],
                  **{'artifact-prefix': artifact_prefix(requested, head),
                     'flutter-mode': manifest['tests']['flutter']['mode'],
                     'native-mode': manifest['tests']['native']['mode']})
    return save('standard-materialized.json', dict(value, build=requested, source=head))


def baseline():
    contract = save('standard-host-contract.json', verify_source())
    manifest = ci_manifest()
    base = authenticate_base(manifest)
    write_environment(DOLPHIN_SHA=manifest['components']['dolphin']['upstreamRevision'])
    return save('standard-baseline.json', dict(result='authenticated-run-and-effective-source', application=contract,
        delivered=base, previousPrivateIPADownloadedByThisRun=False,
        previousIPAMetadataOrigin='Verified delivery receipt committed by the integrator; the private IPA is not a runtime donor.',
        historicalTestsReexecuted=False))


def donor():
    manifest = ci_manifest()
    spec = manifest['components']['donor']
    folder = ROOT / 'build/native-baseline'
    folder.mkdir(parents=True, exist_ok=True)
    target = folder / spec['asset']
    subprocess.run(['curl', '--fail', '--location', '--retry', '3', spec['url'], '--output', str(target)], check=True,
                   timeout=900)
    require(target.stat().st_size == spec['bytes'] and sha_file(target) == spec['sha256'],
            'The pinned donor release asset differs')
    subprocess.run([sys.executable, spec['preparer'], str(target), '--build-number', str(manifest['build'])], cwd=ROOT,
                   check=True, timeout=1800)
    return save('standard-donor.json', dict(result='authenticated-and-extracted', release=spec['release'],
                                            asset=spec['asset'], bytes=spec['bytes'], sha256=spec['sha256']))


def rpcs3_pin(manifest=None):
    import rpcs3_core_component as rpcs3
    manifest = manifest or ci_manifest()
    pin = rpcs3.load_pin(ROOT / manifest['components']['rpcs3']['pin'])
    require(sha_file(ROOT / manifest['components']['rpcs3']['pin']) == manifest['components']['rpcs3']['pinSha256'],
            'The RPCS3 Core pin changed after the freeze')
    return rpcs3.pinned(pin)


def rpcs3_operation(operation, path=None):
    import rpcs3_core_component as rpcs3
    pin = rpcs3_pin()
    if operation == 'download-rpcs3':
        return save('standard-rpcs3-download.json', rpcs3.download_core(pin))
    if operation == 'install-rpcs3':
        return save('standard-rpcs3-install.json', rpcs3.install(pin))
    if operation == 'rpcs3-exports':
        return save('standard-rpcs3-exports.json', rpcs3.check_exports(pin, path))
    if operation == 'embed-rpcs3-source':
        return save('standard-rpcs3-source.json', rpcs3.embed_compiled_source(pin, path))
    raise ValueError(operation)


def component_runs():
    import rpcs3_core_component as rpcs3
    manifest = ci_manifest()
    melonx = melonx_component(manifest)
    runs = dict(rpcs3=rpcs3.core_run(rpcs3_pin()), melonx=melonx.producer('core'))
    for key in engine_components(manifest):
        runs[key] = engine_authenticate(key, manifest)
    return save('standard-component-runs.json', runs)


def melonx_deferred_workflow_inputs_match(manifest, melonx, original_inputs_match, repo=None, root=None, recorded=None):
    """Wrap MeloNX inputs_match so deferred sourceOnly edits to the recipe workflow file pass when authenticated."""
    import melonx_reads_core_component as melonx_reads
    repo = repo or Repo()
    root = Path(root or ROOT)
    workflow = getattr(melonx, 'WORKFLOW', None)
    deferred = {entry['commit'] for entry in manifest.get('product', {}).get('sourceOnly', [])}

    def checked_inputs_match(inputs, source):
        require(bool(inputs), 'Empty producer input inventory')
        others = {path: digest for path, digest in inputs.items() if path != workflow}
        if others:
            original_inputs_match(others, source)
        if workflow and workflow in inputs:
            expected = inputs[workflow]
            require(sha(melonx_reads.original_bytes(source, workflow)) == expected,
                    'Producer input changed: ' + workflow)
            current_bytes = (root / workflow).read_bytes()
            current = sha(current_bytes)
            if current != expected:
                require(is_recipe(workflow), 'Producer input changed: ' + workflow)
                source_git, _ = resolve_git_commit(repo, source)
                require(current_bytes == repo.show('HEAD', workflow),
                        'Producer input changed: ' + workflow)
                touching = repo.text('rev-list', f'{source_git}..HEAD', '--', workflow).split()
                require(bool(touching) and set(touching) <= deferred,
                        'Producer input changed: ' + workflow)
                if recorded is not None:
                    recorded[workflow] = dict(producerSHA256=expected, headSHA256=current, commits=touching)

    return checked_inputs_match


def melonx_evidence_receipt(manifest, melonx=None):
    import melonx_reads_core_component as melonx_reads
    melonx = melonx or melonx_component(manifest)
    orig_melonx = melonx.inputs_match
    orig_reads = melonx_reads.inputs_match
    recorded = {}
    wrapped = melonx_deferred_workflow_inputs_match(manifest, melonx, orig_melonx, recorded=recorded)
    melonx.inputs_match = wrapped
    melonx_reads.inputs_match = wrapped
    try:
        result = melonx.engine_evidence()
    finally:
        melonx.inputs_match = orig_melonx
        melonx_reads.inputs_match = orig_reads
    if recorded:
        result = dict(result, deferredWorkflowChanges=recorded)
    return result


def melonx_operation(operation):
    manifest = ci_manifest()
    melonx = melonx_component(manifest)
    if operation == 'download-melonx':
        return save('standard-melonx-download.json', melonx.download('core'))
    return save('standard-melonx-evidence.json', melonx_evidence_receipt(manifest, melonx))


def native_producer(kind, spec):
    if kind == 'dolphin' and spec.get('origin', {}).get('workflow') == '.github/workflows/achievement-translation-dolphin.yml':
        import dolphin_core_component
        return dolphin_core_component
    if kind == 'armsx2' and spec.get('origin', {}).get('workflow') == '.github/workflows/armsx2-core.yml':
        import armsx2_core_component
        return armsx2_core_component
    return None


def native_origin(kind, spec):
    import retained_components as retained
    producer = native_producer(kind, spec)
    return producer.authenticate(spec) if producer else retained.native_origin(kind, spec)


def native_operation(kind, install=True):
    import retained_components as retained
    manifest = ci_manifest()
    suffix = '' if install else '-authenticated'
    spec = manifest['components'][kind]
    producer = native_producer(kind, spec)
    result = producer.install(spec, install) if producer else retained.install_native(kind, spec, install)
    return save(f'standard-{kind}{suffix}.json', result)


def archive_operation(kind):
    import retained_components as retained
    manifest = ci_manifest()
    return save(f'standard-retained-{kind}.json', retained.download_archive(kind, manifest['components'][kind]))


def libretro():
    import retained_components as retained
    import libretro_source_collections as source_collections
    manifest = ci_manifest()
    spec = manifest['components']['libretro']
    result = retained.verify_libretro(spec)
    from verify_ipa import macho  # importable once verify_libretro has set its path
    result.update(source_collections.verify(spec, macho))
    return save('standard-libretro.json', result)


def prepare_components():
    """Prepare and authenticate donor, retained cores, RPCS3, libretro, MeloNX and pinned engines."""
    import armsx2_core_component  # noqa: F401
    import delivery_benchmark  # noqa: F401
    import dolphin_core_component  # noqa: F401
    import libretro_source_collections  # noqa: F401
    import melonx_reads_core_component  # noqa: F401
    import retained_components  # noqa: F401
    import rpcs3_core_component  # noqa: F401

    OUT.mkdir(parents=True, exist_ok=True)
    libretro_dest = ROOT / 'dist/libretro'
    if libretro_dest.exists():
        shutil.rmtree(libretro_dest)

    def do_rpcs3_download():
        return rpcs3_operation('download-rpcs3')

    def do_libretro_download():
        return archive_operation('libretro')

    def do_melonx():
        component_runs()
        melonx_operation('download-melonx')
        melonx_operation('melonx-evidence')
        archive_operation('melonx-dependencies')
        subprocess.run([sys.executable, 'build-utils/melonx/package_runtime.py'], cwd=ROOT, check=True, timeout=900)
        pin = json.loads((ROOT / 'build-utils/melonx/source.json').read_text())
        path = ROOT / '.native-sources/MeloNX'
        subprocess.run(['git', 'init', str(path)], cwd=ROOT, check=True, timeout=120)
        urls = [pin['repository'], 'https://github.com/AzureDominus/melonx.git']
        for url in urls:
            try:
                subprocess.run(['git', '-C', str(path), '-c', 'http.lowSpeedLimit=1000',
                                '-c', 'http.lowSpeedTime=30', 'fetch', '--depth', '1', url, pin['revision']],
                               check=True, timeout=120)
                break
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                if url == urls[-1]:
                    raise
                print('Primary source transfer failed; retrying identical commit via verified mirror', flush=True)
        subprocess.run(['git', '-C', str(path), 'checkout', '--detach', 'FETCH_HEAD'], check=True, timeout=120)
        require(subprocess.check_output(['git', '-C', str(path), 'rev-parse', 'HEAD'], text=True).strip() == pin['revision'],
                'MeloNX upstream revision mismatch')
        require(subprocess.check_output(['git', '-C', str(path), 'rev-parse', 'HEAD^{tree}'], text=True).strip() ==
                '82a29e6f593f6244869481e9a489b8d5154175fe', 'MeloNX upstream tree mismatch')
        ctrl = ROOT / '.native-sources/Melo-Controller'
        subprocess.run(['git', 'init', str(ctrl)], cwd=ROOT, check=True, timeout=120)
        subprocess.run(['git', '-C', str(ctrl), 'remote', 'add', 'origin',
                        'https://github.com/stossy11/Melo-Controller.git'], check=True, timeout=120)
        subprocess.run(['git', '-C', str(ctrl), 'fetch', '--depth', '1', 'origin',
                        'c049ce88a5635bddcd88e1965c42aa8fc92fe961'], check=True, timeout=120)
        subprocess.run(['git', '-C', str(ctrl), 'checkout', '--detach', 'FETCH_HEAD'], check=True, timeout=120)
        subprocess.run([sys.executable, 'build-utils/melonx/vendor_controller.py',
                        '.native-sources/Melo-Controller', '.native-sources/MeloNX'],
                       cwd=ROOT, check=True, timeout=300)
        subprocess.run([sys.executable, 'build-utils/melonx/package_standalone_moltenvk.py',
                        '--source', '.native-sources/MeloNX'], cwd=ROOT, check=True, timeout=600)
        return dict(result='prepared')

    def do_rpcs3_install():
        source = ROOT / 'dist/rpcs3-native/libRPCS3Core.dylib'
        identity = ROOT / 'dist/rpcs3-native/identity.json'
        core = ROOT / 'packages/rpcs3_internal_bridge/ios/Frameworks/libRPCS3Core.dylib'
        require(source.is_file() and source.stat().st_size > 0, 'Missing downloaded RPCS3 Core')
        require(identity.is_file() and identity.stat().st_size > 0, 'Missing RPCS3 identity')
        rpcs3_operation('install-rpcs3')
        require(core.is_file() and core.stat().st_size > 0, 'Missing installed RPCS3 Core')
        archs = subprocess.check_output(['lipo', '-archs', str(core)], text=True).strip()
        require(archs == 'arm64', 'Unexpected RPCS3 Core archs: ' + archs)
        exports = subprocess.check_output(['nm', '-gU', str(core)])
        exports_path = ROOT / 'build/rpcs3-core-exports.txt'
        exports_path.parent.mkdir(parents=True, exist_ok=True)
        exports_path.write_bytes(exports)
        rpcs3_operation('rpcs3-exports', exports_path)

    # All operations touching build/fast-native/identity.json run sequentially inside one worker,
    # overlapped with the slower network/git/engine jobs so identity updates never race.
    with ThreadPoolExecutor(max_workers=6) as pool:
        melonx_fut = pool.submit(do_melonx)
        engines_fut = pool.submit(prepare_engines)
        rpcs3_dl_fut = pool.submit(do_rpcs3_download)
        libretro_dl_fut = pool.submit(do_libretro_download)

        def do_fast_native_chain():
            donor()
            stik_report = ROOT / 'build/dolphin-ci/stikjit-release.json'
            fast_path = ROOT / 'build/fast-native/identity.json'
            if stik_report.is_file() and fast_path.is_file():
                rep = json.loads(stik_report.read_text())
                fast = json.loads(fast_path.read_text())
                fast.update({
                    'stikjitBinarySha256': rep['binarySha256'],
                    'stikjitVersion': rep['release'],
                    'stikjitSourceRevision': rep['sourceRevision'],
                    'universalJsSha256': rep['universalJsSha256'],
                    'legacyJsSha256': rep['legacyJsSha256'],
                })
                fast_path.write_text(json.dumps(fast, indent=2) + '\n')
            native_operation('dolphin')
            native_operation('armsx2')
            rpcs3_dl_fut.result()
            do_rpcs3_install()
            libretro_dl_fut.result()
            libretro()

        chain_fut = pool.submit(do_fast_native_chain)
        chain_fut.result()
        melonx_fut.result()
        engines_result = engines_fut.result()

    return save('standard-components-prepared.json', dict(
        result='prepared',
        engines=engines_result.get('engines', []),
        s2armPrepareInstalled=engines_result.get('s2armPrepareInstalled', False),
    ))


def neoswap_host():
    pin = rpcs3_pin()
    store = pin['hostStore']
    source = (ROOT / store['path']).read_bytes()
    copied_path = Path('packages/neo_swap/ios/Classes/Storage/Store.cpp')
    copied = (ROOT / copied_path).read_bytes()
    require(source == copied, 'CocoaPods NeoSwap Store.cpp differs from the reviewed source')
    require(sha(copied) == store['sha256'], 'The reviewed NeoSwap host source was not copied')
    require('Store.cpp in Sources' in (ROOT / 'ios/Pods/Pods.xcodeproj/project.pbxproj').read_text(),
            'NeoSwap Store.cpp is absent from CocoaPods sources')
    return save('neoswap-host-source.json', dict(result='passed', source=store['path'], compiledSource=str(copied_path),
        sha256=store['sha256'], bytes=len(copied), cocoaPodsSourcesEntryPresent=True, nativeSuitesReplayed=False))


def package():
    """Package the unsigned application in store-only mode (-0) before seal() compresses the final IPA."""
    from verify_ipa import macho, validate as dolphin_validate
    products = ROOT / 'build/ios/DolphinDerivedData/Build/Products/Release-iphoneos'
    apps = list(products.glob('*.app'))
    require(len(apps) == 1, 'Xcode did not produce exactly one application')
    stage = ROOT / 'build/ios/dolphin-unsigned'
    if stage.exists():
        shutil.rmtree(stage)
    app = stage / 'Payload/NeoStation.app'
    if sys.platform == 'darwin':
        app.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(['cp', '-cR', str(apps[0]), str(app)], check=True)
    else:
        shutil.copytree(apps[0], app, symlinks=True)
    shared = app / 'Frameworks/StikJIT.framework'
    require(shared.is_dir(), 'Shared StikJIT host framework was not embedded by CocoaPods')
    duplicates = []
    for other in app.rglob('StikJIT.framework'):
        if other == shared:
            continue
        require(other.parent.name == 'Frameworks' and other.parent.parent.name == 'DolphinJITHelper.appex',
                'Unexpected additional StikJIT owner')
        require(sha_file(other / 'StikJIT') == sha_file(shared / 'StikJIT'),
                'Different StikJIT copies: refusing to discard one')
        helper = other.parent.parent
        executable = helper / plistlib.loads((helper / 'Info.plist').read_bytes())['CFBundleExecutable']
        image = macho(executable.read_bytes())
        require('@executable_path/../../Frameworks' in image['rpaths'], 'Helper cannot resolve the shared StikJIT')
        duplicates.append(str(other.relative_to(app)))
        shutil.rmtree(other)
    dist = ROOT / 'dist'
    dist.mkdir(exist_ok=True)
    ipa = dist / (os.environ['IPA_NAME'] + '.ipa')
    ipa.unlink(missing_ok=True)
    subprocess.run(['/usr/bin/zip', '-0qry', str(ipa), 'Payload'], cwd=stage, check=True)
    subprocess.run(['unzip', '-tq', str(ipa)], check=True)
    report = dolphin_validate(ipa)
    logs = ROOT / 'build/dolphin-ci'
    report.update({
        'branch': os.environ.get('GITHUB_REF_NAME', ''),
        'commit': os.environ['GITHUB_SHA'],
        'buildNumber': os.environ['BUILD_NUMBER'],
        'runId': os.environ['GITHUB_RUN_ID'],
        'dolphinRevision': os.environ['DOLPHIN_SHA'],
        'removedIdenticalHelperFrameworkCopies': duplicates,
        'xcodeprojIdempotence': json.loads((logs / 'xcodeproj-idempotence.json').read_text()),
        'stikjitRelease': json.loads((logs / 'stikjit-release.json').read_text()),
    })
    (dist / 'dolphin-build-report.json').write_text(json.dumps(report, indent=2) + '\n')
    (dist / (ipa.name + '.sha256')).write_text(report['sha256'] + '  ' + ipa.name + '\n')
    shutil.copy2(ROOT / 'ios/Runner/Runner.entitlements', logs / 'NeoStation-signing.entitlements')
    return {k: report[k] for k in ('ipa', 'bytes', 'sha256', 'signatureState', 'structuralValidation')}


def diff_check():
    """`git diff --check` of the working tree against the effective tree (not against HEAD)."""
    manifest = ci_manifest()
    repo = Repo()
    index, environment = effective_index(repo, manifest)
    try:
        result = repo.run('diff', '--check', env=environment, check=False)
    finally:
        Path(index).unlink(missing_ok=True)
    require(result.returncode == 0, 'Whitespace errors in build changes:\n' + result.stdout.decode(errors='replace')[-4000:])
    return dict(result='passed')


# --- Images ----------------------------------------------------------------------------------------------

def expand_image_patterns(patterns, names):
    result = []
    for pattern in patterns:
        hits = sorted(n for n in names if fnmatch.fnmatchcase(n, pattern) and n.count('/') == pattern.count('/'))
        require(hits, 'An image pattern matches no base image: ' + pattern)
        result += [hit for hit in hits if hit not in result]
    return result


COMMENT_ONLY_C_SUFFIXES = frozenset({'.h', '.hh', '.hpp', '.c', '.cc', '.cpp', '.m', '.mm'})


def _is_comment_only_c_diff(path, old_bytes, new_bytes):
    """True when a C/C++/ObjC file changed only single-line // comment lines at unchanged line numbers."""
    if PurePosixPath(path).suffix not in COMMENT_ONLY_C_SUFFIXES or old_bytes is None or new_bytes is None:
        return False
    try:
        old_lines = old_bytes.decode('utf-8').splitlines()
        new_lines = new_bytes.decode('utf-8').splitlines()
    except UnicodeDecodeError:
        return False
    if len(old_lines) != len(new_lines) or old_lines == new_lines:
        return False
    tainted = False
    for index, (old_line, new_line) in enumerate(zip(old_lines, new_lines)):
        if old_line != new_line:
            if tainted:
                return False
            if index > 0 and old_lines[index - 1].rstrip().endswith('\\'):
                return False
            if not (old_line.lstrip().startswith('//') and new_line.lstrip().startswith('//')):
                return False
            if old_line.rstrip().endswith('\\') or new_line.rstrip().endswith('\\'):
                return False
        elif '/*' in old_line or '*/' in old_line or 'R"' in old_line:
            tainted = True
    return True


def images_for_paths(paths, base_images, base_reader=None, effective_reader=None):
    """Images whose sources a product path feeds (Dart -> App, package ios -> its framework)."""
    images, unmapped = set(), []
    for path in paths:
        parts = path.split('/')
        if parts[0] == 'lib' or path in ('pubspec.yaml', 'pubspec.lock'):
            images.add(APP)
        elif parts[0] == 'packages' and len(parts) > 2:
            plugin = parts[1]
            if parts[2] in ('lib', 'pubspec.yaml'):
                images.add(APP)
            # A plugin's ios/Resources are data files copied beside its framework binary, not compiled into it (IPA 768:
            # packages/neo_texture_catalog/ios/Resources/manifest.json.gz alone made the binary a must-change image, which
            # rightly kept its base payload): reported as unmapped, like Frameworks and Tests. Likewise, a same-line-count
            # // comment-only diff in a C/C++/ObjC header or source file cannot alter compiled code (IPA 950).
            elif parts[2] == 'ios' and not (len(parts) > 3 and parts[3] in ('Frameworks', 'Tests', 'Resources')):
                if (base_reader is not None and effective_reader is not None
                        and _is_comment_only_c_diff(path, base_reader(path), effective_reader(path))):
                    unmapped.append(path)
                    continue
                name = PLUGIN_IMAGES.get(plugin, f'Frameworks/{plugin}.framework/{plugin}')
                if name in base_images:
                    images.add(name)
                else:
                    unmapped.append(path)
        elif parts[0] in ('native', 'ios'):
            unmapped.append(path)
    return sorted(images), unmapped


def image_expectations(manifest):
    images = manifest['images']
    return dict(retained=images['retainedFingerprints'], replaced=images['replacedFingerprints'],
                mustChange=images['mustChange'], added=images['added'], removed=images['removed'])


def check_images(actual, base, manifest):
    """Replaced images equal their new fingerprints, retained ones the base, must-change ones differ;
    the image set equals the base set unless the manifest declares additions or removals."""
    rules = image_expectations(manifest)
    expected_names = (set(base) - set(rules['removed'])) | set(rules['added'])
    require(set(actual) == expected_names, 'Native image inventory differs: missing=' +
            repr(sorted(expected_names - set(actual))) + ' extra=' + repr(sorted(set(actual) - expected_names)))
    for name, digest in rules['replaced'].items():
        require(actual[name] == digest != base[name], 'Replaced image is not its new payload: ' + name)
    for name, digest in rules['retained'].items():
        require(actual[name] == digest == base[name], 'Retained image payload changed: ' + name)
    for name in rules['mustChange']:
        require(actual[name] != base.get(name), 'An image that must change kept its base payload: ' + name)
    changed = sorted(name for name in actual if name in base and actual[name] != base[name])
    declared = set(rules['replaced']) | set(rules['mustChange'])
    return dict(imageCount=len(actual), changedFromBase=changed, undeclaredChanges=sorted(set(changed) - declared),
                added=sorted(rules['added']), removed=sorted(rules['removed']), retainedVerified=len(rules['retained']),
                replacedVerified=len(rules['replaced']), mustChangeVerified=len(rules['mustChange']))


def base_images(manifest):
    return verify_base(manifest)


def validate_inventory(names, manifest):
    rules = image_expectations(manifest)
    base = set(manifest['images']['baseImages'])
    expected_names = (base - set(rules['removed'])) | set(rules['added'])
    actual = set(names)
    require(actual == expected_names and len(names) == len(expected_names),
            'Native image inventory differs: missing=' + repr(sorted(expected_names - actual)) +
            ' extra=' + repr(sorted(actual - expected_names)))
    return len(actual)


# --- Identity, embedding, structure, seal and validation -----------------------------------------------

def pinned_payload_rule(manifest, key, pinned, delivered):
    """A replaced pinned Core differs from the base image; one declared unchangedFromBase equals it."""
    if manifest['components'][key].get('unchangedFromBase') is True:
        return pinned == delivered
    return pinned != delivered


def expected():
    import delivery_benchmark  # noqa: F401
    import retained_components as retained
    import rpcs3_core_component as rpcs3
    manifest = ci_manifest()
    melonx = melonx_component(manifest)
    repo = Repo()
    application = json.loads((OUT / 'standard-host-contract.json').read_bytes())
    require(application['source'] == repo.commit('HEAD') and application['build'] == manifest['build'],
            'Application checkout changed after the contract')
    tests = json.loads((OUT / 'standard-tests.json').read_bytes())
    require(set(tests) == set(TEST_GROUPS) | {'deliveryContract', 'testsExecutedInThisRun', 'testsRun'},
            'The authenticated test evidence is absent')
    native_values = {}
    for kind in retained.NATIVES:
        native_values[kind] = json.loads((OUT / f'standard-{kind}.json').read_bytes())
    with ThreadPoolExecutor(max_workers=4) as pool:
        tests_fut = pool.submit(reauthenticate_tests, tests, manifest)
        base_fut = pool.submit(base_images, manifest)
        origin_futs = {kind: pool.submit(native_origin, kind, manifest['components'][kind]) for kind in retained.NATIVES}
        melonx_fut = pool.submit(melonx_evidence_receipt, manifest, melonx)
        tests_fut.result()
        base = base_fut.result()
        natives = {}
        for kind in retained.NATIVES:
            value = native_values[kind]
            origin = origin_futs[kind].result()
            require(all(value.get(key) == origin[key] for key in origin if key != 'expiresAt'),
                    'Retained Core differs from its authenticated original producer: ' + kind)
            natives[kind] = value
        melonx_receipt = melonx_fut.result()
    archives = {kind: json.loads((OUT / f'standard-retained-{kind}.json').read_bytes()) for kind in retained.ARCHIVES}
    pin = rpcs3_pin(manifest)
    rpcs3_receipt = rpcs3.core_receipt(pin)
    require(rpcs3_receipt['corePayloadFingerprint'] == pin['core']['payloadFingerprint'] and
            pinned_payload_rule(manifest, 'rpcs3', pin['core']['payloadFingerprint'], base[rpcs3.CORE_IMAGE]),
            'The RPCS3 Core payload must replace the delivered one (or equal it when declared unchanged)')
    engines = engine_receipts(manifest, base)
    melonx_image = manifest['components']['melonx']['image']
    require(melonx_receipt['payloadFingerprint'] == melonx.pin()['packagedFingerprint'] and
            pinned_payload_rule(manifest, 'melonx', melonx.pin()['packagedFingerprint'], base[melonx_image]),
            'The MeloNX Core payload must replace the delivered one (or equal it when declared unchanged)')
    packaging = json.loads((ROOT / 'dist/melonx/packaging-identity.json').read_bytes())
    return dict(schema=1, build=manifest['build'], recipe='standard',
                manifest=dict(path=manifest_path(manifest['build']), sha256=manifest_sha(manifest['build'])),
                base=dict(build=manifest['base']['build'], source=manifest['base']['source'],
                          ipaSHA256=manifest['base']['ipa']['sha256']),
                application=application, testEvidence=tests, evidenceModes={g: tests[g]['evidenceMode']
                                                                            for g in TEST_GROUPS},
                components=dict(rpcs3=rpcs3_receipt, melonx=dict(melonx_receipt, packagedCoreSHA256=packaging['packagedCoreSha256']),
                                **natives, **archives, **engines),
                physicalDeviceTested=False, gameTested=False, fpsGainProven=False)


def embed(app):
    from emulator_build_metadata import native_engines
    import retained_components as retained
    manifest = ci_manifest()
    info_path = Path(app) / 'Info.plist'
    original = info_path.read_bytes()
    info = plistlib.loads(original)
    require(str(info['CFBundleVersion']) == str(manifest['build']), 'Wrong embedding build')
    if manifest.get('s2armAsyncPSOTestDefault') is True:
        # A signed test default. On device, an explicit env.txt value takes precedence.
        info['RBTestAsyncPSODefault'] = True
        fmt = plistlib.FMT_BINARY if original.startswith(b'bplist00') else plistlib.FMT_XML
        info_path.write_bytes(plistlib.dumps(info, fmt=fmt, sort_keys=False))
    value = expected()
    (Path(app) / IDENTITY).write_text(json.dumps(value, indent=2) + '\n')
    notices = {}
    for kind in retained.NATIVES:
        spec = manifest['components'][kind]
        producer = native_producer(kind, spec)
        notices[kind] = (producer.embed_notices(spec, app) if producer else
                         retained.embed_native_notices(kind, spec, app))
    # Read the provenance after the retained engines and their notices are in place.
    engines = native_engines(Path(app), manifest, value, ROOT)
    (Path(app) / EMULATOR_METADATA).write_text(json.dumps({'engines': engines}, indent=2) + '\n')
    return save('standard-embedded.json', dict(result='embedded', identity=value, legalNotices=notices, engines=engines))


def structure(ipa):
    import rpcs3_core_component as rpcs3
    import validate_rpcs3_ipa as structural
    manifest = ci_manifest()
    pin = rpcs3_pin(manifest)
    with rpcs3.structural_verifier(pin) as verifier:
        value = structural.validate_ipa(Path(ipa), str(manifest['build']), Repo().commit('HEAD'),
                                        ROOT / rpcs3.DOWNLOAD / 'identity.json', pin['producer']['core']['source'],
                                        str(pin['producer']['core']['run']))
    return save('standard-rpcs3-structure.json', dict(value, coreIdentityVerifier=verifier))


def seal():
    import delivery_benchmark as benchmark
    from rewind607_delivery import app_payloads, zip_payloads
    manifest = ci_manifest()
    app = ROOT / 'build/ios/dolphin-unsigned/Payload/NeoStation.app'
    before = app_payloads(app)
    count = validate_inventory(before, manifest)
    benchmark.seal(before_images={name: record['fingerprint'] for name, record in before.items()
                                  if record['container'] == 'thin-arm64'},
                   verify_after=False)
    after = app_payloads(app)
    ipa = ROOT / 'dist/NeoStation.ipa'
    packaged = zip_payloads(ipa)
    require(before == after == packaged, 'Signing/export changed compiled code, data, ABI or an architecture container')
    receipt = json.loads((OUT / 'signed-payload-identity.json').read_bytes())
    complete = {name: record['fingerprint'] for name, record in before.items()}
    engine_inventory(manifest, complete)
    require(set(receipt['images']) <= set(complete) and
            all(complete[name] == digest for name, digest in receipt['images'].items()),
            'Signer receipt disagrees with the full native inventory')
    require(receipt['ipaSha256'] == sha_file(ipa) and receipt['ipaBytes'] == ipa.stat().st_size and
            receipt['allCompiledCodeAndDataSectionsUnchangedBySigning'] is True and
            receipt['abiMetadataUnchangedBySigning'] is True, 'Wrong signed export identity')
    signature = json.loads((OUT / 'signature.json').read_bytes())
    signed_targets = {'.' if name == 'Runner' else name if name.endswith('.dylib') else Path(name).parent.as_posix()
                      for name in before}
    require(len(signed_targets) == count and len(signature['signatures']) == count and
            all(item['signatureVerified'] is True for item in signature['signatures']) and
            {item['bundle'] for item in signature['signatures']} == signed_targets,
            'Missing, duplicated or failed actual macOS signature verification')
    base = set(manifest['images']['baseImages'])
    receipt.update(build=manifest['build'], images=complete, imageCount=count, retainedImageNames=len(base & set(complete)),
                   addedImageNames=len(set(complete) - base),
                   architectureContainers={name: record['container'] for name, record in before.items()},
                   singleArm64FatImages=sum(record['container'].startswith('single-arm64-fat') for record in before.values()),
                   completeNativeInventoryCheckedBeforeAndAfterSigning=True, completeNativeInventoryCheckedInFinalZIP=True)
    return save('signed-payload-identity.json', receipt)


def validate(ipa):
    import retained_components as retained
    import rpcs3_core_component as rpcs3
    import rewind608_producers as producers608
    from rewind606_engine import safe_members
    from rewind607_delivery import zip_payloads
    from delivery_benchmark import payload_fingerprint
    from validate_neoplay_ipa import validate as neoplay
    from validate_shader_compiler_ipa import validate as shaders
    from validate_single_ipa_distribution import LIBRETRO_JIT_IDENTITY
    from verify_ipa import macho
    manifest = ci_manifest()
    melonx = melonx_component(manifest)
    pin = rpcs3_pin(manifest)
    receipt = expected()
    complete = zip_payloads(ipa)
    validate_inventory(complete, manifest)
    signature = json.loads((OUT / 'signed-payload-identity.json').read_bytes())
    actual = {name: record['fingerprint'] for name, record in complete.items()}
    require(actual == signature['images'] and signature['ipaSha256'] == sha_file(ipa), 'Final ZIP differs from sealed payloads')
    images = check_images(actual, base_images(manifest), manifest)
    engine_inventory(manifest, actual)
    with zipfile.ZipFile(ipa) as archive:
        safe_members(archive)
        root = APP_ROOT
        require(json.loads(archive.read(root + IDENTITY)) == receipt, 'Packaged build identity differs')
        embedded = json.loads((OUT / 'standard-embedded.json').read_bytes())
        require(json.loads(archive.read(root + EMULATOR_METADATA)) == {'engines': embedded['engines']},
                'Packaged emulator metadata differs from the embedded engines')
        info = plistlib.loads(archive.read(root + 'Info.plist'))
        if manifest.get('s2armAsyncPSOTestDefault') is True:
            require(info.get('RBTestAsyncPSODefault') is True, 'Missing requested async PSO test default')
        else:
            require('RBTestAsyncPSODefault' not in info, 'Unexpected async PSO test default')
        require(str(info['CFBundleVersion']) == str(manifest['build']) and info['MinimumOSVersion'] == '18.0',
                'Wrong application version/deployment target')
        rpc_result = rpcs3.compare_core_pinned(pin, archive.read(root + rpcs3.CORE_IMAGE), rpcs3.raw_core(pin), signed=True)
        source_record = json.loads(archive.read(root + 'Legal/RPCS3-current-core/actual-compiled-source.json'))
        source_zip = archive.read(root + 'Legal/RPCS3-current-core/compiled-host-inputs.zip')
        require(source_record['compiledInputsZipSHA256'] == sha(source_zip) and
                source_record['coreSHA256'] == pin['core']['dylibSha256'] and
                source_record['coreSource'] == pin['producer']['core']['source'], 'RPCS3 Core source notice identity differs')
        with zipfile.ZipFile(io.BytesIO(source_zip)) as sources:
            require({n: sha(sources.read(n)) for n in sources.namelist()} == source_record['inputs'] ==
                    rpcs3.compiled_inputs(pin), 'RPCS3 actual compiled source notice changed')
        core_image = macho(archive.read(root + rpcs3.CORE_IMAGE))
        require(set(rpcs3.added_symbols(pin)) <= set(core_image['definedSymbols']),
                'Packaged RPCS3 Core lacks the declared added exports')
        melonx_result = melonx.engine_ipa(archive, root)
        engine_results = {key: engine_ipa(archive, root, key, manifest, receipt['components'][key])
                          for key in engine_components(manifest)}
        require((root + LIBRETRO_JIT_IDENTITY in archive.namelist()) is libretro_jit_helper(manifest),
                f'The packaged {LIBRETRO_JIT_IDENTITY} disagrees with components.libretro.jitHelper of the manifest')
        for kind in retained.NATIVES:
            spec = manifest['components'][kind]
            name = retained.CORE_NAMES[kind]
            raw = archive.read(root + f'Frameworks/{name}.framework/{name}')
            image = macho(raw)
            require(payload_fingerprint(raw) == receipt['components'][kind]['payloadFingerprint'] ==
                    spec['payloadFingerprint'] and image['codeSignature'] is True,
                    'Signed native Core differs from its pinned payload: ' + kind)
            exports = set(image['definedSymbols'])
            require(producers608.DOLPHIN_EXPORTS <= exports if kind == 'dolphin' else exports == {'_NeoARMSX2_GetAPI'},
                    'Packaged native exports differ: ' + kind)
            folder = f"Legal/{spec['legalFolder']}/"
            require(json.loads(archive.read(root + folder + 'identity.json')) == receipt['components'][kind]['identity'],
                    'Retained Core source identity notice differs: ' + kind)
            for path, digest in receipt['components'][kind]['compiledSourcePostimages'].items():
                require(sha(archive.read(root + folder + 'patched-source/' + path)) == digest,
                        'Retained patched native source notice differs: ' + path)
            if kind == 'dolphin' and native_producer(kind, spec):
                producer = native_producer(kind, spec)
                require('wiimmfi_abi' not in receipt['components'][kind]['identity'] and
                        not any(symbol.startswith('_neostation_dolphin_wiimmfi_') for symbol in exports),
                        'Packaged Dolphin must not carry retired Wiimmfi ABI or exports')
                producer.verify_notices(archive, root + folder, receipt['components'][kind])
        plugin = archive.read(root + 'Frameworks/achievement_translation.framework/achievement_translation')
        translation = macho(plugin)
        require(translation['platform'] == 2 and translation['fileType'] == 6 and translation['minimumOS'].startswith('18.'),
                'Wrong compiled Translation plugin')
        for marker in (b'AchievementTranslationPlugin', b'RBAchievementText', b'RBAchievementToast',
                       b'rewindbox/achievement_translation', b'RBAchievementPresent'):
            require(marker in plugin, 'Missing actual Translation implementation')
        plugin = archive.read(root + 'Frameworks/retro_achievements_session.framework/retro_achievements_session')
        central = macho(plugin)
        require(central['platform'] == 2 and central['fileType'] == 6 and central['minimumOS'].startswith('18.') and
                central['codeSignature'] is True, 'Wrong actual central session framework')
        require({'_RBRATakeLaunchConfiguration', '_RBRAPublishSessionState', '_RBRAEndSession', '_RBRALocalizedText'} <=
                set(central['definedSymbols']), 'Central RA facade is not exported')
        for marker in (b'RetroAchievementsSessionPlugin', b'rewindbox/retro_achievements_session'):
            require(marker in plugin, 'Missing compiled central account implementation')
        session = '@rpath/retro_achievements_session.framework/retro_achievements_session'
        for consumer in ('armsx2_internal_bridge', 'dolphin_internal_bridge', 'libretro_internal_bridge'):
            image = macho(archive.read(root + f'Frameworks/{consumer}.framework/{consumer}'))
            require(image['minimumOS'].startswith('18.') and any(d['path'] == session for d in image['dependencies']),
                    'Native consumer does not link the central session pod: ' + consumer)
        bridge = macho(archive.read(root + 'Frameworks/rpcs3_internal_bridge.framework/rpcs3_internal_bridge'))
        rpcs3_bridge_links_session = any(d['path'] == session for d in bridge['dependencies'])
        helper = 'PlugIns/MeloNXJITHelper.appex/melonx-universal.js'
        require(archive.read(root + helper) == (ROOT / 'packages/melonx_jit_helper/ios/Resources/melonx-universal.js').read_bytes(),
                'The MeloNX JIT helper differs from its source')
        host = archive.read(root + 'Frameworks/melonx_internal_bridge.framework/melonx_internal_bridge')
        for marker in (b'Hogwarts GPU policy:', b'occlusionQuerySync', b'relaxQueryFlushing',
                       b'original core SHA256 prefix', b'inspectUnreal'):
            require(marker in host, 'Delivered Hogwarts host behavior missing')
    head = Repo().commit('HEAD')
    return save('standard-ipa-validation.json', dict(result='passed', build=manifest['build'], ipaSHA256=sha_file(ipa),
        ipaBytes=Path(ipa).stat().st_size, identity=receipt, nativeImages=images['imageCount'], images=images,
        newRPCS3Payload=rpc_result, newMeloNXPayload=melonx_result, retainedNativePayloadsVerified=True,
        **({'pinnedEngines': engine_results} if engine_results else {}),
        rpcs3BridgeLinksCentralSession=rpcs3_bridge_links_session, actualTranslationAndSessionPluginsPresent=True,
        retainedNeoPlay=neoplay(Path(ipa), str(manifest['build']), head),
        shaderCompilerIsolation=shaders(Path(ipa), str(manifest['build'])),
        physicalDeviceTested=False, gameTested=False, fpsGainProven=False))


def republication_sources(manifest):
    """{kind: (archive path, original pin)} of every authenticated archive this delivery downloaded."""
    import retained_components as retained
    import rpcs3_core_component as rpcs3
    melonx = melonx_component(manifest)
    pin = rpcs3_pin(manifest)
    sources = {}
    for kind, (path, value) in rpcs3.archives(pin).items():
        sources[kind] = (path, dict(workflow=pin['producer']['workflow'], **value))
    melonx_pin = melonx.pin()
    sources['melonx-core'] = (melonx.CACHE / 'core.zip', dict(workflow=melonx_pin['workflow'], source=melonx_pin['source'],
        run=melonx_pin['run'], attempt=melonx_pin['attempt'], job=melonx_pin['job'], artifact=melonx_pin['artifact'],
        name=melonx_pin['name'], bytes=melonx_pin['bytes'], sha256=melonx_pin['sha256']))
    for kind in retained.NATIVES:
        sources[kind] = (retained.native_archive(kind), manifest['components'][kind]['origin'])
    for kind in retained.ARCHIVES:
        origin = dict(manifest['components'][kind]['origin'], job=None)
        sources[kind] = (retained.retained_archive(kind), origin)
    return sources


def republish_prepare():
    import retained_components as retained
    import rpcs3_core_component as rpcs3  # noqa: F401
    manifest = ci_manifest()
    melonx_component(manifest)
    OUT.mkdir(parents=True, exist_ok=True)
    retained.CACHE.mkdir(parents=True, exist_ok=True)
    tasks = (
        lambda: rpcs3_operation('download-rpcs3'),
        lambda: melonx_operation('download-melonx'),
        lambda: archive_operation('libretro'),
        lambda: archive_operation('melonx-dependencies'),
        lambda: native_operation('dolphin', install=False),
        lambda: native_operation('armsx2', install=False),
    )
    with ThreadPoolExecutor(max_workers=len(tasks)) as pool:
        futures = [pool.submit(fn) for fn in tasks]
        for future in futures:
            future.result()
    return save('standard-republish-prepared.json', dict(result='prepared', steps=len(tasks)))


def republish():
    import retained_components as retained
    manifest = ci_manifest()
    current = execution()
    republisher = dict(build=manifest['build'], source=current['source'], run=current['run'], attempt=current['attempt'],
                       workflow=WORKFLOW, job=os.environ.get('GITHUB_JOB', 'republish'))
    sources = republication_sources(manifest)
    records = {}
    for kind in manifest['republish']:
        path, origin = sources[kind]
        records[kind] = retained.stage_republication(kind, origin, path, republisher)
    return save('standard-republication.json', dict(result='staged', retentionDays=90, records=records))


# --- Freeze (local) ----------------------------------------------------------------------------------------

def validate_effective_legal(repo, effective, head, dolphin_revision):
    """Run the application's own pre-compilation legal check (embed_legal_bundle.py --validate-only, which
    includes the source/license declarations of collect_build_source_evidence) on an exported copy of
    the effective tree, so a product defect that would stop the delivery late is reported by the freeze."""
    entries = dict(effective)
    entries.update({path: entry for path, entry in repo.entries(head).items() if is_recipe(path)})
    with tempfile.TemporaryDirectory(prefix='effective-tree-') as directory:
        repo.export(entries, directory)
        environment = {key: value for key, value in os.environ.items() if not key.startswith('GITHUB_')}
        process = subprocess.run([sys.executable, '-B', 'build-utils/embed_legal_bundle.py', '--validate-only',
                                  '--dolphin-sha', dolphin_revision], cwd=directory, capture_output=True,
                                 env=environment, timeout=600)
    output = (process.stdout + process.stderr).decode(errors='replace').strip()
    return process.returncode == 0, output.splitlines()[-1] if output else ''


def freeze(build, dry_run=False, repo=None, root=None):
    """Local integration only: bind the build's effective product tree and write its frozen manifest."""
    import retained_components as retained
    import rpcs3_core_component as rpcs3
    require(not in_ci(), 'The delivery manifest is frozen locally, never in CI')
    repo = repo or Repo()
    root = Path(root or repo.root)
    path = root / manifest_path(build)
    draft = json.loads(path.read_bytes())
    require(draft.get('schema') == 1 and draft.get('build') == build, 'Wrong draft manifest')
    blockers, notes = [], []
    head = repo.commit('HEAD')
    branch = repo.text('branch', '--show-current').strip()
    if branch != BRANCH:
        blockers.append(f'checkout: the branch is {branch!r}; the freeze runs on the {BRANCH} checkout')
    dirty = repo.text('status', '--porcelain', '--untracked-files=normal').strip()
    if dirty:
        blockers.append('checkout: the working tree is not clean: ' + repr(dirty.splitlines()[:10]))
    remote = repo.run('rev-parse', '--verify', '--quiet', 'refs/remotes/origin/' + BRANCH + '^{commit}', check=False)
    if remote.returncode:
        blockers.append(f'checkout: origin/{BRANCH} is unknown; fetch it before freezing')
    elif not repo.is_ancestor(remote.stdout.decode().strip(), head):
        blockers.append(f'checkout: HEAD lacks commits of origin/{BRANCH} (stale); rebase onto it first')
    base = draft['base']

    def read_head(name):
        target = root / name
        return target.read_bytes() if target.is_file() else None
    base_images_value = verify_base(draft, read_head)
    base_git, _ = base_git_source(repo, base, head)
    require(repo.is_ancestor(base_git, head) and repo.on_first_parent_line(repo.commit(base_git), head),
            'The base delivery source is not an ancestor of HEAD')
    require(repo.run('cat-file', '-e', f'{head}:{RETIRED_BRANDING_PREVIEW}', check=False).returncode != 0,
            'Retired branding image must not be reintroduced')
    pin_path = root / draft['components']['rpcs3']['pin']
    pin = json.loads(pin_path.read_bytes())
    tree = manifest_effective_tree(repo, draft, head)
    reader = EffectiveReader(repo, tree['effective'])

    def read_product(name):
        # CI materializes the effective tree before it checks the pin, so source-only work touching the pin's
        # inputs is checked with its restored bytes; recipe paths are read at HEAD.
        return reader.read(name) if is_product(name) else read_head(name)
    pin_report = rpcs3.pin_errors(pin, read_product)
    if pin['status'] != 'verified' or pin_report['missing']:
        blockers.append('components.rpcs3: the RPCS3 Core pin is pending; unknown values: ' +
                        ', '.join(pin_report['missing']))
    if pin_report['errors']:
        blockers.append('components.rpcs3: ' + '; '.join(pin_report['errors']))
    melonx_raw = (root / draft['components']['melonx']['pin']).read_bytes()
    melonx_pin = json.loads(melonx_raw)
    contract = read_product(melonx_component(draft).CONTRACT)
    if not (melonx_pin.get('status') == 'verified' and contract is not None and
            melonx_pin['contractSha256'] == sha(contract) and melonx_pin['name'] == 'MeloNX-engine-' + melonx_pin['source']):
        blockers.append('components.melonx: the MeloNX Core pin is not verified against its contract')
    product = draft['product']
    for conflict in tree['conflicts']:
        blockers.append(f"product: reviewed commit {conflict['commit'][:12]} touches {conflict['path']} from bytes "
                        'that are not in the effective tree (an earlier source-only or unclassified change)')
    for item in tree['unclassified']:
        blockers.append(f"product: unclassified commit {item['commit'][:12]} ({item['subject']}) changes "
                        f"{item['productPaths']} product paths; declare it reviewed or source-only")
    for commit in tree['missing']:
        blockers.append(f'product: declared commit {commit[:12]} is not between the base and HEAD')
    try:
        retained_count = retained_inputs_unchanged(draft, repo, reader.listing, reader.read)
    except ValueError as error:
        blockers.append('components: ' + str(error))
        retained_count = None
    legal_ok, legal_message = validate_effective_legal(repo, tree['effective'], head,
                                                       draft['components']['dolphin']['upstreamRevision'])
    if not legal_ok:
        blockers.append('product: the legal and source-notice check of the application (embed_legal_bundle.py '
                        '--validate-only) refuses the effective tree: ' + legal_message)
    tests = {}
    for group in TEST_GROUPS:
        spec = dict(draft['tests'][group])
        spec['commands'] = expand_commands(group, spec, reader.listing)
        missing = [p for p in command_inputs(spec['commands'])
                   if not (reader.exists(p) or (is_recipe(p) and (root / p).exists()))]
        if missing:
            blockers.append(f'tests.{group}: command inputs absent from the effective tree: {missing}')
        tests[group] = spec
    tests['awaitMinutes'] = draft['tests'].get('awaitMinutes', 75)
    names = sorted(base_images_value)
    images = dict(draft['images'])
    base_manifest = base_manifest_at(repo, base)
    for key, fingerprint in (('rpcs3', pin['core'].get('payloadFingerprint')),
                             ('melonx', melonx_pin.get('packagedFingerprint'))):
        spec = draft['components'][key]
        if spec.get('unchangedFromBase') is not True:
            continue
        if fingerprint != base_images_value.get(spec['image']):
            blockers.append(f'components.{key}: unchangedFromBase, but the pinned payload is not the base image')
        base_pin_sha = base_manifest['components'][key].get('pinSha256') if base_manifest else None
        pin_raw = (root / spec['pin']).read_bytes()
        pin_matches_base = base_manifest is not None and sha(pin_raw) == base_pin_sha
        if not pin_matches_base and key == 'rpcs3' and base_manifest is not None:
            try:
                base_pin_raw = repo.show(base_git, spec['pin'])
            except subprocess.CalledProcessError:
                base_pin_raw = None
            if base_pin_raw is not None and sha(base_pin_raw) == base_pin_sha:
                cur_pin = json.loads(pin_raw)
                old_pin = json.loads(base_pin_raw)
                if ({k: v for k, v in cur_pin.items() if k != 'host'} ==
                        {k: v for k, v in old_pin.items() if k != 'host'} and
                        cur_pin.get('host', {}).get('path') == old_pin.get('host', {}).get('path')):
                    pin_matches_base = True
        if not pin_matches_base:
            blockers.append(f'components.{key}: unchangedFromBase, but the pin file differs from the base delivery pin')
    reviewed_paths = sorted({path for path, entry in tree['effectiveRecords'].items()})
    base_reader = EffectiveReader(repo, tree['baseEntries'])
    derived, unmapped = images_for_paths(reviewed_paths, set(names), base_reader.read, reader.read)
    replaced = {}
    for component, image in images['replaced'].items():
        replaced[image] = (pin['core'].get('payloadFingerprint') if component == 'rpcs3' else
                           melonx_pin['packagedFingerprint'] if component == 'melonx' else
                           draft['components'][component]['payloadFingerprint']
                           if component in ('armsx2', 'dolphin') else None)
    for kind in ('armsx2', 'dolphin'):
        spec = draft['components'][kind]
        if native_producer(kind, spec):
            matches_base = spec['payloadFingerprint'] == base_images_value.get(spec['image'])
            if matches_base != (spec['mode'] == 'retain'):
                blockers.append(kind + ' pinned payload must match the base only in retain mode')
    retained_images = {}
    for component, patterns in images['retained'].items():
        for name in expand_image_patterns(patterns, names):
            retained_images[name] = base_images_value[name]
    must_change = sorted(set(images['mustChange']) | set(derived) | set(replaced) | {RUNNER})
    overlap = set(retained_images) & (set(must_change) | set(replaced))
    if overlap:
        blockers.append('images: an image is both retained and changed: ' + repr(sorted(overlap)))
    for name in must_change:
        match = re.fullmatch(r'Frameworks/([^/]+)\.framework/\1', name)
        if (match and name not in derived and name not in replaced.values()
                and not name.endswith('_libretro')
                and (root / 'packages' / match.group(1) / 'ios').is_dir()):
            blockers.append('images: stale unchanged plugin framework listed in mustChange: ' + name)
    if unmapped:
        notes.append(f'images: {len(unmapped)} reviewed product paths map to no image (reported, not fatal): ' +
                     repr(unmapped[:10]))
    images.update(baseImages=names, retainedFingerprints=dict(sorted(retained_images.items())),
                  replacedFingerprints=replaced, derivedMustChange=derived, mustChange=must_change)
    head_paths = repo.entries(head)
    embedded = {name: sha(read_head(name)) for name in sorted(head_paths)
                if is_embedded_recipe_input(name) and read_head(name) is not None}
    absent = [name for name in EMBEDDED_RECIPE_FILES if name not in embedded]
    if absent:
        blockers.append('product: embedded recipe-pattern inputs are absent: ' + repr(absent))
    for kind in ('rpcs3', 'melonx'):
        draft['components'][kind]['pinSha256'] = sha((root / draft['components'][kind]['pin']).read_bytes())
    for kind, spec in engine_components(draft).items():
        # Product pins deferred from this delivery are restored by materialize before CI reads them.
        raw = read_product(spec['pin'])
        try:
            engine = json.loads(raw) if raw is not None else None
            problems = engine_pin_errors(spec, engine) if engine is not None else ['missing pin in the effective tree']
        except (TypeError, ValueError) as error:
            problems = [str(error)]
        if problems:
            blockers.append(f'components.{kind}: the pinned engine pin is not usable: ' + '; '.join(problems))
        else:
            spec['pinSha256'] = sha(raw)
            image = spec['image']
            if image in images['mustChange'] and image not in images['added']:
                if image not in base_images_value:
                    blockers.append(f'components.{kind}: replacement image is absent from the signed base inventory')
                elif engine['packagedFingerprint'] == base_images_value[image]:
                    blockers.append(f'components.{kind}: replacement pin keeps the signed base image fingerprint')
    for kind in retained.ARCHIVES + retained.NATIVES:
        expires = draft['components'][kind]['origin'].get('expiresAt')
        if expires and not draft['components'][kind].get('republished'):
            notes.append(f'components.{kind}: the retained producer artifact expires at {expires}')
    restore = tree['restoreRecords']
    inherited = sorted(path for path in tree['restoreRecords'] if path in set(tree['baseRestored']))
    frozen_product = dict(product, freezeCommit=head, freezeTree=repo.tree_of(head),
        baseEffectiveDigest=tree['baseEffectiveDigest'], inheritedDeferredPaths=inherited,
        recipeDefinitionSHA256=recipe_definition_sha(), recipeDefinition=RECIPE_DEFINITION,
        commits=tree['commits'], deferred=tree['deferred'], effective=tree['effectiveRecords'], restore=restore,
        effectiveDigest=tree['effectiveDigest'], productFiles=tree['productFiles'], embeddedRecipeInputs=embedded)
    frozen = dict(draft, status='frozen', product=frozen_product, images=images, tests=tests,
                  frozen=dict(at=datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'), commit=head,
                              tool='standard_delivery.py freeze', inCI=False))
    errors = manifest_errors(frozen)
    if errors:
        blockers.append('manifest: ' + '; '.join(errors))
    report = dict(build=build, head=head, dryRun=dry_run, frozenWouldSucceed=not blockers, blockers=blockers,
                  notes=notes, unclassifiedCommits=tree['unclassified'], conflicts=tree['conflicts'],
                  commits=[dict(commit=c['commit'][:12], role=c['role'], productPaths=c['productPaths'],
                                subject=c['subject']) for c in tree['commits']],
                  deferred={c[:12]: len(p) for c, p in tree['deferred'].items()},
                  effectiveDifferencesFromBase=len(tree['effectiveRecords']),
                  restore=dict(count=len(restore), deleted=sorted(p for p, e in restore.items() if e is None),
                               restoredBytes=sorted(p for p, e in restore.items() if e is not None)),
                  effectiveDigest=tree['effectiveDigest'], productFiles=tree['productFiles'],
                  baseEffectiveDigest=tree['baseEffectiveDigest'], inheritedDeferredPaths=len(inherited),
                  retainedInputsChecked=retained_count, legalCheck=dict(passed=legal_ok, message=legal_message),
                  images=dict(mustChange=must_change, derived=derived,
                                                                     retained=len(retained_images)),
                  tests={g: len(tests[g]['commands']) for g in TEST_GROUPS})
    if dry_run:
        return report
    require(not blockers, 'Freeze refused:\n- ' + '\n- '.join(blockers))
    path.write_text(json.dumps(frozen, indent=2) + '\n')
    return dict(report, written=str(path.relative_to(root)))


# --- Trigger commit (local) --------------------------------------------------------------------------------

def github_glob(pattern):
    """GitHub Actions filter pattern -> regex (* no slash, ** anything, ? and + quantify the previous char)."""
    out, index = '', 0
    while index < len(pattern):
        if pattern.startswith('**', index):
            out += '.*'
            index += 2
            continue
        char = pattern[index]
        if char == '*':
            out += '[^/]*'
        elif char in '?+':
            out += char
        elif char == '[':
            end = pattern.index(']', index)
            out += pattern[index:end + 1]
            index = end + 1
            continue
        else:
            out += re.escape(char)
        index += 1
    return re.compile(out + r'\Z')


def filter_match(patterns, value):
    if isinstance(patterns, str):
        patterns = [patterns]
    matched = False
    for pattern in patterns:
        negate = pattern.startswith('!')
        if github_glob(pattern[1:] if negate else pattern).match(value):
            matched = not negate
    return matched


def push_filter(spec):
    """The push trigger of a parsed workflow (None when push does not trigger it)."""
    on = spec.get('on', spec.get(True))
    if isinstance(on, str):
        return {} if on == 'push' else None
    if isinstance(on, list):
        return {} if 'push' in on else None
    if isinstance(on, dict) and 'push' in on:
        return on['push'] or {}
    return None


def push_triggers(push, branch, paths):
    if push is None:
        return False
    if 'branches' in push or 'branches-ignore' in push:
        if 'branches' in push and not filter_match(push['branches'], branch):
            return False
        if 'branches-ignore' in push and filter_match(push['branches-ignore'], branch):
            return False
    elif 'tags' in push or 'tags-ignore' in push:
        return False
    if 'paths' in push:
        return any(filter_match(push['paths'], path) for path in paths)
    if 'paths-ignore' in push:
        return any(not filter_match(push['paths-ignore'], path) for path in paths)
    return True


class Unevaluated(Exception):
    pass


TOKEN = re.compile(r"\s*(?:(\|\||&&|==|!=|<=|>=|[!()<>,\[\]])|'((?:[^']|'')*)'|(-?\d+(?:\.\d+)?)|([A-Za-z_][\w\-]*(?:\.[\w\-*]+)*))")


def tokenize(expression):
    tokens, index = [], 0
    while index < len(expression):
        if expression[index:].strip() == '':
            break
        match = TOKEN.match(expression, index)
        if not match:
            raise Unevaluated('Unsupported expression: ' + expression)
        operator, string, number, name = match.groups()
        if operator:
            tokens.append(('op', operator))
        elif string is not None:
            tokens.append(('value', string.replace("''", "'")))
        elif number is not None:
            tokens.append(('value', float(number)))
        else:
            tokens.append(('name', name))
        index = match.end()
    return tokens


def truthy(value):
    return not (value is None or value is False or value == 0 or value == '')


def loose_equal(left, right):
    if isinstance(left, str) and isinstance(right, str):
        return left.casefold() == right.casefold()
    return left == right


def evaluate(expression, context, status):
    """A GitHub Actions expression subset: literals, contexts, ! && || == != ( ), contains/startsWith/endsWith,
    and the status functions. Anything else raises Unevaluated (treated as 'may run')."""
    tokens = tokenize(expression)
    position = [0]

    def peek():
        return tokens[position[0]] if position[0] < len(tokens) else (None, None)

    def take(kind=None, value=None):
        token = peek()
        if token[0] is None or (kind and token[0] != kind) or (value is not None and token[1] != value):
            raise Unevaluated('Unexpected token in ' + expression)
        position[0] += 1
        return token

    def lookup(name):
        current = context
        for part in name.split('.'):
            current = current.get(part) if isinstance(current, dict) else None
        return current

    def primary():
        kind, value = peek()
        if kind == 'op' and value == '(':
            take()
            result = disjunction()
            take('op', ')')
            return result
        if kind == 'op' and value == '!':
            take()
            return not truthy(primary())
        if kind == 'value':
            take()
            return value
        if kind == 'name':
            take()
            if value in ('true', 'false'):
                return value == 'true'
            if value == 'null':
                return None
            if peek() == ('op', '('):
                take()
                arguments = []
                while peek() != ('op', ')'):
                    arguments.append(disjunction())
                    if peek() == ('op', ','):
                        take()
                take('op', ')')
                return call(value, arguments)
            return lookup(value)
        raise Unevaluated('Unexpected token in ' + expression)

    def call(name, arguments):
        lowered = name.lower()
        if lowered in status:
            return status[lowered]
        if lowered == 'contains' and len(arguments) == 2:
            haystack, needle = arguments
            if isinstance(haystack, list):
                return any(loose_equal(item, needle) for item in haystack)
            return str(needle).casefold() in str(haystack or '').casefold()
        if lowered in ('startswith', 'endswith') and len(arguments) == 2:
            text, affix = str(arguments[0] or '').casefold(), str(arguments[1] or '').casefold()
            return text.startswith(affix) if lowered == 'startswith' else text.endswith(affix)
        raise Unevaluated('Unsupported function ' + name)

    def comparison():
        left = primary()
        while peek()[0] == 'op' and peek()[1] in ('==', '!='):
            operator = take()[1]
            right = primary()
            left = loose_equal(left, right) if operator == '==' else not loose_equal(left, right)
        return left

    def conjunction():
        left = comparison()
        while peek() == ('op', '&&'):
            take()
            right = comparison()
            left = right if truthy(left) else left
        return left

    def disjunction():
        left = conjunction()
        while peek() == ('op', '||'):
            take()
            right = conjunction()
            left = left if truthy(left) else right
        return left
    result = disjunction()
    if position[0] != len(tokens):
        raise Unevaluated('Trailing tokens in ' + expression)
    return result


def strip_expression(value):
    text = value.strip()
    if text.startswith('${{') and text.endswith('}}'):
        text = text[3:-2]
    return text


def jobs_that_run(spec, message, branch=BRANCH):
    """Jobs of a push-triggered workflow that would execute for this head commit message."""
    jobs = spec.get('jobs') or {}
    # The push runs in the official repository: jobs guarded by github.repository (forks skip them) still run.
    context = dict(github=dict(event_name='push', ref='refs/heads/' + branch, ref_name=branch,
                               repository=REPOSITORY, repository_id=OFFICIAL_REPOSITORY_ID,
                               event=dict(head_commit=dict(message=message)), sha='0' * 40),
                   inputs={}, env={}, vars={}, secrets={})
    results, unevaluated, order = {}, [], []

    def needs(job):
        value = (jobs[job] or {}).get('needs') or []
        return [value] if isinstance(value, str) else list(value)
    pending = list(jobs)
    while pending:
        ready = [job for job in pending if all(n in results for n in needs(job))]
        require(ready, 'Cyclic job needs')
        for job in ready:
            pending.remove(job)
            upstream = needs(job)
            context['needs'] = {n: dict(result=results[n], outputs={}) for n in upstream}
            succeeded = all(results[n] == 'success' for n in upstream)
            status = dict(success=succeeded, failure=False, cancelled=False, always=True)
            condition = (jobs[job] or {}).get('if')
            if condition is None:
                runs = succeeded
            elif isinstance(condition, bool):
                runs = condition and succeeded
            else:
                text = strip_expression(str(condition))
                uses_status = re.search(r'\b(always|failure|cancelled|success)\s*\(', text) is not None
                try:
                    runs = truthy(evaluate(text, context, status)) and (uses_status or succeeded)
                except Unevaluated:
                    runs = True
                    unevaluated.append(job)
            results[job] = 'success' if runs else 'skipped'
            order.append(job)
    return [job for job in order if results[job] == 'success'], unevaluated


def trigger_paths(build, paths, message=None, root=None, loader=None):
    """Refuse a trigger commit whose paths or message would start any other push workflow on Claude."""
    root = Path(root or ROOT)
    if loader is None:
        import yaml
        loader = yaml.safe_load
    message = message or f'[ipa-delivery:{build}] build(delivery): request the private IPA{build} delivery'
    subject = message.splitlines()[0]
    require(subject_build(subject) == build, 'The trigger subject must carry [ipa-delivery:%d]' % build)
    require(not any(token in message.lower() for token in SKIP_TOKENS), 'A trigger commit cannot skip workflows')
    require(paths, 'A trigger commit changes at least its manifest')
    product = [path for path in paths if is_product(path)]
    require(not product, 'A trigger commit may change only recipe paths: ' + repr(product))
    started, skipped, unevaluated = {}, [], {}
    standard = None
    for workflow in sorted((root / '.github/workflows').glob('*.y*ml')):
        name = workflow.relative_to(root).as_posix()
        spec = loader(workflow.read_text())
        if not isinstance(spec, dict):
            continue
        push = push_filter(spec)
        if not push_triggers(push, BRANCH, paths):
            continue
        running, guessed = jobs_that_run(spec, message)
        if name == WORKFLOW:
            standard = running
            continue
        if guessed:
            unevaluated[name] = guessed
        if running:
            started[name] = running
        else:
            skipped.append(name)
    require(standard is not None and 'preflight' in standard, 'The trigger commit would not start the standard delivery')
    report = dict(build=build, subject=subject, paths=list(paths), standardDeliveryJobs=standard,
                  otherWorkflowsStarted=started, otherWorkflowsTriggeredAllJobsSkipped=skipped,
                  unevaluatedConditions=unevaluated, result='refused' if started else 'accepted')
    require(not started, 'The trigger commit would also start: ' + json.dumps(started))
    return report


# --- Workflow subset parser (no PyYAML in CI) ----------------------------------------------------------------

def load_yaml_subset(text):
    """Parse the YAML subset of the standard workflow: block mappings and sequences, plain/quoted scalars,
    literal blocks (| and |-), empty or one-line flow collections, full-line comments."""
    lines = text.split('\n')

    def indent(line):
        return len(line) - len(line.lstrip(' '))

    def skip(index):
        while index < len(lines) and (not lines[index].strip() or lines[index].lstrip().startswith('#')):
            index += 1
        return index

    def scalar(raw):
        raw = raw.strip()
        if raw.startswith("'"):
            require(raw.endswith("'") and len(raw) >= 2, 'Unterminated quoted scalar: ' + raw)
            return raw[1:-1].replace("''", "'")
        if raw.startswith('"'):
            return json.loads(raw)
        if raw in ('{}', '[]'):
            return {} if raw == '{}' else []
        if raw.startswith('[') and raw.endswith(']'):
            return [scalar(item) for item in raw[1:-1].split(',') if item.strip()]
        if raw in ('true', 'false'):
            return raw == 'true'
        if raw in ('null', '~', ''):
            return None
        if re.fullmatch(r'-?\d+', raw):
            return int(raw)
        require(not raw.startswith(('{', '&', '*', '!', '>', '|')), 'Unsupported YAML scalar: ' + raw)
        return raw

    key_pattern = re.compile(r"""^('(?:[^']|'')*'|"[^"]*"|[A-Za-z0-9_.\-/]+):(?:\s+(.*))?$""")

    def block_scalar(index, parent, style):
        collected, block_indent = [], None
        while index < len(lines):
            line = lines[index]
            if line.strip():
                if indent(line) <= parent:
                    break
                block_indent = indent(line) if block_indent is None else block_indent
                collected.append(line[block_indent:])
            else:
                collected.append('')
            index += 1
        while collected and not collected[-1]:
            collected.pop()
        value = '\n'.join(collected)
        return (value if style == '|-' else value + '\n'), index

    def block(index, level):
        index = skip(index)
        if lines[index][level:].startswith('- ') or lines[index][level:] == '-':
            return sequence(index, level)
        return mapping(index, level)

    def value_after(index, level, rest):
        if rest is None or rest == '':
            following = skip(index + 1)
            if following < len(lines) and indent(lines[following]) > level:
                return block(following, indent(lines[following]))
            if following < len(lines) and indent(lines[following]) == level and lines[following][level:].startswith('- '):
                return sequence(following, level)
            return None, index + 1
        if rest in ('|', '|-'):
            return block_scalar(index + 1, level, rest)
        index += 1
        # A plain or single-quoted scalar may continue on deeper-indented lines (folded with one space).
        while (rest[:1] not in '"[{' and index < len(lines) and lines[index].strip() and
               indent(lines[index]) > level and (rest[:1] != "'" or not rest.endswith("'") or len(rest) == 1)):
            rest += ' ' + lines[index].strip()
            index += 1
        return scalar(rest), index

    def mapping(index, level):
        result = {}
        while True:
            index = skip(index)
            if index >= len(lines) or indent(lines[index]) < level:
                return result, index
            require(indent(lines[index]) == level, f'Bad indentation at line {index + 1}')
            content = lines[index][level:]
            if content.startswith('- '):
                return result, index
            match = key_pattern.match(content)
            require(match, f'Unsupported YAML line {index + 1}: {content}')
            key = scalar(match.group(1)) if match.group(1)[0] in '\'"' else match.group(1)
            require(key not in result, 'Duplicated key: ' + str(key))
            result[key], index = value_after(index, level, match.group(2))

    def sequence(index, level):
        items = []
        while True:
            index = skip(index)
            if index >= len(lines) or indent(lines[index]) != level or not lines[index][level:].startswith('-'):
                return items, index
            content = lines[index][level + 1:]
            stripped = content.lstrip(' ')
            if not stripped:
                following = skip(index + 1)
                value, index = block(following, indent(lines[following]))
            elif key_pattern.match(stripped):
                # A mapping item: re-indent its first key to the column of the item content.
                offset = level + 1 + len(content) - len(stripped)
                lines[index] = ' ' * offset + stripped
                value, index = mapping(index, offset)
            else:
                value, index = scalar(stripped), index + 1
            items.append(value)
    value, end = block(0, 0)
    require(skip(end) >= len(lines), f'Unparsed YAML from line {end + 1}')
    return value


# --- Delivery contract (local and preflight) -----------------------------------------------------------------

def api_checks(manifest, strict):
    """API-backed authentication of every pinned producer; locally a failure is reported, not raised."""
    import delivery_benchmark  # noqa: F401
    import retained_components as retained
    import rpcs3_core_component as rpcs3
    melonx = melonx_component(manifest)
    checks = {
        'base': lambda: authenticate_base(manifest),
        'rpcs3': lambda: rpcs3.core_run(rpcs3.pinned(rpcs3.load_pin(ROOT / manifest['components']['rpcs3']['pin']))),
        'melonx': lambda: melonx.producer('core'),
        'donor': lambda: donor_release(manifest['components']['donor']),
    }
    for key in engine_components(manifest):
        checks['engine-' + key] = lambda key=key: engine_authenticate(key, manifest)
    for kind in retained.NATIVES:
        checks[kind] = lambda kind=kind: native_origin(kind, manifest['components'][kind])
    for kind in retained.ARCHIVES:
        checks[kind] = lambda kind=kind: retained.archive_origin(kind, manifest['components'][kind])
    for group in TEST_GROUPS:
        if manifest['tests'][group]['mode'] == 'reuse':
            checks['tests-' + group] = lambda group=group: reuse_guard(group, manifest)

    def run_check(item):
        name, check = item
        try:
            return name, dict(result='authenticated', value=check()), None
        except Exception as error:  # noqa: BLE001 - every failure is reported with its reason
            return name, dict(result='pending' if 'pending' in str(error) else 'failed', reason=str(error)), error

    report = {}
    with ThreadPoolExecutor(max_workers=min(6, len(checks))) as pool:
        for name, outcome, error in pool.map(run_check, list(checks.items())):
            if error is not None and strict:
                raise error
            report[name] = outcome
    return report


def donor_release(spec, get=None):
    get = get or api
    release = get('releases/tags/' + spec['release'])
    assets = [a for a in release['assets'] if a['name'] == spec['asset']]
    require(len(assets) == 1 and assets[0]['size'] == spec['bytes'] and assets[0]['digest'] == 'sha256:' + spec['sha256'] and
            assets[0]['browser_download_url'] == spec['url'], 'The pinned donor release asset changed')
    return dict(release=spec['release'], asset=spec['asset'], bytes=spec['bytes'], sha256=spec['sha256'])


def contract(build=None, offline=False):
    """The delivery contract: the offline contract test, then the API-backed producer checks."""
    strict = in_ci()
    if strict:
        manifest = ci_manifest()
    else:
        builds = [build] if build else sorted(int(p.stem) for p in (ROOT / MANIFESTS).glob('*.json') if p.stem.isdecimal())
        require(builds, 'No delivery manifest')
        manifest = load_manifest(builds[-1])
    if CONTRACT_DIR.exists():
        shutil.rmtree(CONTRACT_DIR)
    CONTRACT_DIR.mkdir(parents=True)
    # As the delivered 610 preflight did: the source contract fails within a minute, before any macOS job.
    source = save('standard-host-contract.json', verify_source()) if strict else None
    process = subprocess.run(CONTRACT_TEST, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=1800)
    log = process.stdout
    (CONTRACT_DIR / 'contract.log').write_bytes(log)
    report = None if offline else api_checks(manifest, strict)
    record = dict(schema=1, build=manifest['build'], result='passed' if process.returncode == 0 else 'failed',
                  command=' '.join(CONTRACT_TEST), argv=list(CONTRACT_TEST), exitCode=process.returncode,
                  logSHA256=sha(log), execution=execution() if strict else None,
                  effectiveDigest=manifest['product'].get('effectiveDigest'),
                  manifestSHA256=manifest_sha(manifest['build']), manifestStatus=manifest['status'], api=report,
                  sourceContract=None if source is None else dict(result=source['result'],
                                                                   effectiveDigest=source['effective']['effectiveDigest']))
    (CONTRACT_DIR / 'contract.json').write_text(json.dumps(record, indent=2, default=str) + '\n')
    print(log.decode(errors='replace')[-6000:], flush=True)
    require(process.returncode == 0, 'The delivery contract failed')
    return record


# --- Receipt of a verified delivery (local) --------------------------------------------------------------------

def record(build, run, verification, api_directory, key_deleted=False, root=None):
    """docs/evidence/rewind<N>/delivery.json in the delivered 610 schema, from saved API metadata and the
    offline verification of the downloaded file (build-utils/verify_downloaded_delivery.py)."""
    require(not in_ci(), 'Delivery receipts are written locally after the downloaded file was verified')
    root = Path(root or ROOT)
    manifest = json.loads((root / manifest_path(build)).read_bytes())
    require(manifest['status'] == 'frozen', 'Only a frozen manifest is delivered')
    report = json.loads(Path(verification).read_bytes())
    require(report['result'] == 'passed-offline-checks' and report['build'] == build and
            report['execution']['run'] == run, 'The verification report is not a passed check of this run')
    api_directory = Path(api_directory)
    run_meta = json.loads((api_directory / 'run-attempt.json').read_bytes())
    jobs = json.loads((api_directory / 'jobs.json').read_bytes())
    jobs = jobs.get('jobs', jobs)
    require(run_meta['id'] == run and run_meta['path'] == WORKFLOW and run_meta['conclusion'] == 'success' and
            run_meta['head_sha'] == report['execution']['source'] and run_meta['head_branch'] == BRANCH,
            'The saved run metadata is not a successful standard delivery of this source')
    folder = root / f'docs/evidence/rewind{build}'
    folder.mkdir(parents=True, exist_ok=True)
    (folder / 'api').mkdir(exist_ok=True)
    # The report and the API metadata may already be where they are kept (719, 10 November 2026: the verifier had
    # written its report into the evidence folder and the copy onto itself stopped the record).
    def keep(source, destination):
        if Path(source).resolve() != destination.resolve():
            shutil.copy2(source, destination)
    for name in ('run-attempt.json', 'jobs.json', 'artifacts.json'):
        keep(api_directory / name, folder / 'api' / name)
    keep(verification, folder / f'download{build}-verification.json')
    # The signed image inventory of the delivered IPA is what authenticates this delivery as the base of a later
    # build (verify_base). It only exists inside the encrypted delivery: it is copied from the decrypted folder
    # into the evidence folder before the recipient key is deleted. A receipt without it (718, 10 November 2026:
    # four proof files) cannot be completed afterwards, so the receipt is not written without it.
    identity_path = folder / 'signed-payload-identity.json'
    require(identity_path.is_file(), 'Copy the decrypted receipts of the delivery (signed-payload-identity.json and the '
            'other JSON receipts) into ' + folder.relative_to(root).as_posix() + ' before recording and before deleting '
            'the recipient key: without the signed image inventory this delivery cannot be the base of a later build')
    identity = json.loads(identity_path.read_bytes())
    require(identity.get('build') == build and identity.get('ipaSha256') == report['ipa']['sha256'] and
            identity.get('ipaBytes') == report['ipa']['bytes'] and
            len(identity.get('images', {})) == report['binaryValidation']['nativeImageCount'],
            'The signed payload identity in the evidence folder is not the one of the verified IPA')
    by_name = {job['name']: job for job in jobs}
    require(set(by_name) == set(JOB_NAMES), 'The saved jobs are not the four standard jobs')
    product = manifest['product']
    receipt = dict(schema=1, build=build, version=report.get('version'), result='delivered-and-verified',
        deliveryType='private', recipe=dict(workflow=WORKFLOW, manifest=manifest_path(build),
                                            manifestSHA256=sha((root / manifest_path(build)).read_bytes())),
        execution=dict(source=report['execution']['source'], tree=report['execution']['tree'], run=run,
                       attempt=run_meta['run_attempt'], branch=BRANCH,
                       jobs={name: dict(id=job['id'], conclusion=job['conclusion'], started=job.get('started_at'),
                                        completed=job.get('completed_at')) for name, job in sorted(by_name.items())},
                       runConclusion=run_meta['conclusion'], startedUTC=run_meta.get('run_started_at'),
                       completedUTC=run_meta.get('updated_at')),
        baseline=dict(build=manifest['base']['build'], source=manifest['base']['source'],
                      ipaSHA256=manifest['base']['ipa']['sha256']),
        ipa=dict(name=f'RewindBox-{build}.ipa', producerName=report['ipa']['name'], bytes=report['ipa']['bytes'],
                 sha256=report['ipa']['sha256']),
        delta=dict(freezeCommit=product['freezeCommit'], effectiveDigest=product['effectiveDigest'],
                   reviewedCommits=[c['commit'] for c in product['reviewedCommits']],
                   sourceOnly=[dict(commit=c['commit'], targetBuild=c['targetBuild']) for c in product['sourceOnly']],
                   promotedCommits=[dict(commit=c['commit'], paths=len(c['paths']) if c.get('paths') else 'all')
                                    for c in product.get('promotedCommits', [])],
                   restoredPaths=len(product['restore'])),
        components={kind: dict(mode=spec['mode']) for kind, spec in manifest['components'].items()},
        verification=dict(result=report['result'], nativeImageCount=report['binaryValidation']['nativeImageCount'],
                          bundles=report['binaryValidation']['bundleCount'],
                          imagesChangedFromBase=report['binaryValidation']['imagesChangedFromBase'],
                          offlineValidators={v['name']: v['exitCode'] for v in report['validators']},
                          signerReceiptIPASHA256Matched=True, cryptographicSignatureVerificationPerformedOffline=False),
        testEvidence=dict(testsRun={g: manifest['tests'][g]['mode'] for g in TEST_GROUPS} | {'delivery-contract': 'fresh'},
                          testsExecutedInThisRun=[g for g in TEST_GROUPS if manifest['tests'][g]['mode'] == 'fresh'] +
                          ['delivery-contract'], deliveryContractJob=by_name['preflight']['id']),
        limits=dict(physicalDeviceTested=False, gameplayTested=False, fpsGainProven=False,
                    appleProvisioningVerified=False, directAppleInstallationReady=False),
        privateRecipientKeyDeletedAfterVerifiedDelivery=bool(key_deleted))
    receipt['proofFiles'] = {p.relative_to(folder).as_posix(): sha_file(p) for p in sorted(folder.rglob('*'))
                             if p.is_file() and p.name != 'delivery.json'}
    (folder / 'delivery.json').write_text(json.dumps(receipt, indent=1) + '\n')
    return dict(result='written', path=str((folder / 'delivery.json').relative_to(root)),
                proofFiles=len(receipt['proofFiles']))


# --- Command line ------------------------------------------------------------------------------------------------

CI_OPERATIONS = ('materialize', 'source-contract', 'baseline', 'tests', 'await-tests', 'donor', 'download-rpcs3',
                 'install-rpcs3', 'rpcs3-exports', 'embed-rpcs3-source', 'component-runs', 'dolphin', 'armsx2',
                 'authenticate-dolphin', 'authenticate-armsx2',
                 'download-libretro', 'libretro', 'download-melonx-dependencies', 'download-melonx', 'melonx-evidence',
                 'engines', 'engine-present', 'download-engine', 'verify-engine', 'embed-engine',
                 'prepare-engines', 'prepare-components', 'embed-engines', 'libretro-jit-helper',
                 'neoswap-host', 'package', 'embed', 'structure', 'seal', 'validate', 'diff-check',
                 'republish-prepare', 'republish')
LOCAL_OPERATIONS = ('freeze', 'trigger-paths', 'record')
OPERATIONS = CI_OPERATIONS + LOCAL_OPERATIONS + ('contract',)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('operation', choices=OPERATIONS)
    parser.add_argument('arguments', nargs='*')
    parser.add_argument('--dry-run', action='store_true')
    parser.add_argument('--offline', action='store_true')
    parser.add_argument('--message')
    parser.add_argument('--run', type=int)
    parser.add_argument('--verification', type=Path)
    parser.add_argument('--api', type=Path)
    parser.add_argument('--key-deleted', action='store_true')
    args = parser.parse_args(argv)
    operation, rest = args.operation, args.arguments
    if operation in LOCAL_OPERATIONS:
        require(not in_ci(), operation + ' is a local operation')
    if operation == 'freeze':
        result = freeze(int(rest[0]), dry_run=args.dry_run)
    elif operation == 'trigger-paths':
        result = trigger_paths(int(rest[0]), rest[1:], args.message)
    elif operation == 'record':
        result = record(int(rest[0]), args.run, args.verification, args.api, args.key_deleted)
    elif operation == 'contract':
        result = contract(int(rest[0]) if rest else None, offline=args.offline)
    elif operation == 'materialize':
        result = materialize()
    elif operation == 'source-contract':
        result = save('standard-host-contract.json', verify_source())
    elif operation == 'baseline':
        result = baseline()
    elif operation == 'tests':
        result = run_group(rest[0])
    elif operation == 'await-tests':
        result = await_tests()
    elif operation == 'donor':
        result = donor()
    elif operation in ('download-rpcs3', 'install-rpcs3', 'rpcs3-exports', 'embed-rpcs3-source'):
        result = rpcs3_operation(operation, Path(rest[0]) if rest else None)
    elif operation == 'component-runs':
        result = component_runs()
    elif operation in ('dolphin', 'armsx2'):
        result = native_operation(operation)
    elif operation in ('authenticate-dolphin', 'authenticate-armsx2'):
        result = native_operation(operation.removeprefix('authenticate-'), install=False)
    elif operation in ('download-libretro', 'download-melonx-dependencies'):
        result = archive_operation(operation.removeprefix('download-'))
    elif operation == 'libretro':
        result = libretro()
    elif operation in ('download-melonx', 'melonx-evidence'):
        result = melonx_operation(operation)
    elif operation in ('engines', 'engine-present', 'download-engine', 'verify-engine', 'embed-engine'):
        require(operation == 'engines' or rest, 'Missing engine component key')
        result = engine_operation(operation, rest[0] if rest else None, rest[1] if len(rest) > 1 else None)
        if operation == 'engine-present' and not result['present']:
            print(json.dumps(result, indent=2))
            return 1
    elif operation == 'prepare-engines':
        result = prepare_engines()
    elif operation == 'prepare-components':
        result = prepare_components()
    elif operation == 'embed-engines':
        require(rest, 'Missing application path')
        result = embed_engines(Path(rest[0]))
    elif operation == 'libretro-jit-helper':
        require(rest, 'Missing application path')
        result = save('standard-libretro-jit-helper.json', libretro_jit_helper_identity(Path(rest[0])))
    elif operation == 'neoswap-host':
        result = neoswap_host()
    elif operation == 'package':
        result = package()
    elif operation in ('embed', 'structure', 'validate'):
        require(rest, 'Missing application or IPA path')
        result = globals()[operation](Path(rest[0]))
    elif operation == 'seal':
        result = seal()
    elif operation == 'diff-check':
        result = diff_check()
    elif operation == 'republish-prepare':
        result = republish_prepare()
    else:
        result = republish()
    print(json.dumps(result, indent=2, default=str))
    if operation == 'freeze' and args.dry_run and not result['frozenWouldSucceed']:
        return 3
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
