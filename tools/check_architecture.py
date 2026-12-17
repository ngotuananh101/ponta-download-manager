#!/usr/bin/env python3
"""Check PDM's Dart source and runtime dependency boundaries without an SDK."""

from dataclasses import dataclass
from pathlib import Path, PurePosixPath
import posixpath
import re
from urllib.parse import unquote


DESKTOP = 'apps/desktop/lib/'
PURE_PACKAGES = {'download_api', 'equatable', 'fpdart', 'path'}
PURE_DART = {'async', 'collection', 'convert', 'core', 'math', 'typed_data'}
ADAPTERS = {
    'download_core': {'download_transport'},
    'download_scheduler': {'download_storage', 'download_transport'},
}
EXTERNAL_MODELS = {
    'packages/download_external/lib/external_tool_models.dart',
    'packages/download_external/lib/src/external_tool_release.dart',
    'packages/download_external/lib/src/external_tool_versions.dart',
}
APP_CHROME = {'app/app_header.dart', 'app/about_dialog.dart', 'app/snail_icon.dart'}
PLATFORM_IO_PACKAGES = {'file_picker', 'path_provider'}
INFRASTRUCTURE = {
    'pdm_engine', 'download_core', 'download_external', 'download_integrity',
    'download_ipc', 'download_limiter', 'download_platform', 'download_recovery',
    'download_scheduler', 'download_storage', 'download_transport',
}


@dataclass(frozen=True)
class Edge:
    kind: str
    uri: str
    line: int


@dataclass(frozen=True)
class Violation:
    path: str
    line: int
    reason: str

    def __str__(self):
        return f'{self.path}:{self.line}: {self.reason}'


# Consume literals as one token, including interpolation expressions that
# contain their own quotes, comments, or braces. Dart block comments nest.
TOKEN = re.compile(r"\s+|//[^\n]*|/\*|r?['\"]|[A-Za-z_$][\w$]*|.", re.DOTALL)
BLOCK_COMMENT = re.compile(r'/\*|\*/')
ESCAPE = re.compile(r'\\(?:u\{([\da-fA-F]+)\}|u([\da-fA-F]{4})|x([\da-fA-F]{2})|(.))')


def _skip_comment(text, start):
    depth = 1
    for match in BLOCK_COMMENT.finditer(text, start + 2):
        depth += 1 if match[0] == '/*' else -1
        if depth == 0:
            return match.end()
    return len(text)


def _skip_interpolation(text, start):
    depth = 1
    while start < len(text):
        match = TOKEN.match(text, start)
        start = match.end()
        token = match[0]
        if token == '/*':
            start = _skip_comment(text, match.start())
        elif token in ("'", '"', "r'", 'r"'):
            start, _ = _string(text, match.start())
        elif token == '{':
            depth += 1
        elif token == '}':
            depth -= 1
            if depth == 0:
                break
    return start


def _string(text, start):
    raw = text[start] == 'r'
    start += raw
    quote = text[start]
    if text.startswith(quote * 3, start):
        quote *= 3
    start += len(quote)
    pos = start
    while pos < len(text):
        if text.startswith(quote, pos):
            value = text[start:pos]
            if not raw:
                value = ESCAPE.sub(_unescape, value)
            return pos + len(quote), value
        if not raw and text[pos] == '\\':
            pos += 2
        elif not raw and text.startswith('${', pos):
            pos = _skip_interpolation(text, pos + 2)
        else:
            pos += 1
    return len(text), ''


def _unescape(match):
    codepoint = next((group for group in match.groups()[:3] if group), None)
    if codepoint:
        value = int(codepoint, 16)
        return chr(value) if value <= 0x10ffff else match[0]
    char = match[4]
    return {'n': '\n', 'r': '\r', 't': '\t'}.get(char, char)


def _tokens(text):
    pos, line = 0, 1
    while pos < len(text):
        match = TOKEN.match(text, pos)
        end, token = match.end(), match[0]
        if token == '/*':
            end = _skip_comment(text, pos)
        elif token in ("'", '"', "r'", 'r"'):
            end, value = _string(text, pos)
            yield True, value, line
        elif not (token.isspace() or token.startswith('//')):
            yield False, token, line
        line += text.count('\n', pos, end)
        pos = end


OPEN_DELIMITERS = {'{', '(', '['}
CLOSE_DELIMITERS = {'}', ')', ']'}
DIRECTIVES = {'import', 'export', 'part'}


def _directive_edges(kind, tokens):
    condition = 0
    for is_literal, token, line in tokens:
        if not is_literal and kind == 'part' and token == 'of':
            kind = 'part of'
        elif is_literal and condition == 0:
            yield Edge(kind, token, line)
        elif not is_literal and token == ';':
            return
        elif not is_literal and token == '(':
            condition += 1
        elif not is_literal and token == ')':
            condition -= 1


