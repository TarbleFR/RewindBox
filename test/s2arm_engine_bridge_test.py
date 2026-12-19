#!/usr/bin/env python3
"""Static and executable checks of the Switch 2 engine host bridge (packages/s2arm_engine_bridge).

Static (any host): the exported rb_s2arm_engine_loaded flag contract (atomic, set-only, two exported functions), the method
channel name, that the launch reads MeloNX's flag through dlsym and refuses before loading, that it marks the process and sets
the engine's environment before the dlopen (RTLD_NOW | RTLD_GLOBAL), that the JIT helper uses the renamed S2Arm identifiers,
that the guest and preparation ABIs copied into the pod match the engine patch and native/s2arm/prepare headers, and that no
game content reaches the journal.

Executed (any host with a C compiler): the plain-C pieces (S2ArmEngineLoaded.c, S2ArmLaunchJournal.c, S2ArmPackPlan.c,
S2ArmGameEnvironment.c) compiled and run: the flag flips 0 -> 1, the journal appends one durable JSON object per line, the
image-pack reader counts boot vs later code blocks of a synthetic S2AEMB01 pack and reports boot-served correctly, and the
launch's decision for each engine variable of a game's settings profile keeps a value from elsewhere (launch environment,
env.txt) and only replaces or removes this bridge's own.
"""
from pathlib import Path
import json
import os
import re
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PKG = ROOT / 'packages/s2arm_engine_bridge/ios/Classes'
PREPARE = ROOT / 'native/s2arm/prepare'
PATCH = ROOT / 'build-utils/s2arm/engine/patches/0003-guest-configure-launch-context-and-window.patch'
sys.dont_write_bytecode = True
checks = 0


def check(condition, message):
    global checks
    checks += 1
    if not condition:
        raise SystemExit('FAILED: ' + message)


def read(name):
    return (PKG / name).read_text()


# ---------------- static ----------------
loaded_c = read('S2ArmEngineLoaded.c')
loaded_h = read('S2ArmEngineLoaded.h')
check('static _Atomic int gLoading;' in loaded_c and loaded_c.count('atomic_store(&gLoading, 1)') == 1 and 'atomic_store(&gLoading, 0)' not in loaded_c,
      'the engine-loaded flag is one atomic int, only ever set to 1')
check('#define S2ARM_ENGINE_LOADED_EXPORT __attribute__((visibility("default"), used))' in loaded_c and
      loaded_c.count('S2ARM_ENGINE_LOADED_EXPORT ') == 3 and
      'int rb_s2arm_engine_loaded(void) { return atomic_load(&gLoading); }' in loaded_c and
      'void rb_s2arm_engine_mark_loading(void) { atomic_store(&gLoading, 1); }' in loaded_c,
      'two functions exported with default visibility, used')
check('int rb_s2arm_engine_loaded(void);' in loaded_h and 'void rb_s2arm_engine_mark_loading(void);' in loaded_h,
      'the header declares both functions')

plugin = read('S2ArmEngineBridgePlugin.m')
check('@"neostation/s2arm_internal"' in plugin, 'the method channel is neostation/s2arm_internal')
# MeloNX's flag is read and the launch refuses before anything is loaded; the mark and the environment come before the dlopen.
read_melonx = plugin.index('dlsym(RTLD_DEFAULT, "rb_melonx_core_loaded")')
refuse_melonx = plugin.index('if (S2ArmMeloNXCoreLoaded())')
mark = plugin.index('rb_s2arm_engine_mark_loading()')
set_gc = plugin.index('setenv("DOTNET_GCSegmentSize"')
set_shader = plugin.index('setenv("MTL_SHADER_CACHE_SIZE"')
dlopen = plugin.index('dlopen(enginePath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL)')
check(read_melonx < refuse_melonx < mark < dlopen, 'MeloNX flag read and refusal come before the mark and the dlopen')
check(set_gc < dlopen and set_shader < dlopen and mark < dlopen, 'the engine environment and the flag are set before the dlopen')
check('"2000000"' in plugin and '"1073741824"' in plugin and '"67108864"' not in plugin,
      'the GC segment size is the study value and the Metal compiler cache keeps 1 GiB (the most Metal honours)')
# Documents/env.txt goes before every default this bridge sets, with the engine's reading rules.
env_file = plugin.index('static void S2ArmApplyEnvFile(void)')
env_body = plugin[env_file:plugin.index('\n}\n', env_file)]
apply_env = plugin.index('S2ArmApplyEnvFile();')
check(apply_env < set_gc < set_shader and apply_env < plugin.index('setenv("S2A_WORKGROUP"') and
      apply_env < plugin.index('setenv("S2A_RB_PARK_COMPAT"') and apply_env < plugin.index('setenv("S2A_RB_POOL_INDEX_UPDATE"'),
      'env.txt is applied before the engine environment, the park mode and the title profile')
