#!/usr/bin/env python3
"""Static contract test verifying Metal engine in-game menus never default to French."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]

BRIDGES = {
    "azahar": {
        "dir": ROOT / "packages/azahar_metal_internal_bridge/ios/Classes",
        "plugin": "AzaharMetalInternalBridgePlugin.mm",
        "vc_class": "RBAzaharMetalMenuViewController",
        "loc_helpers": ("AZMLoc(",),
    },
    "beetle": {
        "dir": ROOT / "packages/beetle_metal_internal_bridge/ios/Classes",
        "plugin": "BeetleMetalInternalBridgePlugin.mm",
        "vc_class": "RBBeetleMetalMenuViewController",
        "loc_helpers": ("BMLoc(", "BMCLoc(", "BMSlangLoc("),
    },
    "desmume": {
        "dir": ROOT / "packages/desmume_metal_internal_bridge/ios/Classes",
        "plugin": "DesmumeMetalInternalBridgePlugin.mm",
        "vc_class": "RBDesmumeMetalMenuViewController",
        "loc_helpers": ("DMMLoc(", "DMCLoc("),
    },
}

FORBIDDEN_PATTERNS = [
    (re.compile(r'\?:\s*@"fr"'), "French nil-coalescing default (?: @\"fr\")"),
    (re.compile(r'(?<!hasPrefix):\s*@"fr"\s*[;\]\)]'), "French ternary fallback (: @\"fr\")"),
    (re.compile(r'localeWithLocaleIdentifier:\s*@"fr(?:_FR)?"'), "Hardcoded fr/fr_FR NSDateFormatter locale"),
    (re.compile(r'RBFoldableIncompatibleIPhoneLabel\(\s*nil\s*\)'), "Nil locale passed to RBFoldableIncompatibleIPhoneLabel"),
    (re.compile(r'initWithTitle:\s*@"Quitter"'), "Hardcoded French Quit button"),
    (re.compile(r'initWithTitle:\s*@"Reprendre"'), "Hardcoded French Resume button"),
    (re.compile(r'@"Une session PS1 Metal est déjà active\."'), "Hardcoded French session-active error"),
]

# Detect French-only literals that are not inside a localization helper or `fr ? ... : ...` ternary.
FRENCH_WORD_RE = re.compile(
    r'@"[^"]*(?:[éèêëàâùûôîïçœ]|'
    r'\b(?:Quitter|Reprendre|Sauvegard|Charger|Manette|Graphismes|Désactiv|Activé|'
    r'Aucun|Impossible|Inconnu|Disponible|Vide|Erreur|Écran|Emplacement|Réglage|'
    r'Opacité|Portée|Annuler|Supprimer|Catalogue|Système|Disque)\b)[^"]*"'
)

def strip_comments(text: str) -> str:
    text = re.sub(r'/\*.*?\*/', lambda m: '\n' * m.group(0).count('\n'), text, flags=re.S)
    text = re.sub(r'//[^\n]*', '', text)
    return text

def main() -> None:
    errors: list[str] = []

    for name, cfg in BRIDGES.items():
        bdir: Path = cfg["dir"]
        helpers = cfg["loc_helpers"]
        if not bdir.is_dir():
            errors.append(f"{name}: missing directory {bdir}")
            continue

        for path in sorted(bdir.iterdir()):
            if path.suffix not in (".m", ".mm", ".h"):
                continue
            raw = path.read_text(encoding="utf-8")
            cleaned = strip_comments(raw)
            rel = path.relative_to(ROOT).as_posix()

            for pat, desc in FORBIDDEN_PATTERNS:
                for m in pat.finditer(cleaned):
                    line_no = cleaned.count("\n", 0, m.start()) + 1
                    errors.append(f"{rel}:{line_no}: {desc}: {m.group(0)}")

            # Check line-by-line (plus 1-line continuation context) for unwrapped French strings.
            lines = cleaned.splitlines()
            for idx, line in enumerate(lines):
                if not FRENCH_WORD_RE.search(line):
                    continue
                window = "\n".join(lines[max(0, idx - 2) : idx + 1])
                if any(h in window for h in helpers):
                    continue
                if re.search(r'\bfr\s*\?\s*@"', window):
                    continue
                # Skip dictionary keys / identifiers / format-neutral words like "Session"
                errors.append(f"{rel}:{idx + 1}: potential unwrapped French string: {line.strip()}")

        plugin_path = bdir / cfg["plugin"]
        plugin_text = strip_comments(plugin_path.read_text(encoding="utf-8"))
        plugin_lines = plugin_text.splitlines()
        rel_plugin = plugin_path.relative_to(ROOT).as_posix()

        # Verify every menu VC allocation assigns .localeTag within the next 6 lines.
        vc_cls = cfg["vc_class"]
        alloc_re = re.compile(rf'\[\[\s*{re.escape(vc_cls)}\s+alloc\]\s+init\]')
        alloc_count = 0
        for idx, line in enumerate(plugin_lines):
            if alloc_re.search(line):
                alloc_count += 1
                after = "\n".join(plugin_lines[idx : idx + 7])
                if ".localeTag" not in after:
                    errors.append(f"{rel_plugin}:{idx + 1}: {vc_cls} alloc without .localeTag assignment")
        if alloc_count == 0:
            errors.append(f"{rel_plugin}: expected at least one {vc_cls} allocation")

        # Verify launch handler accepts both uiLocale and locale.
        if 'args[@"uiLocale"]' not in plugin_text or 'args[@"locale"]' not in plugin_text:
            errors.append(f"{rel_plugin}: launch handler must accept both uiLocale and locale")

    if errors:
        raise SystemExit("FAIL:\n" + "\n".join(f"  - {e}" for e in errors))

    print(f"PASS: verified {len(BRIDGES)} Metal bridges (zero French fallbacks, all menu VCs localized)")

if __name__ == "__main__":
    main()
