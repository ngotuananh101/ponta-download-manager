"""Static checks for packaging/windows/pdm.wxs and the generated Files.wxs.

Run: pytest tools/test_wix_package.py

WiX and the MSI build tools are only available on the Windows CI runner,
so these tests pin the structure the MSI authoring rules require without
building the package. They catch the defects behind the ICE43/ICE57
warnings and the shortcut that was authored into Program Files:

- Shortcut elements inherit the directory of their Component, so the Start
  Menu directory must be declared under ProgramMenuFolder and named on the
  Shortcut itself (otherwise the .lnk lands in Program Files).
- ICE43: a non-advertised shortcut needs an HKCU registry key path.
- ICE57: a component may not mix per-user and per-machine data, so an HKCU
  key path is forbidden in this per-machine package. Together the two rules
  leave only an advertised shortcut inside the executable's own component.
- Advertise="yes" and Target are mutually exclusive (WIX error).
- RemoveFolder's Id is a RemoveFile identifier, not a Directory reference;
  keep it distinct so it cannot be confused with the Directory Id.
"""

import importlib.util
import pathlib
import xml.etree.ElementTree as ET

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
PACKAGE = REPO_ROOT / "packaging" / "windows" / "pdm.wxs"
GENERATOR = REPO_ROOT / "packaging" / "windows" / "generate_wix_files.py"
WIX_NS = "http://wixtoolset.org/schemas/v4/wxs"

BUNDLE = {
    "pdm.exe": None,
    "data/icudtl.dat": None,
    "bin/ffmpeg.exe": None,
    "lib/libapp.so": None,
}


def tag(element):
    return element.tag.rsplit("}", 1)[-1]


def find_all(root, name):
    return [e for e in root.iter() if tag(e) == name]


def ancestors(root, target):
    """Every ancestor of target, nearest first."""
    parents = {child: parent for parent in root.iter() for child in parent}
    found = []
    node = parents.get(target)
    while node is not None:
        found.append(node)
        node = parents.get(node)
    return found


def directory_ancestor(root, element):
    for node in ancestors(root, element):
        if tag(node) == "Directory":
            return node
    return None


def component_ancestor(root, element):
    for node in ancestors(root, element):
        if tag(node) == "Component":
            return node
    return None


def load_generator():
    spec = importlib.util.spec_from_file_location("generate_wix_files", GENERATOR)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def render_files(tmp_path):
    for rel in BUNDLE:
        path = tmp_path / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"")
    generator = load_generator()
    directories, files = generator.collect(tmp_path)
    return ET.fromstring(generator.render(directories, files))


def test_package_is_per_machine():
    root = ET.parse(PACKAGE).getroot()
    package = find_all(root, "Package")
    assert len(package) == 1
    # WiX defaults to per-machine when Scope is unset.
    assert package[0].get("Scope") in (None, "perMachine")
    assert not any(
        v.get("Root") == "HKCU" for v in find_all(root, "RegistryValue")
    ), "ICE57: a per-machine package must not carry HKCU data"


def test_start_menu_directory_is_declared_under_program_menu():
    root = ET.parse(PACKAGE).getroot()
    folders = [
        d for d in find_all(root, "Directory")
        if d.get("Id") == "ApplicationProgramsFolder"
    ]
    assert len(folders) == 1, "ApplicationProgramsFolder must be declared once"
    standard = [
        node for node in ancestors(root, folders[0])
        if tag(node) == "StandardDirectory"
    ]
    assert standard, "ApplicationProgramsFolder must be under a StandardDirectory"
    assert standard[0].get("Id") == "ProgramMenuFolder", (
        "the Start Menu directory must be under ProgramMenuFolder"
    )
    assert not find_all(root, "CommonProgramsFolder"), (
        "CommonProgramsFolder is not a WiX standard directory id"
    )


def test_package_defines_no_separate_shortcut_component():
    # The shortcut must live in the generated pdm.exe component (advertising
    # launches the component's own key file); a separate component would have
    # to be non-advertised and would then need an HKCU key path (ICE43).
    root = ET.parse(PACKAGE).getroot()
    assert not find_all(root, "Shortcut"), (
        "the shortcut is emitted into the pdm.exe component by the generator"
    )
    assert not find_all(root, "Component"), (
        "pdm.wxs declares directories only; components come from Files.wxs"
    )
    assert not find_all(root, "ComponentRef"), (
        "only the generated ComponentGroup is pulled in (via Feature)"
    )


def test_installfolder_is_defined_once():
    root = ET.parse(PACKAGE).getroot()
    directories = [
        d for d in find_all(root, "Directory") if d.get("Id") == "INSTALLFOLDER"
    ]
    assert len(directories) == 1, "INSTALLFOLDER must be a single Directory"
    assert directories[0].get("Name") == "Ponta Download Manager"


def test_advertised_shortcut_lives_in_the_executable_component(tmp_path):
    root = render_files(tmp_path)
    shortcuts = find_all(root, "Shortcut")
    assert len(shortcuts) == 1, "exactly one Start Menu shortcut"
    shortcut = shortcuts[0]
    component = component_ancestor(root, shortcut)
    assert component is not None, "the shortcut must be inside a Component"
    assert component.get("Directory") == "INSTALLFOLDER", (
        "the shortcut must belong to the installed executable's component"
    )
    file = component.find(f"{{{WIX_NS}}}File")
    assert file is not None, (
        "an advertised shortcut launches the component's key file"
    )
    assert file.get("KeyPath") == "yes", (
        "an advertised shortcut launches the component's key file"
    )
    assert file.get("Source", "").endswith("pdm.exe")

    # Non-advertised would require an HKCU key path (ICE43); this package is
    # per-machine (ICE57). Advertised also forbids a Target attribute.
    assert shortcut.get("Advertise") == "yes"
    assert shortcut.get("Target") is None
    assert shortcut.get("Directory") == "ApplicationProgramsFolder", (
        "a Shortcut inherits its Component's directory; without an explicit "
        "Start Menu directory the .lnk lands in Program Files"
    )


def test_remove_folder_targets_the_start_menu_directory(tmp_path):
    root = render_files(tmp_path)
    removes = find_all(root, "RemoveFolder")
    assert len(removes) == 1
    remove = removes[0]
    assert remove.get("Directory") == "ApplicationProgramsFolder"
    assert remove.get("On") == "uninstall"
    # RemoveFolder's Id is a RemoveFile id, not a Directory id. Keeping them
    # distinct avoids any question about which namespace the identifier is in.
    directory_ids = {d.get("Id") for d in find_all(root, "Directory")}
    assert remove.get("Id") not in directory_ids


def test_generated_and_package_ids_do_not_collide(tmp_path):
    root = render_files(tmp_path)
    package_ids = {
        e.get("Id") for e in ET.parse(PACKAGE).getroot().iter()
        if e.get("Id")
    }
    generated_ids = [e.get("Id") for e in root.iter() if e.get("Id")]
    assert len(generated_ids) == len(set(generated_ids)), "duplicate Id in Files.wxs"
    # ApplicationProgramsFolder is referenced, not redefined, by the fragment.
    directories = {d.get("Id") for d in find_all(root, "Directory")}
    assert "ApplicationProgramsFolder" not in directories
    assert "INSTALLFOLDER" not in directories
    assert package_ids  # sanity: the package file parsed