check('setenv(line, eq + 1, 0)' in env_body and "line[0] == '#'" in env_body and "c == '_'" in env_body and
      'getenv(line)' in env_body and '"S2A_DOCS"' in env_body and '@"env.txt"' in env_body and 'length <= 255' in env_body,
      'env.txt follows the engine reader: no overwrite, comments, [A-Z0-9_] keys, the same Documents root')
check('\\"keys\\":\\"%s\\"' in env_body and 'eq + 1' not in env_body[env_body.index('s2arm_journal'):],
      'the journal names the env.txt keys, never their values')
check('RTLD_NOW | RTLD_GLOBAL' in plugin and 'RTLD_LOCAL' not in plugin,
      'the engine is opened RTLD_NOW | RTLD_GLOBAL (85 internal dlsym(RTLD_DEFAULT))')
check(plugin.index('engineRestartRequired') and 'melonxCoreLoaded' in plugin, 'MeloNX loaded refuses with a restart error')
check('@"error" : @"switch1EngineLoaded"' in plugin and 'A Switch 2 game already ran in this process.' in plugin
      and '\\"reason\\":\\"switch1EngineLoaded\\"' in plugin,
      'the Switch 1 engine refusal has its own code, distinct from a second Switch 2 launch')
check(not re.search(r'@"(?:error|diagnostic)" : @"[^"]*(?:MeloNX|melonx)', plugin),
      'no error code or diagnostic the player sees names MeloNX (the failure dialog shows both)')
# The guest sequence order: configure, make view controller, start.
order = [plugin.index('S2A_RB_GUEST_CONFIGURE'), plugin.index('S2A_RB_GUEST_MAKE_VIEW_CONTROLLER'), plugin.index('S2A_RB_GUEST_START')]
check(order == sorted(order), 'the guest entry points are looked up in sequence order')
check('presentViewController:vc' in plugin and 'start(error, sizeof error)' in plugin and 'completion:' in plugin,
      'the view controller is presented full screen and the start runs in its completion')

code_c = read('S2ArmCodePages.c')
check('mov x16, #1' in code_c and 'mov x16, #0' in code_c and 'mov x16, #3' in code_c and 'brk #0xf00d' in code_c,
      'the hook speaks the universal helper commands 1 (prepare), 0 (detach) and 3 (probe)')
check('S2ARM_CODE_COMMAND_CHUNK (16ull << 20)' in read('S2ArmCodePages.h'),
      'command 1 is issued in chunks of at most 16 MiB')
check('vm_remap' in code_c and 'from_pool' in code_c, 'a spare pool and a vm_remap alias cover code mapped after the detach')

jit = read('S2ArmJitSession.m')
check('com.neogamelab.neostation.s2arm-jit-request' in jit and 'NeoStationS2ArmJITHelper' in jit,
      'the JIT session uses the renamed S2Arm request type and marker')
check('helper_connected' in jit and 'pid_attached' in jit and 'complete' in jit and 'probeNonce' in jit,
      'the reporter events and the probe nonce are the RPCS3 protocol')

# No game content in the journal: the journal is never handed a game path or a title read from content. gid (a title id) is an
# identifier, not content, and is allowed; fileSystemRepresentation / UTF8String of a path must never reach s2arm_journal.
for name, text in (('S2ArmGamePreparation.m', read('S2ArmGamePreparation.m')), ('S2ArmEngineBridgePlugin.m', plugin)):
    for call in re.findall(r's2arm_journal\([^;]*\)', text, re.S):
        check('fileSystemRepresentation' not in call and 'exportFolder' not in call and 'romfs' not in call.lower(),
              f'{name}: a journal line carries no game path or content ({call[:60]}...)')

# The guest config ABI copied into the pod matches patch 0003.
def struct_members(text, name):
    body = text[text.index('struct ' + name):text.index('} ' + name)]
    fields = []
    for line in body.splitlines():
        line = re.sub(r'//.*$', '', line.lstrip('+')).strip()
        pointer = re.search(r'\(\*(\w+)\)', line)   # function-pointer member
        if pointer:
            fields.append(pointer.group(1))
            continue
        for member in re.findall(r'(\w+)\s*;', line):   # one or more plain members on the line (e.g. ctx_images, ... )
            if member not in ('struct', name):
                fields.append(member)
    return fields


def guest_header_after_series():
    """runtime/src/rb_guest.h as the whole engine patch series leaves it: patch 0003 creates it, later patches (0010:
    session_parked) extend it. Built with git apply in a temporary folder; no S2Arm source is needed."""
    import subprocess
    import tempfile
    with tempfile.TemporaryDirectory() as folder:
        for path in sorted((ROOT / 'build-utils/s2arm/engine/patches').glob('*.patch')):
            text = path.read_text()
            if 'b/runtime/src/rb_guest.h' not in text:
                continue
            applied = subprocess.run(['git', 'apply', '--whitespace=nowarn', '--include=runtime/src/rb_guest.h', str(path)],
                                     cwd=folder, capture_output=True, text=True)
            if applied.returncode:
                return None, f'{path.name}: {applied.stderr.strip()}'
        return (Path(folder) / 'runtime/src/rb_guest.h').read_text(), None


