#!/usr/bin/env python3
"""Static contract test verifying 12-locale coverage across all Metal bridges, HUDs, and Metal settings screens."""
from __future__ import annotations

import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOCALES = ("en", "fr", "de", "es", "it", "pt", "ru", "id", "ja", "ko", "zh", "zh_Hant")
NON_EN_FR = ("de", "es", "it", "pt", "ru", "id", "ja", "ko", "zh", "zh_Hant")
SPEC_RE = re.compile(r"%%|%[-+#0 ]*(?:\d+)?(?:\.\d+)?(?:hh|h|ll|l|z|t|j)?[@diuxXfFeEgGcsp]|\{[a-zA-Z_][a-zA-Z0-9_]*\}")

BRIDGES = {
    "azahar": {
        "dir": ROOT / "packages/azahar_metal_internal_bridge/ios/Classes",
        "plugin": "AzaharMetalInternalBridgePlugin.mm",
        "vc_class": "RBAzaharMetalMenuViewController",
        "loc_helpers": ("AZMLoc(", "AzaharMetalLocalized("),
        "table": ROOT / "packages/azahar_metal_internal_bridge/ios/Classes/AzaharMetalLocalization.h",
        "key_sources": [
            ("packages/azahar_metal_internal_bridge/ios/Classes/AzaharMetalInternalBridgePlugin.mm",
             r'AZMLoc\([^,]+,\s*@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)'),
        ],
    },
    "beetle": {
        "dir": ROOT / "packages/beetle_metal_internal_bridge/ios/Classes",
        "plugin": "BeetleMetalInternalBridgePlugin.mm",
        "vc_class": "RBBeetleMetalMenuViewController",
        "loc_helpers": ("BMLoc(", "BMCLoc(", "BMSlangLoc(", "BeetleMetalLocalized("),
        "table": ROOT / "packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalLocalizationTable.h",
        "key_sources": [
            ("packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalInternalBridgePlugin.mm",
             r'BMLoc\([^,]+,\s*@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)'),
            ("packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalCheats.mm",
             r'BMCLoc\([^,]+,\s*@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)'),
            ("packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalSlangHost.mm",
             r'BMSlangLoc\([^,]+,\s*@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)'),
            ("packages/beetle_metal_internal_bridge/ios/Classes/BeetleMetalAchievements.mm",
             r'BeetleMetalLocalized\([^,]+,\s*@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)'),
        ],
    },
    "desmume": {
        "dir": ROOT / "packages/desmume_metal_internal_bridge/ios/Classes",
        "plugin": "DesmumeMetalInternalBridgePlugin.mm",
        "vc_class": "RBDesmumeMetalMenuViewController",
        "loc_helpers": ("DMMLoc(", "DMCLoc(", "DesmumeMetalLocalized("),
        "table": ROOT / "packages/desmume_metal_internal_bridge/ios/Classes/DesmumeMetalLocalizationTable.h",
        "key_sources": [
            ("packages/desmume_metal_internal_bridge/ios/Classes/DesmumeMetalInternalBridgePlugin.mm",
             r'DMMLoc\([^,]+,\s*@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)'),
            ("packages/desmume_metal_internal_bridge/ios/Classes/DesmumeMetalCheats.mm",
             r'DMCLoc\([^,]+,\s*@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)'),
            ("packages/desmume_metal_internal_bridge/ios/Classes/DesmumeMetalAchievements.mm",
             r'DesmumeMetalLocalized\([^,]+,\s*@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)'),
        ],
    },
    "mupen": {
        "dir": ROOT / "packages/mupen_metal_internal_bridge/ios/Classes",
        "plugin": "MupenMetalInternalBridgePlugin.mm",
        "vc_class": "RBMupenMetalMenuViewController",
        "loc_helpers": ("MMLoc(", "MupenMetalLocalized("),
        "table": ROOT / "packages/mupen_metal_internal_bridge/ios/Classes/MupenMetalLocalizationTable.h",
        "key_sources": [
            ("packages/mupen_metal_internal_bridge/ios/Classes/MupenMetalInternalBridgePlugin.mm",
             r'MMLoc\([^,]+,\s*@"((?:[^"\\]|\\.)*)",\s*@"((?:[^"\\]|\\.)*)"\)'),
        ],
    },
}

