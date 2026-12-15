#!/usr/bin/env python3
"""Reject source that compiles and passes the tests but breaks a project rule. Prints file:line: error: reason."""
import plistlib
import re
import sys
from pathlib import Path

LITERAL = r'"((?:[^"\\]|\\.)*)"'
TRANSLATED = re.compile(r"L10n\.(?:text|format)\(\s*" + LITERAL)
# Interface text given as a literal instead of through L10n. Example addresses (`prompt:`) stay as they are.
HARD_CODED = re.compile(
    r"(?<!prompt: )(?:\b(?:Text|Button|Label|Toggle|TextField|SecureField|Picker|Section|Menu|LabeledContent)\("
    r"|\.(?:help|navigationTitle|alert|confirmationDialog|accessibilityLabel)\(|\b(?:menu|\w+Menu)\.add\("
    r"|\b(?:messageText|informativeText|toolTip) = |\bwithTitle: |\bNSMenuItem\(title: )" + LITERAL)
INTERPOLATION = re.compile(r"\\\((?:[^()]|\([^()]*\))*\)")
FORMAT_NAMES = {"ZIP", "AES-256", "ZipCrypto"}


def line_of(text, match):
    return text.count("\n", 0, match.start()) + 1


def languages(root):
    """The languages each list names. They must agree, or a language is offered without its text or never offered."""
    regions = re.search(r"knownRegions: \[(.*?)\]", (root / "project.yml").read_text())[1]
    enum = re.search(r"enum AppLanguage\b.*?\n\s*case (.*)", (root / "Foldera/Model/Localization.swift").read_text())[1]
    return {
        "Foldera/Resources/*.lproj": {p.stem for p in (root / "Foldera/Resources").glob("*.lproj")},
        "knownRegions in project.yml": set(re.split(r",\s*", regions)),
        "AppLanguage": set(re.findall(LITERAL, enum)),
    }


def check(root):
    lists = languages(root)
    if len(set(map(frozenset, lists.values()))) != 1:
        yield "project.yml:1", "languages differ: " + "; ".join(f"{k}: {sorted(v)}" for k, v in lists.items())

    english = root / "Foldera/Resources/en.lproj"
    keys = set(re.findall(r"^" + LITERAL + r"\s*=", (english / "Localizable.strings").read_text(), re.M))
    keys |= set(plistlib.loads((english / "Localizable.stringsdict").read_bytes()))
    for path in sorted((root / "Foldera").rglob("*.swift")):
        text, name = path.read_text(), path.relative_to(root)
        for match in TRANSLATED.finditer(text):
            if match[1] not in keys:
                yield f"{name}:{line_of(text, match)}", f'"{match[1]}" is not in every Localizable.strings, so it would show untranslated'
        for match in HARD_CODED.finditer(text):
            if re.search(r"[A-Za-z]{2}", INTERPOLATION.sub("", match[1])) and match[1] not in FORMAT_NAMES:
                yield f"{name}:{line_of(text, match)}", f'"{match[1]}" is shown untranslated; use L10n'

    for path in sorted([*(root / "Foldera").rglob("*.swift"), *(root / "FolderaTests").rglob("*.swift")]):
        text = path.read_text()
        for match in re.finditer(r"NSPasteboard\.general", text):
            yield f"{path.relative_to(root)}:{line_of(text, match)}", \
                "unit tests would overwrite the real clipboard; use FileClipboard.shared.pasteboard, which is private in tests"


if __name__ == "__main__":
    problems = [f"{place}: error: {reason}" for place, reason in check(Path(__file__).resolve().parents[1])]
    print("\n".join(problems), file=sys.stderr, end="\n" if problems else "")
    sys.exit(bool(problems))