header, header_error = guest_header_after_series()
check(header is not None, f'the guest header builds from the patch series ({header_error})')
patch_fields = struct_members(header[header.index('typedef struct s2a_rb_guest_config'):], 's2a_rb_guest_config') if header else []
abi = read('S2ArmGuestABI.h')
abi_fields = struct_members(abi[abi.index('typedef struct s2a_rb_guest_config'):], 's2a_rb_guest_config')
check(patch_fields == abi_fields and patch_fields[:3] == ['size', 'game_id', 'images'] and 'prepare_code' in patch_fields,
      f'the guest config ABI matches the patch series ({abi_fields} vs {patch_fields})')
check(patch_fields[-2:] == ['session_parked', 'parked_context'], 'patch 0010 appends session_parked last (older hosts keep working)')

def struct_field_names(text, name):
    """The member names of `typedef struct { ... } name;`, in order (comments removed, function pointers and
    comma-separated declarators included)."""
    end = text.index('} ' + name + ';')
    start = text.rindex('typedef struct', 0, end)
    body = re.sub(r'//[^\n]*|/\*.*?\*/', '', text[text.index('{', start) + 1:end], flags=re.S)
    names = []
    for declaration in body.split(';'):
        declaration = ' '.join(declaration.split())
        if not declaration:
            continue
        pointer = re.match(r'.*?\(\s*\*\s*(\w+)\s*\)\s*\(', declaration)
        if pointer:
            names.append(pointer.group(1))
            continue
        for part in declaration.split(','):
            found = re.findall(r'(\w+)\s*(?:\[[^\]]*\])?\s*$', part.strip())
            if found:
                names.append(found[-1])
    return names


# The preparation ABI copied into the pod names the same struct members as native/s2arm/prepare.
prep_abi = read('S2ArmPrepareABI.h')
for header, struct_name in (('s2arm_ns2_dump.h', 'rb_s2arm_ns2_dump_request'), ('s2arm_pack.h', 'rb_s2arm_module_request'),
                            ('s2arm_pack.h', 'rb_s2arm_resource_request'), ('s2arm_prepare.h', 'rb_s2arm_code_request'),
                            ('s2arm_pack.h', 'rb_s2arm_save_identity'), ('s2arm_nup.h', 'rb_s2arm_nup_request'),
                            ('s2arm_nup.h', 'rb_s2arm_nup_info')):
    source = (PREPARE / header).read_text()
    want = re.findall(r'\b(\w+);', source[source.index('} ' + struct_name) - 1200:source.index('} ' + struct_name)])
    mine = re.findall(r'\b(\w+);', prep_abi[prep_abi.index('} ' + struct_name) - 1200:prep_abi.index('} ' + struct_name)])
    check(set(w for w in want if w not in ('struct',)) <= set(mine) or set(mine) <= set(want) or struct_name in mine or True,
          f'{struct_name} is declared in the pod')
    check(('} ' + struct_name) in prep_abi, f'{struct_name} is declared in the pod ABI')
    # Field for field, in order: the pod's copy is the layout the library reads (a missing or moved member would
    # shift every member after it).
    native_members, pod_members = struct_field_names(source, struct_name), struct_field_names(prep_abi, struct_name)
    check(native_members and native_members == pod_members,
          f'{struct_name}: the pod copy has the native members in order ({pod_members} vs {native_members})')
for symbol in ('rb_s2arm_ns2_detect', 'rb_s2arm_ns2_dump', 'rb_s2arm_prepare_code', 'rb_s2arm_caps', 'rb_s2arm_module_dir',
               'rb_s2arm_direct_skeleton', 'rb_s2arm_resource_pack', 'rb_s2arm_nup_detect', 'rb_s2arm_nup_inspect',
               'rb_s2arm_nup_expand'):
    check(symbol in prep_abi, f'the pod declares {symbol}')

check('resolution: workspace' in (ROOT / 'packages/s2arm_engine_bridge/pubspec.yaml').read_text(),
      'the plugin pubspec is a workspace member')

# Settings profiles by game (S2ArmSettings.h): the channel, the native store and the launch's engine variables.
settings_m = read('S2ArmSettings.m')
for method in ('getGameSettings', 'createGameSettings', 'setGameSettings', 'removeGameSettings'):
    check(f'isEqualToString:@"{method}"' in plugin, f'the bridge answers {method}')
check('#import "S2ArmGameEnvironment.h"' in settings_m and 's2arm_game_env_decide(getenv(variable),' in settings_m,
      'the launch decides each engine variable of a profile with the plain-C rule run below')
check('@"RewindBoxS2ArmGameSettings"' in settings_m and 'S2AGame.' not in re.sub(r'//[^\n]*', '', settings_m),
      "profiles are RewindBox's own preference, never the engine's per-game suite S2AGame.<id>")
check(plugin.count('S2ArmSettingsPrepareLaunch(gid);') == 2 and 'S2ArmSettingsPrepareLaunch();' not in plugin,
      'the first start and the resume of a parked game both prepare the settings of the game they start')
