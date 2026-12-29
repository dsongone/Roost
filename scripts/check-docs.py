#!/usr/bin/env python3
"""Check repository Markdown links and anchors."""
import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
IGNORED_AI_DOCS = {'AGENTS.md', 'AGENTS.override.md', 'CLAUDE.md', 'CLAUDE.local.md', 'GEMINI.md'}
IGNORED_AI_ENTRIES = IGNORED_AI_DOCS | {
    '.mcp.json', 'mcp.json', '.agent', '.agents', '.claude', '.codex',
    '.cursor', '.cursorrules', '.windsurf', '.windsurfrules',
    '.gemini', '.antigravity', '.opencode', 'opencode.json',
}


def is_ignored_ai_path(relative):
    parts = relative.parts
    if not parts:
        return False
    return (
        relative.name in IGNORED_AI_DOCS
        or parts[0] in IGNORED_AI_ENTRIES
        or parts[:2] in {('.github', 'copilot-instructions.md'), ('.github', 'instructions')}
    )


def anchors(path):
    text = path.read_text(encoding='utf-8')
    result = set(re.findall(r'<a\s+(?:id|name)=["\']([^"\']+)', text))
    counts = {}
    for title in re.findall(r'^#{1,6}\s+(.+?)\s*#*$', text, re.M):
        title = re.sub(r'<[^>]+>', '', title).replace('`', '').lower()
        slug = re.sub(r'[^\w\- ]', '', title).replace(' ', '-')
        count = counts.get(slug, 0)
        counts[slug] = count + 1
        result.add(slug + (f'-{count}' if count else ''))
    return result


def check_links(paths, root=ROOT):
    count = 0
    cached = {}
    root_resolved = root.resolve()
    for path in paths:
        resolved = path.resolve()
        label = resolved.relative_to(root_resolved) if resolved.is_relative_to(root_resolved) else resolved
        text = re.sub(r'^```.*?^```\s*$', '', path.read_text(), flags=re.M | re.S)
        for target in re.findall(r'\[[^\]\n]*\]\(([^)\n]+)\)', text):
            target = target.strip().split(' "')[0].strip('<>')
            parsed = urlsplit(target)
            if parsed.scheme or parsed.netloc:
                continue
            destination = (path.parent / unquote(parsed.path)).resolve() if parsed.path else path.resolve()
            if not destination.is_relative_to(root_resolved) or not destination.exists():
                raise ValueError(f'Broken local link in {label}')
            if is_ignored_ai_path(destination.relative_to(root_resolved)):
                raise ValueError(f'Link to gitignored local AI config in {label}')
            if parsed.fragment and destination.suffix == '.md':
                key = unquote(parsed.fragment)
                if destination not in cached:
                    cached[destination] = anchors(destination)
                if key not in cached[destination]:
                    dest_label = destination.relative_to(root_resolved)
                    raise ValueError(f'Broken anchor {key} in {label} -> {dest_label}')
            count += 1
    return count


def validate(root=ROOT):
    root_docs = [p for p in sorted(root.glob('*.md')) if p.name not in IGNORED_AI_DOCS]
    links = check_links(root_docs, root)
    print(f'PASS: checked local links ({links})')


if __name__ == '__main__':
    validate()