def _edges(text):
    tokens = iter(_tokens(text))
    depth = 0
    for is_literal, token, line in tokens:
        if is_literal:
            continue
        if token in OPEN_DELIMITERS:
            depth += 1
        elif token in CLOSE_DELIMITERS:
            depth -= 1
        elif depth == 0 and token in DIRECTIVES:
            yield from _directive_edges(token, tokens)


def _target(source, uri, libraries):
    if uri.startswith('package:'):
        name, _, suffix = uri.removeprefix('package:').partition('/')
        if name in libraries:
            return posixpath.normpath(f'{libraries[name]}/{unquote(suffix)}'), name
        return uri, name
    if ':' in uri:
        return uri, None
    target = posixpath.normpath(posixpath.join(posixpath.dirname(source), unquote(uri)))
    package = next((name for name, lib in libraries.items() if target.startswith(lib + '/')), None)
    return target, package


def _feature(path):
    if path.startswith(DESKTOP + 'features/'):
        parts = path.removeprefix(DESKTOP).split('/')
        return parts[1], parts[2]
    return None, None


def _domain_dependency_allowed(target, package, local, other_layer):
    return (target.startswith('dart:') and target.removeprefix('dart:') in PURE_DART
            or package in PURE_PACKAGES or other_layer == 'domain'
            or local.startswith(('core/models/', 'core/error/')))


def _data_dependency_forbidden(other_layer, local):
    return (other_layer in ('presentation', 'providers')
            or local.startswith(('app/', 'shared/widgets/', 'shared/theme/')))


def _presentation_rule(source, target, package, other_layer, local):
    if target in EXTERNAL_MODELS:
        return None
    if (other_layer == 'data' or package in INFRASTRUCTURE
            or package in PLATFORM_IO_PACKAGES or local == 'core/app_data_dir.dart'
            or (local.startswith('app/') and local not in APP_CHROME)
            or (local.startswith('core/services/') and local != 'core/services/window_api.dart')):
        return 'Presentation must use action/port providers, not concrete adapters'
    if target in ('dart:io', 'dart:ffi', 'dart:isolate') and not (
            target == 'dart:io' and source.startswith(DESKTOP + 'shared/widgets/')):
        return 'Presentation workflow I/O belongs behind a provider'
    return None


def _rule(source, target, package, owner_package):
    if package in ADAPTERS.get(owner_package, ()):
        return f'{owner_package} must not depend on the {package} adapter'
    if not source.startswith(DESKTOP):
        return None

    feature, layer = _feature(source)
    other_feature, other_layer = _feature(target)
    local = target.removeprefix(DESKTOP) if target.startswith(DESKTOP) else ''
    if feature and other_feature and feature != other_feature:
        return 'cross-feature wiring belongs in App composition'
    if source.startswith(DESKTOP + 'core/') and other_feature:
        return 'desktop Core helpers must not depend on features'
    if layer == 'domain' or source.startswith((DESKTOP + 'core/models/', DESKTOP + 'core/error/')):
        if _domain_dependency_allowed(target, package, local, other_layer):
            return None
        return 'Domain and shared domain models may only depend on pure contracts and utilities'
    if layer == 'data' and _data_dependency_forbidden(other_layer, local):
        return 'Data must not depend on presentation or DI'
    if layer == 'presentation' or source.startswith(DESKTOP + 'shared/'):
        return _presentation_rule(source, target, package, other_layer, local)
    return None


YAML_KEY = re.compile(r'[\w-]+')
FLOW_TOKEN = re.compile(r"#[^\n]*|'[^']*'|\"(?:\\.|[^\"\\])*\"|[\w-]+|[^\s]", re.DOTALL)


def _manifest_entry(line):
    # Only simple pubspec keys are needed here, not general YAML mappings.
    content = line.lstrip(' ')
    key, colon, value = content.partition(':')
    if not colon:
        return None
    key = key.rstrip(' \t')
    if len(key) >= 2 and key[0] in "'\"" and key[0] == key[-1]:
        key = key[1:-1]
    if not YAML_KEY.fullmatch(key):
        return None
    return len(line) - len(content), key, value.strip()


def _flow_dependencies(text, line):
    depth, key = 0, False
    for match in FLOW_TOKEN.finditer(text):
        token = match[0]
        if token.startswith('#'):
            continue
        if token in ('{', '['):
            depth += 1
            key = depth == 1
        elif token in ('}', ']'):
            depth -= 1
            if depth == 0:
                return
        elif depth == 1 and token == ',':
            key = True
        elif depth == 1 and key:
            yield token.strip("'\""), line + text.count('\n', 0, match.start())
            key = False