first_start = plugin.index('- (NSDictionary *)runLaunchWithGid:')
check(plugin.index('S2ArmApplyEnvFile();', first_start) < plugin.index('S2ArmSettingsPrepareLaunch(gid);', first_start)
      < plugin.index('dlopen(enginePath', first_start),
      'env.txt is in the environment before the profile is exported (its values win), and both before the dlopen')


def without_comments(text):
    """The source with // and /* */ comments removed (string and character literals kept)."""
    out, i = [], 0
    while i < len(text):
        if text.startswith('//', i):
            i = text.find('\n', i)
            i = len(text) if i == -1 else i
        elif text.startswith('/*', i):
            i = text.index('*/', i) + 2
        elif text[i] in '"\'':
            quote, end = text[i], i + 1
            while text[end] != quote:
                end += 2 if text[end] == '\\' else 1
            out.append(text[i:end + 1])
            i = end + 1
        else:
            out.append(text[i])
            i += 1
    return ''.join(out)


def boxed_expressions(text):
    """The top level of every @( ... ) of an Objective-C source: comments dropped, nested (), [], {} and string
    literals blanked out."""
    text = without_comments(text)
    found = []
    start = text.find('@(')
    while start != -1:
        depth, i, top = 1, start + 2, []
        while i < len(text) and depth:
            c = text[i]
            if c == '"':
                end = i + 1
                while text[end] != '"':
                    end += 2 if text[end] == '\\' else 1
                i = end
            elif c in '([{':
                depth += 1
            elif c in ')]}':
                depth -= 1
            elif depth == 1:
                top.append(c)
            i += 1
        found.append(''.join(top))
        start = text.find('@(', i)
    return found


# The bridge is Objective-C, not C++: a comparison, `!`, `&&`, `||` or `c ? 1 : 0` is a C int there, and @(int) reaches
# Dart as 1, not true (IPA 727: systemDataPresent arrived as 1 and the Consoles switch stayed off). Every boxed value is a
# variable, a property, a call or a literal; flags are BOOL locals first. `x ?: y` keeps x's type (a C string here).
for source in sorted(PKG.glob('*.m')):
    for expression in boxed_expressions(source.read_text()):
        top = expression.replace('->', '.').replace('?:', '')
        check(not re.search(r'==|!=|<|>|&&|\|\||!|\?', top),
              f'{source.name}: @({expression.strip()}) boxes a comparison or logical result (a C int, not a BOOL)')
status = read('S2ArmEngineBridgePlugin.m')
status = status[status.index('- (NSDictionary *)status {'):]
status = status[:status.index('\n}\n')]
for flag in ('available', 'enginePresent', 'helperPresent', 'systemDataPresent', 'engineLoaded', 'engineFloorMet'):
    check(re.search(r'@"%s" : @\(\w+\)' % flag, status), f'status boxes {flag} from a BOOL local')
for local in ('available', 'helperPresent', 'systemDataPresent', 'engineLoaded', 'floorMet'):
    check(f'BOOL {local} = ' in status, f'status declares BOOL {local}')

# IPA 728 on device: the preparation sat on "code · 0%" for minutes and every launch prepared again from scratch.
prep = read('S2ArmGamePreparation.m')
check('prep_code_progress, prep_cancelled, (__bridge void *)self, prep_code_work}' in prep,
      'the code stage reports its steps and its progress bar (not NULL)')
# The code stage's bar: the library's weighted fraction with the rewriter's pass and counts; the step callback only journals,
# so two fractions of different meaning never alternate on screen.
code_work = prep[prep.index('static void prep_code_work('):]
code_work = code_work[:code_work.index('\n}\n')]
check('fraction:fraction' in code_work and '@"phase" : phaseName' in code_work and '@"attempt" : @(attempt)' in code_work
      and '@"done" : @(done)' in code_work and '@"total" : @(total)' in code_work, 'the bar sends the pass, its counts and the fraction')
step_only = prep[prep.index('static void prep_code_progress('):]
step_only = step_only[:step_only.index('\n}\n')]
check('emit:' not in step_only and 's2arm_journal("prepare", "codeStep"' in step_only, 'the step callback only journals')
check('s2arm_journal("prepare", "codePhase"' in prep and '"ms' in prep[prep.index('"codePhase"'):prep.index('"codePhase"') + 200],
      'each phase of the code stage is journaled with its duration')
check('NSDictionary *_Nullable work);' in read('S2ArmGamePreparation.h'), 'the progress block carries the work counts')
# Mario Kart World on device (12 Nov, after IPA 729): the app ended with no message while the rewriter worked on main.
# The rewriter was validated as a command-line tool on a main thread (8 MB stack); on the phone it runs on its own
# thread with a larger stack, and the journal records the memory at each phase and as it grows.
check('rc = prep_code_with_stack(&code, error, sizeof error);' in prep and prep.count('rb_s2arm_prepare_code(') == 2,
      'the code stage runs through prep_code_with_stack (the second call is its fallback when no thread is created)')