FORBIDDEN_PATTERNS = [
    (re.compile(r'\?:\s*@"fr"'), 'French nil-coalescing default (?: @"fr")'),
    (re.compile(r'(?<!hasPrefix):\s*@"fr"\s*[;\]\)]'), 'French ternary fallback (: @"fr")'),
    (re.compile(r'localeWithLocaleIdentifier:\s*@"fr(?:_FR)?"'), "Hardcoded fr/fr_FR NSDateFormatter locale"),
    (re.compile(r'RBFoldableIncompatibleIPhoneLabel\(\s*nil\s*\)'), "Nil locale passed to RBFoldableIncompatibleIPhoneLabel"),
    (re.compile(r'initWithTitle:\s*@"Quitter"'), "Hardcoded French Quit button"),
    (re.compile(r'initWithTitle:\s*@"Reprendre"'), "Hardcoded French Resume button"),
    (re.compile(r'@"Une session PS1 Metal est déjà active\."'), "Hardcoded French session-active error"),
]

FRENCH_WORD_RE = re.compile(
    r'@"[^"]*(?:[éèêëàâùûôîïçœ]|'
    r'\b(?:Quitter|Reprendre|Sauvegard|Charger|Manette|Graphismes|Désactiv|Activé|'
    r'Aucun|Impossible|Inconnu|Disponible|Vide|Erreur|Écran|Emplacement|Réglage|'
    r'Opacité|Portée|Annuler|Supprimer|Catalogue|Système|Disque)\b)[^"]*"'
)


def strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), text, flags=re.S)
    text = re.sub(r"//[^\n]*", "", text)
    return text


def parse_objc_locale_tables(text: str) -> dict[str, dict[str, str]]:
    tables: dict[str, dict[str, str]] = {loc: {} for loc in NON_EN_FR}
    pair_re = re.compile(r'@"((?:[^"\\]|\\.)*)"\s*:\s*@"((?:[^"\\]|\\.)*)"')
    for loc in NON_EN_FR:
        for m in re.finditer(rf'@"{re.escape(loc)}"\s*:\s*@\{{(.*?)\n\s*\}}', text, re.S):
            for pm in pair_re.finditer(m.group(1)):
                tables[loc][pm.group(1)] = pm.group(2)
    return tables


def parse_dart_locale_tables(text: str) -> dict[str, dict[str, str]]:
    tables: dict[str, dict[str, str]] = {loc: {} for loc in NON_EN_FR}
    pair_re = re.compile(r"'((?:[^'\\]|\\.)*)'\s*:\s*'((?:[^'\\]|\\.)*)'")
    for loc in NON_EN_FR:
        m = re.search(rf"'{re.escape(loc)}'\s*:\s*(?:<[^>]+>)?\{{(.*?)\n\s*\}},", text, re.S)
        if m:
            for pm in pair_re.finditer(m.group(1)):
                k = pm.group(1).replace("\\'", "'").replace("\\$", "$").replace("\\\\", "\\")
                v = pm.group(2).replace("\\'", "'").replace("\\$", "$").replace("\\\\", "\\")
                tables[loc][k] = v
    return tables


def check_key_coverage(label: str, keys: set[str], tables: dict[str, dict[str, str]], errors: list[str]) -> None:
    for loc in NON_EN_FR:
        tbl = tables.get(loc, {})
        missing = sorted(k for k in keys if k not in tbl)
        if missing:
            errors.append(f"{label}/{loc}: missing {len(missing)} keys (e.g. {missing[:5]})")
            continue
        for k in sorted(keys):
            v = tbl[k]
            if not v.strip():
                errors.append(f"{label}/{loc}: empty translation for {k!r}")
                continue
            ks = SPEC_RE.findall(k)
            vs = SPEC_RE.findall(v)
            if ks != vs:
                errors.append(f"{label}/{loc}: format mismatch for {k!r}: key={ks} val={vs} ({v!r})")


def check_objc_table_header_single_import(bdir: Path, table_name: str, expected_importer: str, errors: list[str]) -> None:
    for path in sorted(bdir.iterdir()):
        if path.suffix not in (".m", ".mm", ".h"):
            continue
        if path.name == table_name:
            continue
        text = strip_comments(path.read_text(encoding="utf-8"))
        if f'#import "{table_name}"' in text and path.name != expected_importer:
            errors.append(f"{path.relative_to(ROOT).as_posix()}: must not import {table_name} (only {expected_importer} may)")