def _dependency_entries(lines, start):
    indent = None
    for number, entry in enumerate(lines, start):
        if not entry.strip() or entry.lstrip().startswith('#'):
            continue
        if not entry.startswith(' '):
            return
        item = _manifest_entry(entry)
        if item is not None:
            entry_indent, key, _ = item
            indent = entry_indent if indent is None else indent
            if entry_indent == indent:
                yield key, number


def _dependencies(text):
    lines = text.splitlines()
    for index, line in enumerate(lines):
        entry = _manifest_entry(line)
        if entry is None:
            continue
        indent, key, value = entry
        if indent or key != 'dependencies':
            continue
        if value.startswith('{'):
            flow = '\n'.join([value, *lines[index + 1:]])
            yield from _flow_dependencies(flow, index + 1)
            return
        if value and not value.startswith('#'):
            yield None, index + 1
            return
        yield from _dependency_entries(lines[index + 1:], index + 2)
        return


def _load_packages(root):
    libraries, manifests = {}, {}
    for pattern in ('apps/*/pubspec.yaml', 'packages/*/pubspec.yaml'):
        for manifest in root.glob(pattern):
            text = manifest.read_text(encoding='utf-8')
            name = re.search(r'^name:\s*[\'\"]?([\w-]+)', text, re.MULTILINE)
            if name:
                package = name[1]
                libraries[package] = (manifest.parent / 'lib').relative_to(root).as_posix()
                manifests[package] = (manifest.relative_to(root).as_posix(), text)
    return libraries, manifests


def _load_sources(root, libraries):
    files, owners = {}, {}
    for package, lib in libraries.items():
        for path in (root / lib).rglob('*.dart'):
            source = path.relative_to(root).as_posix()
            files[source] = tuple(_edges(path.read_text(encoding='utf-8')))
            owners[source] = package
    return files, owners


def _part_owners(files, libraries):
    part_owners = {}
    for source, edges in files.items():
        for edge in edges:
            if edge.kind == 'part':
                path, _ = _target(source, edge.uri, libraries)
                part_owners[path] = source
    return part_owners


def _edge_targets(source, edge, files, libraries):
    # A barrel can hide a forbidden concrete type, including behind a
    # conditional export. Do not follow imports (DI may use adapters).
    pending = [(source, edge)]
    seen = set()
    while pending:
        parent, link = pending.pop()
        target, package = _target(parent, link.uri, libraries)
        if target in seen:
            continue
        seen.add(target)
        yield target, package
        pending.extend((target, child) for child in reversed(files.get(target, ()))
                       if child.kind == 'export')


def _source_violations(files, owners, libraries, part_owners):
    violations = []
    for source, edges in files.items():
        owner = part_owners.get(source, source)
        for edge in edges:
            if edge.kind in ('part', 'part of'):
                continue
            violations.extend(_edge_violations(source, owner, edge, files, libraries, owners))
    return violations


def _edge_violations(source, owner, edge, files, libraries, owners):
    for target, package in _edge_targets(source, edge, files, libraries):
        reason = _rule(owner, target, package, owners[owner])
        if not reason:
            continue
        detail = f"{edge.kind} {edge.uri!r}"
        direct, _ = _target(source, edge.uri, libraries)
        if target != direct:
            detail += f' exposes {PurePosixPath(target)}'
        yield Violation(source, edge.line, f'{reason}: {detail}')
        return


def _manifest_violations(manifests):
    violations = []
    for package, forbidden in ADAPTERS.items():
        if package not in manifests:
            continue
        path, text = manifests[package]
        for dependency, line in _dependencies(text):
            if dependency is None:
                violations.append(Violation(path, line, 'use an explicit runtime dependencies map'))
            elif dependency in forbidden:
                violations.append(Violation(path, line, f'forbidden runtime dependency on {dependency}'))
    return violations


def check_architecture(root):
    """Return sorted source/manifest violations. Tests and dev dependencies are excluded."""
    libraries, manifests = _load_packages(root)
    files, owners = _load_sources(root, libraries)
    part_owners = _part_owners(files, libraries)
    violations = _source_violations(files, owners, libraries, part_owners)
    violations.extend(_manifest_violations(manifests))
    return sorted(violations, key=lambda v: (v.path, v.line, v.reason))


def main():
    violations = check_architecture(Path(__file__).resolve().parents[1])
    for violation in violations:
        print(violation)
    if not violations:
        print('Architecture boundaries passed.')
    return bool(violations)


if __name__ == '__main__':
    raise SystemExit(main())