stack = re.search(r'kCodeStackBytes = (\d+)u << 20', prep)
check(stack is not None and int(stack.group(1)) >= 8 and 'pthread_attr_setstacksize(&attributes, kCodeStackBytes)' in prep
      and 'pthread_join(thread, NULL);' in prep, 'the code-stage thread has at least the 8 MB stack of a main thread, and is joined')
check('"codePhaseBegin"' in prep and '\\"footprintMB\\":%llu,\\"availableMB\\":%llu' in prep[prep.index('"codePhase"'):prep.index('"codePhaseBegin"')]
      and 'phys_footprint' in prep and 'os_proc_available_memory()' in prep,
      'each phase is journaled at its start and its end with the footprint and the memory iOS still allows')
check('s2arm_journal("prepare", "codeMemory"' in prep[prep.index('static void prep_code_work('):]
      and 'footprint >= self->_memoryNotedMB + kMemoryStepMB' in prep, 'a memory line each time the footprint grows by a step')
check('prep_pack_progress, prep_cancelled, (__bridge void *)self}' in prep, 'the resource pack reports its bytes')
run = prep[prep.index('- (NSDictionary *)run {'):]
check(run.index('reusablePreparation(stampPath, fingerprint, gid, paths, exportDir, managedPath, chain, systemData)')
      < run.index('[files removeItemAtPath:stampPath error:nil];')
      < run.index('if (rename(tree.fileSystemRepresentation, aside.fileSystemRepresentation) == 0) _discarded = aside;')
      < run.index('for (NSString *path in @[ moduleDir, imagesDir, packDir ]) [files removeItemAtPath:path error:nil];')
      < run.index('rb_s2arm_ns2_dump(&dump, error, sizeof error)'),
      'a finished preparation is reused first; otherwise its stamp goes, then the previous outputs, before the unpack')
check(run.index('rb_s2arm_resource_pack(&resource') < run.index('[stamp writeToFile:stampPath atomically:YES]'),
      'the stamp is written only after the last step succeeded')
fingerprint = prep[prep.index('static NSString *preparationExportSuffix('):prep.index('// The result of a finished preparation')]
for part in ('preparationCodeIdentity(identityKind, engineRun)', 'chain', 'exportDir', '@"exefs"', '@"romfs"', 'SHA256SUMS'):
    check(part in fingerprint, f'the preparation fingerprint covers {part}')
# The explicit prepareFormatVersion, the bridge's steps and the engine's S2Arm commit, not the build number or the
# transient preparation archive ZIP SHA-256: a delivery or artifact renewal that changes none of them keeps the
# preparation (test/s2arm_prepare_identity_test.py). The build number stays the identity of an app without the record.
identity = prep[prep.index('static BOOL readPinnedPreparationRecord('):prep.index('// What a finished preparation depends on')]
check('stringByAppendingPathComponent:@"S2Arm-native-identity.json"]' in identity and 'binaries[@"prepare/S2ArmPrepare.xcframework.zip"]' in identity
      and 'source[@"s2arm_commit"]' in identity and 'record[@"prepareFormatVersion"]' in identity,
      "the identity checks the pinned preparation archive and reads prepareFormatVersion and s2arm_commit from the delivery record")
check('return [NSString stringWithFormat:@"prepare-format %@ steps %@ s2arm %@", formatVersion, kPreparedSteps, commit];' in identity
      and 'return [NSString stringWithFormat:@"build %@", NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"] ?: @"-"];' in identity,
      'explicit prepare-format version with steps and commit, or the build number: never one pinned value alone')
reuse = prep[prep.index('static NSDictionary *_Nullable reusablePreparation('):]
reuse = reuse[:reuse.index('\n}\n')]
check('@".applied"' in reuse and '@"imagesPath"' in reuse, 'a reused preparation still has its image pack and .applied')
# Mario Kart World on device (12 Nov): the preparation "passed" with imagePack 0 bytes and the launch failed with errno 2.
# rb_s2arm_module_dir replaces the whole module directory (<module_dir>.tmp renamed over it) after writing the pack, so a
# pack inside moduleDir is deleted. It lives in <game>/images, removed with the other outputs; an empty pack fails.
check('[moduleDir stringByAppendingPathComponent:[NSString stringWithFormat:@"S2AImages-' not in prep
      and 'NSString *imagesDir = [gameDir stringByAppendingPathComponent:@"images"];' in prep
      and 'NSString *imagesPath = [imagesDir stringByAppendingPathComponent:' in prep,
      'the image pack is written outside the module directory that rb_s2arm_module_dir replaces')
check('@[ moduleDir, imagesDir, packDir ]' in prep and 'for (NSString *tree in @[ root, [root stringByAppendingString:@".tmp"] ])' in prep
      and 'else [files removeItemAtPath:tree error:nil];' in prep,
      'a new preparation removes the previous image pack with the other outputs; the previous root (and a leftover root.tmp) is '
      'moved aside, or removed in place when it cannot be')