def main() -> None:
    errors: list[str] = []

    # 1. Check Azahar, Beetle, DeSmuME Metal bridges (defaults, unwrapped FR, menu VC localeTag, 12-locale tables).
    for name, cfg in BRIDGES.items():
        bdir: Path = cfg["dir"]
        helpers = cfg["loc_helpers"]
        if not bdir.is_dir():
            errors.append(f"{name}: missing directory {bdir}")
            continue

        for path in sorted(bdir.iterdir()):
            if path.suffix not in (".m", ".mm", ".h"):
                continue
            if path.name.endswith("Localization.h") or path.name.endswith("LocalizationTable.h"):
                continue
            cleaned = strip_comments(path.read_text(encoding="utf-8"))
            rel = path.relative_to(ROOT).as_posix()

            for pat, desc in FORBIDDEN_PATTERNS:
                for m in pat.finditer(cleaned):
                    line_no = cleaned.count("\n", 0, m.start()) + 1
                    errors.append(f"{rel}:{line_no}: {desc}: {m.group(0)}")

            lines = cleaned.splitlines()
            for idx, line in enumerate(lines):
                if not FRENCH_WORD_RE.search(line):
                    continue
                window = "\n".join(lines[max(0, idx - 2) : idx + 1])
                if any(h in window for h in helpers):
                    continue
                if re.search(r'\bfr\s*\?\s*@"', window):
                    continue
                errors.append(f"{rel}:{idx + 1}: potential unwrapped French string: {line.strip()}")

        plugin_path = bdir / cfg["plugin"]
        plugin_text = strip_comments(plugin_path.read_text(encoding="utf-8"))
        plugin_lines = plugin_text.splitlines()
        rel_plugin = plugin_path.relative_to(ROOT).as_posix()

        vc_cls = cfg["vc_class"]
        alloc_re = re.compile(rf"\[\[\s*{re.escape(vc_cls)}\s+alloc\]\s+init\]")
        alloc_count = 0
        for idx, line in enumerate(plugin_lines):
            if alloc_re.search(line):
                alloc_count += 1
                after = "\n".join(plugin_lines[idx : idx + 7])
                if ".localeTag" not in after:
                    errors.append(f"{rel_plugin}:{idx + 1}: {vc_cls} alloc without .localeTag assignment")
        if alloc_count == 0:
            errors.append(f"{rel_plugin}: expected at least one {vc_cls} allocation")

        if 'args[@"uiLocale"]' not in plugin_text or 'args[@"locale"]' not in plugin_text:
            errors.append(f"{rel_plugin}: launch handler must accept both uiLocale and locale")

        table_path: Path = cfg["table"]
        if not table_path.is_file():
            errors.append(f"{name}: missing localization table {table_path}")
        else:
            if table_path.name.endswith("LocalizationTable.h"):
                check_objc_table_header_single_import(bdir, table_path.name, cfg["plugin"], errors)
            tables = parse_objc_locale_tables(table_path.read_text(encoding="utf-8"))
            keys: set[str] = set()
            for rel_src, pat in cfg["key_sources"]:
                src_text = (ROOT / rel_src).read_text(encoding="utf-8")
                for m in re.finditer(pat, src_text, re.S):
                    keys.add(m.group(2))
            check_key_coverage(f"{name}_table", keys, tables, errors)

    # 2. Check ARMSX2InGameLocalization.mm covers all ARMSX2MenuText, ARMSX2LocalizedText, and [controller en:fr:] keys across all 10 non-EN/FR locales.
    arms_menu = (ROOT / "packages/armsx2_internal_bridge/ios/Classes/Armsx2SessionMenu.mm").read_text(encoding="utf-8")
    arms_plugin = (ROOT / "packages/armsx2_internal_bridge/ios/Classes/Armsx2InternalBridgePlugin.mm").read_text(encoding="utf-8")
    arms_loc = (ROOT / "packages/armsx2_internal_bridge/ios/Classes/ARMSX2InGameLocalization.mm").read_text(encoding="utf-8")
    arms_keys = set(re.findall(r'ARMSX2MenuText\(\s*@"((?:[^"\\]|\\.)*)"\s*,', arms_menu))
    arms_keys |= set(re.findall(r'ARMSX2LocalizedText\(\s*@"((?:[^"\\]|\\.)*)"\s*,', arms_menu))
    arms_keys |= set(re.findall(r'\[controller\s+en:\s*@"((?:[^"\\]|\\.)*)"\s+fr:', arms_plugin))
    arms_tables = parse_objc_locale_tables(arms_loc)
    check_key_coverage("armsx2_table", arms_keys, arms_tables, errors)

    # 3. Check shared RBPerformanceHudView.m (all 12 locales, zero FR fallback).
    hud_path = ROOT / "packages/rewind_translation/ios/Classes/UI/RBPerformanceHudView.m"
    hud_text = hud_path.read_text(encoding="utf-8")
    if '?: @"fr"' in hud_text or ': @"fr"' in hud_text:
        errors.append("RBPerformanceHudView.m: French fallback remains")
    if 'isEnglish ? @"starting…" : @"démarrage…"' in hud_text or 'isEnglish ? @"GB" : @"Go"' in hud_text:
        errors.append("RBPerformanceHudView.m: isEnglish ternary remains")
    for loc in LOCALES:
        if f'@"{loc}" :' not in hud_text:
            errors.append(f"RBPerformanceHudView.m: missing locale {loc}")

    # 4. Check RPCS3UnifiedPerformanceHud.mm (zero FR fallback, Go only for fr).
    rpcs3_hud = (ROOT / "packages/rpcs3_internal_bridge/ios/Classes/RPCS3UnifiedPerformanceHud.mm").read_text(encoding="utf-8")
    if '?: @"fr"' in rpcs3_hud:
        errors.append("RPCS3UnifiedPerformanceHud.mm: French fallback remains")
    if 'isEn ? @"GB" : @"Go"' in rpcs3_hud:
        errors.append("RPCS3UnifiedPerformanceHud.mm: isEn GB/Go ternary remains")

    # 5. Check MeloNX ui-strings.json + MeloNXMetalSessionViewController.swift.
    melonx_strings = json.loads((ROOT / "build-utils/melonx/ui-strings.json").read_text(encoding="utf-8"))
    for k in ("Portrait", "Landscape", "GB"):
        row = melonx_strings["rows"].get(k)
        if not isinstance(row, list) or len(row) != 12 or not all(isinstance(v, str) and v.strip() for v in row):
            errors.append(f"melonx ui-strings.json: {k} must have 12 non-empty translations")
    melonx_vc = (ROOT / "packages/melonx_internal_bridge/ios/Classes/MeloNXMetalSessionViewController.swift").read_text(encoding="utf-8")
    if 'hasPrefix("en") ? "GB" : "Go"' in melonx_vc:
        errors.append("MeloNXMetalSessionViewController.swift: hasPrefix(en) GB/Go ternary remains")
    if '== "fr"' in melonx_vc:
        errors.append("MeloNXMetalSessionViewController.swift: isFr == fr check remains")

    # 6. Check lib/l10n/metal_settings_locale.dart covers all _tr/_trf and button keys across the 5 Metal Dart screens.
    dart_loc_path = ROOT / "lib/l10n/metal_settings_locale.dart"
    if not dart_loc_path.is_file():
        errors.append("Missing lib/l10n/metal_settings_locale.dart")
    else:
        dart_tables = parse_dart_locale_tables(dart_loc_path.read_text(encoding="utf-8"))
        dart_str_re = re.compile(r"'(?:[^'\\]|\\.)*'|\"(?:[^\"\\]|\\.)*\"")
        dart_keys: set[str] = {
            "Imported Core ML model: {name}",
            "Done: {processed} upscaled, {skipped} cached, {failed} failed.",
            "Metal & Vulkan Settings",
            "Metal 4 & Graphics",
            "Metal & Upscale Studio",
        }
        for rel in (
            "lib/screens/armsx2/armsx2_metal_settings_screen.dart",
            "lib/screens/libretro/libretro_ds_metal_settings_screen.dart",
            "lib/screens/libretro/libretro_ps1_metal_settings_screen.dart",
            "lib/screens/libretro/libretro_n64_metal_settings_screen.dart",
            "lib/screens/libretro/libretro_3ds_system_screen.dart",
        ):
            t = (ROOT / rel).read_text(encoding="utf-8")
            for fn_name in ("_tr(", "_trf("):
                idx = 0
                while True:
                    pos = t.find(fn_name, idx)
                    if pos == -1:
                        break
                    if t[max(0, pos - 7) : pos] == "String ":
                        idx = pos + len(fn_name)
                        continue
                    p = pos + len(fn_name)
                    parts1: list[str] = []
                    while True:
                        while p < len(t) and t[p].isspace():
                            p += 1
                        m1 = dart_str_re.match(t, p)
                        if not m1:
                            break
                        parts1.append(m1.group(0))
                        p = m1.end()
                    if not parts1:
                        idx = pos + len(fn_name)
                        continue
                    while p < len(t) and t[p].isspace():
                        p += 1
                    if p >= len(t) or t[p] != ",":
                        idx = pos + len(fn_name)
                        continue
                    p += 1
                    parts2: list[str] = []
                    while True:
                        while p < len(t) and t[p].isspace():
                            p += 1
                        m2 = dart_str_re.match(t, p)
                        if not m2:
                            break
                        parts2.append(m2.group(0))
                        p = m2.end()
                    if not parts2:
                        idx = pos + len(fn_name)
                        continue
                    en = "".join(
                        s[1:-1].replace("\\" + s[0], s[0]).replace("\\\\", "\\")
                        for s in parts2
                    )
                    dart_keys.add(en)
                    idx = p
        check_key_coverage("metal_settings_locale", dart_keys, dart_tables, errors)

    if errors:
        raise SystemExit("FAIL:\n" + "\n".join(f"  - {e}" for e in errors))

    print("PASS: all 10 consoles, shared HUD, and 5 Metal Dart settings screens verified in 12 locales")


if __name__ == "__main__":
    main()
