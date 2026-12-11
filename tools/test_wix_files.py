"""Tests for packaging/windows/generate_wix_files.py.

Run: pytest tools/test_wix_files.py

The generator runs on a Windows runner, so the regression this file
guards is separator handling: building Directory ids must not depend
on the host's pathlib flavour. The Windows behaviour is reproduced by
swapping the module's Path for PureWindowsPath.
"""

import collections
import importlib.util
import pathlib
import xml.etree.ElementTree as ET

import pytest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
GENERATOR = REPO_ROOT / "packaging" / "windows" / "generate_wix_files.py"


def load_generator():
    spec = importlib.util.spec_from_file_location("generate_wix_files", GENERATOR)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


BUNDLE = {
    # Flutter's release bundle layout, Windows flavour.
    "pdm.exe": None,
    "data/icudtl.dat": None,
    "data/flutter_assets/AssetManifest.bin": None,
    "data/flutter_assets/assets/images/icon.png": None,
    "data/flutter_assets/fonts/MaterialIcons-Regular.otf": None,
    "data/flutter_assets/packages/cupertino_icons/assets/CupertinoIcons.ttf": None,
    "data/flutter_assets/shaders/ink_sparkle.frag": None,
    "bin/ffmpeg.exe": None,
    "bin/yt-dlp.exe": None,
    "lib/libapp.so": None,
}


def make_bundle(root):
    for rel in BUNDLE:
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"")
    return root


@pytest.fixture
def gen(monkeypatch):
    module = load_generator()
    # Pretend the host is Windows: this is what broke the generator.
    monkeypatch.setattr(module, "Path", pathlib.PureWindowsPath)
    return module


def test_collect_emits_posix_paths_only(gen, tmp_path):
    directories, files = gen.collect(make_bundle(tmp_path))
    for rel in directories:
        assert "\\" not in rel, rel
    for rel, parent in files:
        assert "\\" not in rel, rel
        assert "\\" not in parent, (rel, parent)


def test_collect_directory_ids_are_unique(gen, tmp_path):
    directories, _ = gen.collect(make_bundle(tmp_path))
    ids = [gen.dir_id(d) for d in directories]
    duplicates = [i for i, n in collections.Counter(ids).items() if n > 1]
    assert duplicates == []


def test_collect_keeps_every_file(gen, tmp_path):
    _, files = gen.collect(make_bundle(tmp_path))
    assert sorted(rel for rel, _ in files) == sorted(BUNDLE)


def test_collect_parents_exist_as_directories(gen, tmp_path):
    directories, files = gen.collect(make_bundle(tmp_path))
    known = set(directories)
    for rel, parent in files:
        if parent:
            assert parent in known, f"{rel} has parent {parent} not in {sorted(known)}"


def test_rendered_fragment_has_no_duplicate_ids(gen, tmp_path):
    directories, files = gen.collect(make_bundle(tmp_path))
    xml = gen.render(tmp_path, directories, files)
    ids = [line.split('Id="', 1)[1].split('"', 1)[0]
           for line in xml.splitlines() if "<Directory " in line]
    duplicates = [i for i, n in collections.Counter(ids).items() if n > 1]
    assert duplicates == []


WIX_NS = "http://wixtoolset.org/schemas/v4/wxs"


def parsed_render(gen, tmp_path):
    directories, files = gen.collect(make_bundle(tmp_path))
    return ET.fromstring(gen.render(tmp_path, directories, files))


def test_executable_component_carries_the_advertised_shortcut(gen, tmp_path):
    root = parsed_render(gen, tmp_path)
    shortcuts = [e for e in root.iter() if e.tag == f"{{{WIX_NS}}}Shortcut"]
    assert len(shortcuts) == 1, "exactly one Start Menu shortcut"
    shortcut = shortcuts[0]
    # Advertised: no Target, launches the component's key file (ICE43/ICE57).
    assert shortcut.get("Advertise") == "yes"
    assert shortcut.get("Target") is None
    assert shortcut.get("Directory") == gen.SHORTCUT_DIRECTORY
    assert shortcut.get("Name") == gen.SHORTCUT_NAME

    components = {
        c.get("Id"): c for c in root.iter() if c.tag == f"{{{WIX_NS}}}Component"
    }
    parent = next(
        id_ for id_, c in components.items() if shortcut in list(c.iter())
    )
    files = [
        f for f in components[parent].iter() if f.tag == f"{{{WIX_NS}}}File"
    ]
    assert len(files) == 1
    assert files[0].get("Source", "").endswith("pdm.exe")
    assert files[0].get("KeyPath") == "yes"


def test_remove_folder_uses_a_distinct_id_and_the_start_menu_directory(
    gen, tmp_path
):
    root = parsed_render(gen, tmp_path)
    removes = [e for e in root.iter() if e.tag == f"{{{WIX_NS}}}RemoveFolder"]
    assert len(removes) == 1
    remove = removes[0]
    assert remove.get("Directory") == gen.SHORTCUT_DIRECTORY
    assert remove.get("On") == "uninstall"
    # RemoveFolder's Id is a RemoveFile identifier and must not shadow a
    # Directory Id (the old authoring reused the Directory Id here).
    directory_ids = {
        e.get("Id") for e in root.iter() if e.tag == f"{{{WIX_NS}}}Directory"
    }
    assert remove.get("Id") not in directory_ids


def test_non_advertised_shortcuts_never_appear(gen, tmp_path):
    # A non-advertised shortcut needs an HKCU key path (ICE43) and this
    # fragment has no registry key path at all (ICE57 for a per-machine MSI).
    root = parsed_render(gen, tmp_path)
    for shortcut in root.iter():
        if shortcut.tag != f"{{{WIX_NS}}}Shortcut":
            continue
        assert shortcut.get("Advertise") == "yes", (
            "non-advertised shortcuts are incompatible with a per-machine MSI"
        )
    assert not [e for e in root.iter() if e.tag == f"{{{WIX_NS}}}RegistryValue"]