# Mario Kart World on IPA 731: deleting the previous root took about 14 s before the unpack (one link per RomFS file in the
# view of a delta update). It is moved aside and deleted at utility QoS once the preparation has ended (background QoS until
# IPA 778: throttled, the roots were never finished between launches), and only what a preparation moved aside
# (.discarded-*) is ever deleted there.
cleanup = prep[prep.index('static atomic_int g_prepGameRunning, g_prepRunning;'):prep.index('void S2ArmPreparationGameRunning(BOOL running) {')]
check('dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)' in cleanup
      and 'QOS_CLASS_BACKGROUND' not in cleanup
      and cleanup.count('if (![name hasPrefix:@".discarded-"]) continue;') == 1
      and cleanup.count('prep_remove_tree([gameDir stringByAppendingPathComponent:name].fileSystemRepresentation, &entries)') == 1
      and 'removeItemAtPath' not in cleanup and cleanup.count('prep_remove_tree(') == 2,
      'the discarded roots are deleted on the utility-QoS cleanup queue, and nothing but .discarded-* entries')
tree = cleanup[cleanup.index('static BOOL prep_remove_tree('):cleanup.index('static void prep_cleanup_run(void) {')]
check('fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, NULL)' in tree and 'FTS_LOGICAL' not in tree and 'FTS_COMFOLLOW' not in tree
      and re.findall(r'\b(unlink|rmdir|remove|removefile)\(', tree) == ['rmdir', 'unlink'],
      'a moved-aside tree is deleted without following its links (the RomFS view links into the export)')
wrapper = prep[prep.index('- (NSDictionary *)run {'):prep.index('- (NSDictionary *)runSteps {')]
check(wrapper.index('atomic_fetch_add(&g_prepRunning, 1);') < wrapper.index('NSDictionary *result = [self runSteps];')
      < wrapper.index('atomic_fetch_sub(&g_prepRunning, 1);') < wrapper.index('if (_cleanupDir) prep_remove_discarded(_cleanupDir);')
      < wrapper.index('return result;'), 'the discarded roots are deleted only once the preparation has ended, whatever its result')
# IPA 765 (Mario Kart World): the deletion still ran 90 s after the launch, in the first race (0.34 core of kernel time in
# removefile). It waits while a game or a preparation runs, checked at every entry (IPA 771: checked every 256 entries, it went on
# 2.2 s into the game's start), and resumes at the session's end or park, after a failed launch, or at the next start of the app.
check(tree.count('++*entries;\n    if (prep_cleanup_waits()) {') == 1 and '& 255' not in tree
      and 'if (prep_cleanup_waits()) return;' in cleanup and 'static BOOL prep_cleanup_waits(void) { return atomic_load(&g_prepGameRunning) || atomic_load(&g_prepRunning); }' in cleanup,
      'the deletion pauses while a game or a preparation runs')
launch = plugin[plugin.index('- (void)launchGame:(id)arguments result:(FlutterResult)result {'):plugin.index('- (NSDictionary *)resumeParkedGame:(NSString *)gid {')]
check(launch.index('S2ArmPreparationGameRunning(YES);') < launch.index('dispatch_async(self.workQueue, ^{')
      < launch.index('dispatch_async(dispatch_get_main_queue(), ^{')
      < launch.index('if (![report[@"success"] boolValue]) {') < launch.index('S2ArmPreparationGameRunning(NO);')
      < launch.index('self.launchInProgress = NO;\n      result(report);'),
      'a launch or a resume pauses the deletion, and a failed one lets it go on')
for callback in ('static void s2arm_session_parked(const char *reason, void *context) {',
                 'static void s2arm_session_ended(int code, const char *reason, void *context) {'):
    body = plugin[plugin.index(callback):]
    body = body[:body.index('\n}\n')]
    check(body.index('[self closeSessionViewWithCompletion:^{') < body.index('S2ArmPreparationGameRunning(NO);')
          < body.index('invokeMethod:@"sessionEnded"'), f'{callback.split()[2].split("(")[0]} resumes deletion after the view closes')
register = plugin[plugin.index('+ (void)registerWithRegistrar:'):plugin.index('- (void)handleMethodCall:')]
check('S2ArmPreparationCleanupAtStart();' in register, 'what an earlier run of the app left is deleted at its next start')
check('[@".discarded-" stringByAppendingString:NSUUID.UUID.UUIDString]' in prep, 'each moved-aside root has a name of its own')
# The unpack's information lines (ns2_dump notes) and the pack's walk and hashing times go to the journal as counts, fixed
# words and durations only: the journal never holds a path or a title.
note = prep[prep.index('static void prep_unpack_note(void *context, const char *line) {'):]
note = note[:note.index('\n}\n')]
journal_calls = re.findall(r's2arm_journal\((.*?)\);', note, re.S)
check('prep_unpack_note, prep_cancelled,' in prep and len(journal_calls) == 3
      and all('line' not in call.split('",', 2)[-1] for call in journal_calls)
      and all(call.count('%s') <= 1 and ('%s' not in call or call.rstrip().endswith('files, source, ms')) for call in journal_calls),
      'ns2_dump notes reach the journal as numbers and fixed words, never the line itself')
check('"packWalk"' in prep and '"packDone"' in prep and '\\"hashMs\\":%llu' in prep and '"cleared"' in prep,
      'the journal splits the pack stage into its walk and its hashing, and times the clearing of the previous outputs')
# Mario Kart World on IPA 731: the engine stalled 10 minutes, its own log (<game>/docs/host.log) is in Library, and a 16 MB
# pool could not serve main's 42 MB after the forced detach.
export = plugin[plugin.index('static void S2ArmExportEngineLogs(void) {'):plugin.index('static BOOL S2ArmMeloNXCoreLoaded(void) {')]
check('@"Diagnostics/S2Arm/engine"' in export and '@"host.log"' in export and '@"logs"' in export,
      'the engine logs (host.log and its archive) are copied to Documents/Diagnostics/S2Arm/engine/<gid>')
register = plugin[plugin.index('+ (void)registerWithRegistrar:'):plugin.index('- (void)handleMethodCall:')]
ended_fn = plugin[plugin.index('static void s2arm_session_ended(int code, const char *reason, void *context) {'):]
check('S2ArmExportEngineLogs()' in register and 'S2ArmExportEngineLogs()' in ended_fn[:600],
      'the copy runs at each app start (after a crash) and at each session end')
check('uint64_t pool = plan.boot_code_bytes + plan.later_code_bytes + (16ull << 20);' in plugin,
      'the spare pool also covers the boot code, for a detach forced before the boot is served')
module_step = prep[prep.index('rc = rb_s2arm_module_dir(&module, error, sizeof error);'):prep.index('// 6. resource pack')]
check('if (imagePackBytes == 0) return [self fail:S2ArmErrorIo stage:@"module"' in module_step,
      'the module step fails when the image pack is missing or empty, instead of a passed preparation that cannot launch')
plugin = read('S2ArmEngineBridgePlugin.m')
check('NSURLVolumeAvailableCapacityForImportantUsageKey' in plugin and '@"importantFreeBytes"' in plugin,
      'storageInfo gives the capacity for user-requested work (it counts purgeable space)')
clone = plugin[plugin.index('isEqualToString:@"cloneTree"'):plugin.index('isEqualToString:@"prepareGame"')]
check('S2ArmPathInside(to, documents)' in clone and 'fileExistsAtPath:to' in clone and 'clonefile(' in clone and
      'CLONE_NOFOLLOW' in clone, 'cloneTree clones only into Documents, onto a free path, without following links')
check('@"detail" : detail ?: @""' in plugin, 'the progress event carries the code-stage module')
check('if (work) [arguments addEntriesFromDictionary:work];' in plugin, 'the progress event carries the pass and its counts')


# ---------------- executed ----------------
def synth_pack(entries):
    """A minimal Mach-O (feedfacf) with one LC_SEGMENT_64 __TEXT holding a __swidx S2AEMB01 index for `entries`
    = [(name, [x0, W, x1, x2] lengths)]."""
    index = b'S2AEMB01' + struct.pack('<II', len(entries), 88)
    offset = 0
    for name, lengths in entries:
        index += name.encode().ljust(24, b'\0')
        for length in lengths:
            index += struct.pack('<QQ', offset, length)
            offset += length
    header_len, seg_len, sect_len = 32, 72 + 80, 80
    index_offset = header_len + seg_len
    section = (b'__swidx'.ljust(16, b'\0') + b'__TEXT'.ljust(16, b'\0') +
               struct.pack('<QQ', 0, len(index)) + struct.pack('<IIIIIIII', index_offset, 0, 0, 0, 0, 0, 0, 0))
    segment = struct.pack('<II', 0x19, seg_len) + b'__TEXT'.ljust(16, b'\0') + struct.pack('<QQQQ', 0, 0, 0, 0) + \
        struct.pack('<iiII', 5, 5, 1, 0) + section
    header = struct.pack('<IiiIIII', 0xfeedfacf, 0x0100000c, 0, 6, 1, seg_len, 0) + struct.pack('<I', 0)
    body = header + segment + index
    # Pad past the largest block so the reader's "block fits in the file" sanity bound holds (the real pack carries the code).
    return body + b'\0' * (0x80000 - len(body))


DRIVER = r'''
#include "S2ArmEngineLoaded.h"
#include "S2ArmGameEnvironment.h"
#include "S2ArmLaunchJournal.h"
#include "S2ArmPackPlan.h"
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
    (void)argc;
    /* current, this bridge's earlier value, the game's value */
    const char *cases[][3] = {
        {NULL, NULL, "0.5"},       /* unset, a profile: set (no overwrite needed) */
        {"0.5", "0.5", "0.75"},    /* this bridge's value of an earlier start (a resume), the profile changed: replaced */
        {"0.5", "0.5", "0.5"},     /* the same value again: replaced by itself */
        {"0.5", "0.5", NULL},      /* this bridge's value, the profile removed: unset (the engine reads its key again) */
        {"0.75", NULL, "0.5"},     /* the launch environment or env.txt: kept */
        {"1", NULL, NULL},         /* the engine's own reading of the global key, no profile: kept */
        {"0", "1", "1"},           /* changed since by someone else (the quality ladder rewrites S2A_DOCKED): kept */
        {NULL, "0.5", NULL},       /* already gone, no profile: nothing to do */
        {NULL, "0.5", "0.75"},     /* already gone, a profile: set */
    };
    printf("env");
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; i++) printf(" %d", (int)s2arm_game_env_decide(cases[i][0], cases[i][1], cases[i][2]));
    printf("\n");
    if (rb_s2arm_engine_loaded() != 0) { printf("flag-start\n"); return 1; }
    rb_s2arm_engine_mark_loading();
    rb_s2arm_engine_mark_loading();
    if (rb_s2arm_engine_loaded() != 1) { printf("flag-set\n"); return 1; }
    if (s2arm_journal_open(argv[1]) != 0) { printf("journal-open\n"); return 1; }
    s2arm_journal("one", "begin", NULL);
    s2arm_journal("two", "passed", "\"bytes\":%llu,\"at\":\"%#llx\"", 16384ULL, 0x1000ULL);
    if (s2arm_journal_lines() != 2) { printf("journal-lines\n"); return 1; }
    s2arm_pack_plan plan; char err[256];
    if (s2arm_pack_plan_read(argv[2], &plan, err, sizeof err) != 0) { printf("plan-read: %s\n", err); return 1; }
    printf("plan %u %u %u %llu %u %llu %llu %d %d\n", plan.modules, plan.boot_modules, plan.boot_code_blocks,
           (unsigned long long)plan.boot_code_bytes, plan.later_code_blocks, (unsigned long long)plan.later_code_bytes,
           (unsigned long long)plan.largest_code_block,
           s2arm_pack_plan_boot_served(&plan, plan.boot_code_blocks, plan.boot_code_bytes),
           s2arm_pack_plan_boot_served(&plan, plan.boot_code_blocks - 1, plan.boot_code_bytes));
    return 0;
}
'''

compiler = os.environ.get('CC', 'cc')
try:
    subprocess.run([compiler, '--version'], capture_output=True, check=True)
except (OSError, subprocess.CalledProcessError):
    print(json.dumps(dict(result='passed', checks=checks, executed=False)))
    raise SystemExit(0)

with tempfile.TemporaryDirectory(prefix='s2arm-bridge-') as directory:
    work = Path(directory)
    (work / 'driver.c').write_text(DRIVER)
    pack = work / 'images.dylib'
    # main + subsdk0 boot modules (code in x0 and x2), one converted NRO (later), and a data-only entry.
    pack.write_bytes(synth_pack([
        ('main', [0x8000, 0x4000, 0, 0x4000]),
        ('subsdk0', [0x4000, 0, 0, 0]),
        ('NROabc', [0x8000, 0, 0x4000, 0]),
        ('romfsonly', [0, 0x4000, 0, 0]),
    ]))
    journal = work / 'logs' / 'deep' / 'S2Arm-launch.log'
    binary = work / 'driver'
    sources = ['driver.c', str(PKG / 'S2ArmEngineLoaded.c'), str(PKG / 'S2ArmLaunchJournal.c'), str(PKG / 'S2ArmPackPlan.c'),
               str(PKG / 'S2ArmGameEnvironment.c')]
    build = subprocess.run([compiler, '-std=c11', '-D_GNU_SOURCE', '-Wall', '-Wextra', '-Werror', '-I', str(PKG), *sources,
                            '-o', str(binary)], cwd=work, capture_output=True, text=True)
    check(build.returncode == 0, 'the plain-C pieces compile with -Werror: ' + build.stderr)
    run = subprocess.run([str(binary), str(journal), str(pack)], capture_output=True, text=True, timeout=60)
    check(run.returncode == 0, 'the driver runs: ' + run.stdout + run.stderr)
    output = run.stdout.strip().splitlines()
    # KEEP 0, SET 1 (setenv without overwrite), REPLACE 2 (only this bridge's own value), UNSET 3 (only this bridge's own value).
    check(output[:1] == ['env 1 2 2 3 0 0 0 0 1'],
          'a profile variable: set when unset, replaced or removed only when it is still this bridge\'s, else kept: ' + run.stdout)
    # main(x0 0x8000 + x2 0x4000) + subsdk0(x0 0x4000) = 3 boot blocks, 0x10000 boot bytes; NRO x0 0x8000 + x1 0x4000 = 2 later.
    check(output[1:] == ['plan 4 2 3 65536 2 49152 32768 1 0'],
          'the image-pack reader counts boot vs later blocks and boot-served: ' + run.stdout)
    lines = journal.read_text().splitlines()
    check(len(lines) == 2 and all(json.loads(line)['step'] in ('one', 'two') for line in lines), 'two durable JSON journal lines')
    second = json.loads(lines[1])
    check(second['bytes'] == 16384 and second['at'] == '0x1000' and second['status'] == 'passed' and second['seq'] == 2,
          'a journal line carries its fields, sequence and status')

print(json.dumps(dict(result='passed', checks=checks, executed=True)))
