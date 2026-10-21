#!/usr/bin/env python3

from dataclasses import dataclass, asdict
from pathlib import Path
from typing import List, Optional, Callable, Dict, Literal
from urllib.parse import urlparse

import argparse
import builtins
import glob
import importlib.util
import inspect
import json
import os
import pydoc
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import traceback
import urllib.request
import uuid

#### Schemas


@dataclass
class CachedVersionsSchema:
    installed: Optional[str | Literal[True]] = (
        None  # True if installing a "rolling-release" program. In this case installed != cached is always true.
    )
    cached: Optional[str] = None
    installed_files: List[str] = None

    def __post_init__(self):
        if self.installed_files is None:
            self.installed_files = []

    @classmethod
    def from_dict(cls, data: dict) -> "CachedVersionsSchema":
        return cls(installed=data.get("installed"), cached=data.get("cached"), installed_files=data.get("installed_files", []))

    def to_dict(self) -> dict:
        return asdict(self)


@dataclass
class MetadataSchema:
    versions: Dict[str, CachedVersionsSchema]
    delete_later: List[str]

    @classmethod
    def from_dict(cls, data: dict) -> "MetadataSchema":
        versions_data = data.get("versions", {})
        versions = {
            k: CachedVersionsSchema.from_dict(v) for k, v in versions_data.items()
        }
        delete_later = data.get("delete_later", [])
        return cls(versions=versions, delete_later=delete_later)

    def to_dict(self) -> dict:
        return {
            "versions": {k: v.to_dict() for k, v in self.versions.items()},
            "delete_later": self.delete_later,
        }


#### Constants

ANSI_RESET = "\033[0m"
ANSI_GRAY = "\033[90m"
ANSI_GREEN = "\033[92m"
ANSI_YELLOW = "\033[93m"

try:
    ORIGINAL_WORKDIR = os.getcwd()
except FileNotFoundError:
    ORIGINAL_WORKDIR = os.path.expanduser("~")
CONFIG_PATH = os.path.expanduser("~/.config/pm")

#### Manager objects


class Package:
    func: Callable[["Package"], None]
    name: str
    tags: List[str]
    readable_name: Optional[str]
    requires: Optional[List[str]]
    installing_version: Optional[
        str | Literal[True]
    ]  # True if installing a "rolling-release" program
    cached_versions: CachedVersionsSchema

    def __init__(
        self,
        func: Callable[["Package"], None],
        *,
        name: str,
        enabled: bool = True,
        tags: Optional[List[str]] = None,
        readable_name: Optional[str] = None,
        version: Optional[Callable[["Package"], str] | str] = None,
        requires: Optional[List[str]] = None,
        clean_before_install: bool = True,
        create_pkg_dir: bool = True,
    ) -> None:
        """Initialize Package.

        Args:
            func: A callable that will be invoked when the package is installed.
                  It receives the Package instance.
            name: The package name, used for directory lookup and metadata.
            enabled: If False, then this package will be ignored
            tags: Optional list of tags for filtering packages.
            readable_name: Optional human-readable name; defaults to *name* if not provided.
            version: Optional version string or callable returning version string.
            requires: Optional list of package names that this package depends on.
            clean_before_install: If True, and the package installation directory is not empty,
                                  the user will be prompted to remove all existing contents before
                                  calling the install function. Defaults to True.
            create_pkg_dir: If True, create the package directory and change into it before calling
                            the install function. If False, change into ORIGINAL_WORKDIR without
                            creating any directory. Defaults to True.
        """
        assert enabled  # should be handled in Manager.package
        self.func = func
        self.name = name
        self.tags: List[str] = tags if tags is not None else []
        self.readable_name = readable_name if readable_name is not None else name
        self.requires: Optional[List[str]] = requires
        self.installing_version = None
        self.cached_versions = CachedVersionsSchema()
        self._version_expr = version  # value or callable
        self.clean_before_install = clean_before_install
        self.create_pkg_dir = create_pkg_dir

    def install(self, force: bool = False) -> None:
        """Install the package, optionally forcing reinstallation if *force* is True."""
        if (
            not force
            and self.cached_versions.installed is not None
            and self.cached_versions.installed == self.cached_versions.cached
        ):
            return
        try:
            self.installing_version = self._get_current_version()
        except Exception as e:
            traceback.print_exc()
            if m._interactive_ask(
                "Failed to get current version, use older cached version?",
                self.cached_versions.cached,
                always=True,
            ):
                self.installing_version = self.cached_versions.cached
            else:
                raise RuntimeError("Failed to install: cannot get current version")
        if self.installing_version is None:
            self.installing_version = True
        package_dir = os.path.join(m.datadir, self.name)
        if self.create_pkg_dir:
            os.makedirs(package_dir, exist_ok=True)
            if (
                self.clean_before_install
                and not m._skip_clean
                and self.cached_versions.installed is not None
                and len(os.listdir(package_dir)) > 0
                and m._interactive_ask("Clean before install", package_dir)
            ):
                m.log(f"Cleaning {package_dir}")
                for entry in os.listdir(package_dir):
                    full_path = os.path.join(package_dir, entry)
                    if os.path.isdir(full_path):
                        shutil.rmtree(full_path)
                    else:
                        os.remove(full_path)
        try:
            target = package_dir if self.create_pkg_dir else ORIGINAL_WORKDIR
            m.log(f"cd {target}")
            os.chdir(target)
            m._current_package = self
            self.cached_versions.installed_files = []
            self.func(self)
        finally:
            m._current_package = None
            os.chdir(ORIGINAL_WORKDIR)
        if self.installing_version is True:
            self.cached_versions.installed = True
            self.cached_versions.cached = None
        elif self.installing_version is not None:
            self.cached_versions.installed = self.installing_version
            self.cached_versions.cached = self.installing_version

    def _get_current_version(self) -> Optional[str]:
        """Return the current version string by evaluating the version expression, or None."""
        if self._version_expr is None:
            return None
        if callable(self._version_expr):
            return self._version_expr(self)
        return self._version_expr

    def uninstall(self, force: bool = False) -> None:
        """Remove installed files and, if *create_pkg_dir* is True, the package directory."""
        files = self.cached_versions.installed_files
        if self.create_pkg_dir:
            pkg_dir = os.path.join(m.datadir, self.name)
            files.append(pkg_dir)
        if not m._interactive_ask(
            f"Delete installed files for '{self.name}'", files, always=force
        ):
            return
        for f in self.cached_versions.installed_files:
            if os.path.exists(f):
                try:
                    shutil.rmtree(pkg_dir)
                except:
                    pass
        self.cached_versions.installed = None
        self.cached_versions.installed_files = []


class Manager:
    datadir: str

    def __init__(self) -> None:
        self._pkg_json_path = os.path.join(CONFIG_PATH, "pkg.json")
        self._current_package: Optional[Package] = None
        self._packages: Dict[str, Package] = {}
        self._package_versions: Dict[str, dict] = {}
        self._delete_later: List[str] = []
        self._interactive: bool = False
        self._skip_downloads: bool = False
        self._skip_clean: bool = False
        self.datadir = CONFIG_PATH

    #### Definitions

    def package(self, **kwargs) -> Callable:
        """Register a decorator for a package with given *kwargs* (name, tags, version). See [Package.__init__]. The inner function will be called with the package on install."""

        if not kwargs.get("enabled", True):

            def noop(func: Callable[[Package], None]) -> None:
                return None

            return noop

        def decorator(func: Callable[[Package], None]) -> Callable[[Package], None]:
            pkg = Package(func, **kwargs)
            self._packages[pkg.name] = pkg
            data = self._package_versions.get(pkg.name)
            if isinstance(data, dict):
                pkg.cached_versions.installed = data.get("installed")
                pkg.cached_versions.cached = data.get("cached")
            return func

        return decorator

    #### Log

    def log(self, s: str):
        """Print *s* to stdout in gray."""
        print(f"{ANSI_GRAY}{s}{ANSI_RESET}")

    def warn(self, s: str):
        """Print *s* to stdout in yellow."""
        print(f"{ANSI_YELLOW}{s}{ANSI_RESET}")

    def info(self, s: str):
        """Print *s* to stdout in yellow."""
        print(f"{ANSI_GREEN}{s}{ANSI_RESET}")

    def _interactive_ask(
        self,
        action: str,
        arg: Optional[str | list[str]] = None,
        *,
        always: bool = False,
    ) -> bool:
        if not always and not self._interactive:
            return True
        prompt = f"{ANSI_YELLOW}{action}:{ANSI_RESET}"
        if arg is not None:
            if isinstance(arg, list):
                for item in arg:
                    prompt += "\n- "
                    prompt += item
                prompt += "\n"
            elif "\n" in arg:
                prompt += f"\n{arg}\n"
            else:
                prompt += f" {arg} "
        else:
            prompt += " "
        prompt += f"{ANSI_YELLOW}[y/N]{ANSI_RESET} "
        if input(prompt).lower() not in ("y", "yes"):
            return False
        return True

    #### Process execution

    def run(
        self, args: list, *, interactive: bool = True, **kwargs
    ) -> subprocess.CompletedProcess:
        """Execute `*args`, `**kwargs` via `subprocess.run` and return the CompletedProcess."""
        if interactive and not self._interactive_ask("Run command", " ".join(args)):
            raise RuntimeError("User interrupted run command")
        self.log(" ".join(args))
        return subprocess.run(args, **kwargs)

    def bash(self, bash_source: str, *, safe: bool = True, **kwargs) -> bytes:
        """Executes bash with the *bash_source*, returning the stdout. The *bash_source* is automatically dedented before the call.

        If *safe* is True (default), then bash will be run with the `-xe` flag."""
        bash_source = textwrap.dedent(bash_source).strip()
        if not self._interactive_ask("Run bash", bash_source):
            raise RuntimeError("User interrupted run command")
        self.log(bash_source)
        args = ["bash"]
        if safe:
            args.append("-xe")
        args += ["-c", bash_source]
        return subprocess.check_output(args, **kwargs)

    #### Utils

    def _resolve_deps(self, names: List[str]) -> List[str]:
        """DFS to resolve all dependencies for the given package *names*, returning a topologically ordered list with duplicates removed."""
        visited: set[str] = set()
        result: List[str] = []

        def dfs(name: str) -> None:
            if name in visited:
                return
            if name not in self._packages:
                raise RuntimeError(f"Dependency '{name}' is not defined.")
            visited.add(name)
            pkg = self._packages[name]
            if pkg.requires:
                for dep in pkg.requires:
                    dfs(dep)
            result.append(name)

        for name in names:
            dfs(name)
        return result

    def install_appimage(self, source: str) -> None:
        """
        Install an AppImage package from *source* file. The AppImage is extracted and a .desktop entry is created.
        """
        pkg = self._current_package
        if pkg is None:
            raise RuntimeError("No current package set")
        source = os.path.realpath(source)

        if os.path.isfile(source):
            current_mode = os.stat(source).st_mode
            os.chmod(source, current_mode | stat.S_IXUSR)
        else:
            raise FileNotFoundError(source)

        desktop_dir = os.path.expanduser("~/.local/share/applications")
        icon_dir = os.path.expanduser("~/.local/share/icons")
        desktop_path = os.path.join(desktop_dir, f"{pkg.name}.desktop")

        os.makedirs(desktop_dir, exist_ok=True)
        os.makedirs(icon_dir, exist_ok=True)

        with tempfile.TemporaryDirectory() as tmp:
            os.chmod(source, 0o755)
            self.run(
                [source, "--appimage-extract"],
                cwd=tmp,
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )

            squashfs_root = os.path.join(tmp, "squashfs-root")
            if not os.path.isdir(squashfs_root):
                raise RuntimeError(
                    "Extraction did not produce expected 'squashfs-root' directory"
                )

            # Find icon files (png or svg) in the root of the extracted tree
            icons = []
            for ext in ("*.png", "*.svg"):
                icons.extend(glob.glob(os.path.join(squashfs_root, ext)))

            if not icons:
                raise RuntimeError(
                    "No icon files (.png/.svg) found in the AppImage root"
                )

            if len(icons) == 1:
                icon_src = icons[0]
            else:
                print("Choose icon: ")
                for idx, icon in enumerate(icons, start=1):
                    print(f" {idx}) {os.path.basename(icon)}")
                try:
                    selection = int(input().strip())
                    if selection < 1 or selection > len(icons):
                        raise ValueError
                except (ValueError, IndexError):
                    self.log("Invalid selection, using first icon.")
                    selection = 1
                icon_src = icons[selection - 1]

            icon_ext = os.path.splitext(icon_src)[1]  # e.g. .png
            icon_dst = os.path.join(icon_dir, f"{pkg.name}{icon_ext}")
            shutil.copy2(icon_src, icon_dst)
            pkg.cached_versions.installed_files.append(icon_dst)

            desktop_content = textwrap.dedent(f"""\
                [Desktop Entry]
                Name={pkg.readable_name}
                StartupWMClass={pkg.readable_name}
                Exec={source}
                Icon={icon_dst}
                Type=Application
                Terminal=false""")
            self.write(desktop_path, desktop_content)

    #### Filesystem operations

    def write(self, target: str, output: str | bytes):
        """Write the *output* to the *target* file."""
        with open(target, "w" + ("b" if isinstance(output, bytes) else "")) as f:
            f.write(output)
        if self._current_package:
            self._current_package.cached_versions.installed_files.append(os.path.abspath(target))

    def link(self, target: str, source: str):
        """Create a symbolic link from *source* file to *target* file."""
        target_path = Path(target)
        source_path = Path(source).absolute().resolve()

        if target_path.is_symlink():
            if target_path.resolve() == source_path:
                return
            else:
                if self._interactive_ask(
                    "Remove existing link", str(target_path), always=True
                ):
                    target_path.unlink(missing_ok=True)
                else:
                    raise RuntimeError(
                        f"Link {target} already exists but points to {target_path.resolve()} instead of {source_path}"
                    )

        if target_path.exists():
            raise RuntimeError(
                f"Cannot create link: {target} already exists and is not a symlink"
            )

        os.symlink(source_path, target_path)
        if self._current_package:
            self._current_package.cached_versions.installed_files.append(os.path.abspath(target))

    def link_in_dir(
        self,
        target: str,
        source_dir: str,
        *,
        executables_only: bool = False,
        prefix: str = "",
    ):
        """Create symlinks for all files in *source_dir* into *target* directory, with an optional *prefix*.

        If executables_only is True, only symlink entries that are executable
        (checked via os.access with os.X_OK).
        """
        os.makedirs(target, exist_ok=True)
        for entry in os.listdir(source_dir):
            source_path = os.path.join(source_dir, entry)
            if executables_only and not os.access(source_path, os.X_OK):
                continue
            target_path = os.path.join(target, prefix + entry)
            self.link(target_path, source_path)

    #### Extract

    def _extract_tar(self, target: str, source: str):
        target = os.path.normpath(target)
        with tarfile.open(source) as tar:
            members = tar.getmembers()
            top_level: Optional[str] = None
            top_level_is_dir = False
            for m in tar.getmembers():
                m_parts = Path(m.name).parts
                if len(m_parts) == 0:
                    continue
                if top_level is None:
                    if m.isdir():
                        # is dir when the top level directory itself is the name
                        top_level = m_parts[0]
                        top_level_is_dir = len(m_parts) == 1
                    elif len(m_parts) > 1:
                        # always dir if member is a non directory in a top level dir (i.e. ./file)
                        top_level = m_parts[0]
                        top_level_is_dir = True
                    else:
                        top_level_is_dir = False
                elif top_level != m_parts[0]:  # multiple top level paths
                    top_level = None
                    break

            if top_level is None:
                # multiple top-level entries exist
                os.makedirs(target, exist_ok=True)
                tar.extractall(target)
            elif top_level_is_dir:
                with tempfile.TemporaryDirectory() as tmp:
                    tar.extractall(tmp)
                    os.makedirs(target, exist_ok=True)
                    tmp_top_level = os.path.join(tmp, top_level)
                    for item in os.listdir(tmp_top_level):
                        # manually move toplevel/* to target/*
                        shutil.move(
                            os.path.join(tmp_top_level, item),
                            os.path.join(target, item),
                        )
            else:
                os.makedirs(target, exist_ok=True)
                tar.extractall(target)

    def _extract_nontar(self, target: str, source: str):
        target = os.path.normpath(target)
        with tempfile.TemporaryDirectory() as tmp:
            self.run(["7z", "x", source, f"-o{tmp}"])
            items = os.listdir(tmp)

            tmp_top_level = os.path.join(tmp, items[0])
            if len(items) == 1 and os.path.isdir(tmp_top_level):
                # Single top-level directory: move it to target
                os.makedirs(target, exist_ok=True)
                for item in os.listdir(tmp_top_level):
                    # manually move toplevel/* to target/*
                    shutil.move(
                        os.path.join(tmp_top_level, item), os.path.join(target, item)
                    )
            else:
                # Multiple top-level entries or a single file: extract into target
                os.makedirs(target, exist_ok=True)
                for item in items:
                    shutil.move(os.path.join(tmp, item), os.path.join(target, item))

    def extract(self, target: str, source: str) -> None:
        """Extract *source* archive into *target* directory using tarlib and falling back to the 7z command."""
        if not self._interactive_ask("Extract", f"{source} to {target}"):
            return None
        if tarfile.is_tarfile(source):
            result = self._extract_tar(target, source)
        else:
            result = self._extract_nontar(target, source)
        if self._current_package:
            target_norm = os.path.normpath(target)
            for root, dirs, files in os.walk(target_norm):
                for f in files:
                    self._current_package.cached_versions.installed_files.append(os.path.join(root, f))
        return result

    #### Downloads

    def github_ver(
        self,
        repo: str,
        re_pattern: Optional[str] = None,
        *,
        api_url: str = "https://api.github.com",
        all_releases: bool = False,
    ) -> str:
        """Return the latest release version tag from *repo* (optionally matching *re_pattern*, returning the 1st matched regex group if provided); with *all_releases* scan the full release list for the latest (or 1st *re_pattern* match)."""
        if all_releases:
            data = json.loads(self.dl_text(f"{api_url}/repos/{repo}/releases"))
            if re_pattern is None:
                return data[0].get("tag_name", "")
            for release in data:
                tag = release.get("tag_name", "")
                match = re.search(re_pattern, tag)
                if match and match.groups():
                    return match.group(1)
            raise RuntimeError(f"no release matches pattern '{re_pattern}'")
        data = json.loads(self.dl_text(f"{api_url}/repos/{repo}/releases/latest"))
        tag = data.get("tag_name", "")
        if re_pattern is None:
            return tag
        match = re.search(re_pattern, tag)
        if match and match.groups():
            return match.group(1)
        raise RuntimeError(f"tag {tag} does not match pattern /{re_pattern}/")

    def dl(
        self, target: Optional[str], source: str, *, delete_later: Optional[bool] = None
    ) -> str:
        """Download file from *source* URL to *target* file (or a temp file if *target* is None) and optionally mark for later deletion."""
        is_temporary = target is None
        if target is None:
            # Attempt to extract filename from the source URL
            parsed = urlparse(source)
            filename = os.path.basename(parsed.path) or uuid.uuid4().hex
            target = os.path.join(os.getcwd(), filename)
            if delete_later is None:
                delete_later = True

        if self._skip_downloads:
            return target

        self.run(["curl", "-C", "-", "-L", "-o", target, source])
        if delete_later and target not in self._delete_later:
            self._delete_later.append(target)
        if not is_temporary and self._current_package:
            self._current_package.cached_versions.installed_files.append(os.path.abspath(target))
        return target

    def dl_git(self, target: str, source: str, *, tag: Optional[str] = None) -> None:
        """Clone or update git repository in *source* URL into *target* directory and pull to latest commit.

        If *tag* is specified, the repository will be checked out at that tag.
        """
        if not os.path.exists(target):
            self.run(
                ["git", "clone", "--filter=tree:0", source, target], interactive=False
            )
            if tag is not None:
                self.run(["git", "-C", target, "checkout", tag], interactive=False)
            return
        if not os.path.isdir(os.path.join(target, ".git")):
            raise RuntimeError(f"Target {target} exists but is not a git repository")
        if tag is not None:
            current_tag_proc = self.run(
                ["git", "-C", target, "describe", "--tags", "--exact-match", "HEAD"],
                capture_output=True,
                text=True,
                interactive=False,
            )
            current_tag = (
                current_tag_proc.stdout.strip()
                if current_tag_proc.returncode == 0
                else None
            )
            if current_tag != tag:
                self.run(["git", "-C", target, "fetch", "--tags"], interactive=False)
                self.run(["git", "-C", target, "checkout", tag], interactive=False)
            return
        branch_proc = self.run(
            ["git", "-C", target, "rev-parse", "--abbrev-ref", "HEAD"],
            capture_output=True,
            text=True,
            interactive=False,
        )
        current_branch = branch_proc.stdout.strip()
        if current_branch == "master":
            self.run(["git", "-C", target, "pull"])
        else:
            self.run(["git", "-C", target, "fetch", "--tags"])
            newest_tag_proc = self.run(
                [
                    "git",
                    "-C",
                    target,
                    "for-each-ref",
                    "--sort=-creatordate",
                    "--format",
                    "%(refname:short)",
                    "refs/tags",
                ],
                capture_output=True,
                text=True,
                interactive=False,
            )
            newest_tag = newest_tag_proc.stdout.strip().splitlines()
            newest_tag = newest_tag[0] if newest_tag else None
            current_tag_proc = self.run(
                ["git", "-C", target, "describe", "--tags", "--exact-match", "HEAD"],
                capture_output=True,
                text=True,
                interactive=False,
            )
            current_tag = (
                current_tag_proc.stdout.strip()
                if current_tag_proc.returncode == 0
                else None
            )
            if newest_tag is not None and current_tag != newest_tag:
                if current_tag is not None:
                    self.warn(
                        f"current checked out tag {current_tag} is not the newest tag {newest_tag} for repo {source}"
                    )
                else:
                    self.warn(
                        f"HEAD not at a tag; newest tag is {newest_tag} for repo {source}"
                    )

    def dl_text(self, source: str) -> str:
        """Performs an HTTP GET request to *source* URL, returning the result of the HTTP request"""
        with urllib.request.urlopen(source) as response:
            return response.read().decode()


m = Manager()
builtins.m = m

#### Builtin pm packages

PM_DIR = os.path.dirname(os.path.abspath(__file__))

@m.package(name="pm", tags=["builtin"], version="0", clean_before_install=False, create_pkg_dir=False)
def _pm_install(pkg: Package) -> None:
    """Install pm itself to ~/.local/bin."""
    source = os.path.join(PM_DIR, "pm")
    dest = os.path.expanduser("~/.local/bin/pm")
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    m.link(dest, source)

@m.package(name="pm-completions", tags=["builtin"], version="0", requires=["pm"], clean_before_install=False, create_pkg_dir=False)
def _pm_completions_install(pkg: Package) -> None:
    """Install shell completions for pm."""
    completions_dir = os.path.join(PM_DIR, "completions")

    fish_dir = os.path.expanduser("~/.config/fish/completions")
    if os.path.isdir(fish_dir):
        m.link(os.path.join(fish_dir, "pm.fish"), os.path.join(completions_dir, "pm.fish"))

    bash_dir = os.path.expanduser("~/.bash-completion")
    if os.path.isdir(bash_dir):
        m.link(os.path.join(bash_dir, "pm"), os.path.join(completions_dir, "pm.bash"))

#### Metadata


def load_metadata() -> None:
    if os.path.exists(m._pkg_json_path):
        try:
            with open(m._pkg_json_path, "r") as f:
                data = json.load(f)
            metadata = MetadataSchema.from_dict(data)
            for name, pkg in m._packages.items():
                if name in metadata.versions:
                    pkg.cached_versions = metadata.versions[name]
            # Keep package_versions dict in sync for the decorator logic
            m._package_versions = {k: v.to_dict() for k, v in metadata.versions.items()}
            m._delete_later = metadata.delete_later
        except Exception:
            m._package_versions = {}
            m._delete_later = []
    else:
        m._package_versions = {}
        m._delete_later = []


def save_metadata() -> None:
    versions = {}
    for name, pkg in m._packages.items():
        versions[name] = pkg.cached_versions

    metadata = MetadataSchema(versions=versions, delete_later=list(set(m._delete_later)))
    data = metadata.to_dict()

    with open(m._pkg_json_path, "w") as f:
        json.dump(data, f, indent=4)


#### Commands


def run_edit(config_path: str) -> None:
    """Open the config file in $EDITOR."""
    editor = os.environ.get("EDITOR", "vi")
    subprocess.call([editor, config_path])


def run_install(
    *,
    packages: List[str],
    tags: Optional[List[str]] = None,
    force: bool = False,
    upgrade: bool = False,
    interactive: bool = False,
    force_version: Optional[str] = None,
) -> None:
    if not packages and not tags and not upgrade:
        raise RuntimeError("No packages or tags specified.")
    if force_version is not None:
        if len(packages) != 1:
            raise RuntimeError("--force-version requires exactly one package.")
        if upgrade:
            raise RuntimeError("--force-version cannot be combined with --upgrade.")

    if upgrade or (not packages and tags):
        target_names = list(m._packages.keys())
    else:
        target_names = packages
    m._interactive = interactive

    # Validate all requested names exist before resolving deps
    for name in target_names:
        if name not in m._packages:
            raise RuntimeError(f"Package '{name}' is not defined.")

    resolved = m._resolve_deps(target_names)

    for name in resolved:
        pkg = m._packages[name]
        if tags and not any(t in pkg.tags for t in tags):
            continue
        if upgrade:
            installed = pkg.cached_versions.installed
            cached = pkg.cached_versions.cached
            if installed is None or cached is None or installed == cached:
                continue  # not installed, or no version info, or already up to date
            pkg.install(force=True)
        else:
            if force_version is not None and name in packages:
                pkg._version_expr = force_version
            pkg.install(force=(force or force_version is not None))
        save_metadata()


def run_update(
    *,
    packages: List[str],
    tags: Optional[List[str]] = None,
    filter_installed: bool = False,
) -> None:
    target_names = list(packages if packages else m._packages.keys())

    # Validate all requested names exist before resolving deps
    for name in target_names:
        if name not in m._packages:
            m.warn(f"Package '{name}' is not defined.")
    target_names = [n for n in target_names if n in m._packages]
    if not target_names:
        return

    resolved = m._resolve_deps(target_names)

    for name in resolved:
        pkg = m._packages[name]
        if tags and not any(t in pkg.tags for t in tags):
            continue
        if filter_installed and pkg.cached_versions.installed is None:
            continue
        new_ver = pkg._get_current_version()
        if new_ver is not None:
            old_ver = pkg.cached_versions.cached
            pkg.cached_versions.cached = new_ver
            display_fn = m.log if new_ver == old_ver else m.info
            display_fn(
                f"Updated cached version for package '{name}': {old_ver} -> {new_ver}"
            )
        else:
            m.warn(f"Package '{name}': no version information, skipping.")

    save_metadata()


def run_list(names_only: bool = False, filter_installed: Optional[bool] = None) -> None:
    for name in sorted(m._packages.keys()):
        pkg = m._packages[name]
        installed = pkg.cached_versions.installed
        if filter_installed is True and installed is None:
            continue
        if filter_installed is False and installed is not None:
            continue
        if names_only:
            print(name)
            continue
        cached = pkg.cached_versions.cached
        ver_display = cached if cached is not None else "N/A"
        use_color = False
        color_on = ""
        if installed is not None and cached is not None:
            if installed == cached:
                use_color = True
                color_on = ANSI_GREEN
            else:
                use_color = True
                color_on = ANSI_YELLOW
        elif installed is True:
            use_color = True
            color_on = ANSI_YELLOW
        colored = f"{color_on}{name} {ver_display}" + (ANSI_RESET if use_color else "")
        tag_part = ""
        if pkg.tags:
            tag_part = " [" + " ".join(sorted(pkg.tags)) + "]"
        line = f"{colored}{tag_part}"
        print(line)


def run_docs() -> None:
    classes = [Package, Manager]
    lines = []
    for cls in classes:
        lines.append(cls.__name__)
        if cls.__doc__:
            doc_lines = cls.__doc__.splitlines()
            for dl in doc_lines:
                lines.append("  " + dl)
        # Include non‑private field annotations
        if hasattr(cls, "__annotations__"):
            for attr_name, attr_type in cls.__annotations__.items():
                if attr_name.startswith("_"):
                    continue
                if hasattr(attr_type, "__origin__"):
                    # generic alias e.g. List[str], Optional[str], Callable
                    type_str = str(attr_type)
                else:
                    # simple type (str, int, custom class, etc.)
                    type_str = getattr(attr_type, "__name__", str(attr_type))
                lines.append(f"  {attr_name}: {type_str}")
        for name, method in inspect.getmembers(cls, predicate=inspect.isfunction):
            if method.__module__ != __name__:
                continue
            if name.startswith("_") and method not in (
                Package.__init__,
            ):  # skip private methods
                continue
            sig_str = str(inspect.signature(method))
            lines.append(f"  {name}{sig_str}")
            if method.__doc__:
                doc_lines = method.__doc__.splitlines()
                for dl in doc_lines:
                    lines.append("    " + dl)
        lines.append("")
    print("\n".join(lines))


def run_clean() -> None:
    """Delete all files from delete_later list after prompting user."""
    if not m._delete_later:
        m.warn("No files to clean.")
        return
    if not m._interactive_ask("Delete", m._delete_later, always=True):
        return
    for path in m._delete_later:
        if os.path.exists(path):
            os.remove(path)
            m.log(f"Deleted {path}")
    m._delete_later.clear()
    save_metadata()


def run_list_files(packages: List[str]) -> None:
    """List all installed files for the specified packages."""
    for name in packages:
        if name not in m._packages:
            raise RuntimeError(f"Package '{name}' is not defined.")
        pkg = m._packages[name]
        files = pkg.cached_versions.installed_files
        if not files:
            continue
        for f in files:
            print(f)


def run_uninstall(packages: List[str], *, force: bool = False) -> None:
    """Remove all installed files and the package directory for a package."""
    for name in packages:
        if name not in m._packages:
            raise RuntimeError(f"Package '{name}' is not defined.")
        pkg = m._packages[name]
        pkg.uninstall(force=force)
        save_metadata()


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Run a config file with Manager exposed as 'm'"
    )
    parser.add_argument(
        "--config",
        help="Path to the config file (e.g., config.py)",
        default=os.path.join(CONFIG_PATH, "config.py"),
    )

    subparsers = parser.add_subparsers(dest="subcommand")

    parser_install = subparsers.add_parser("install", help="Install given packages")
    parser_install.add_argument(
        "packages",
        nargs="*",
        help="Names of packages to install (optional if using tags)",
    )
    parser_install.add_argument(
        "-t",
        "--tag",
        action="append",
        dest="tags",
        help="Filter by tag (may be specified multiple times)",
    )
    parser_install.add_argument(
        "-f",
        "--force",
        action="store_true",
        help="Force reinstall even if version unchanged",
    )
    parser_install.add_argument(
        "-u",
        "--upgrade",
        action="store_true",
        help="Reinstall all installed packages with an outdated version",
    )
    parser_install.add_argument(
        "-i",
        "--interactive",
        action="store_true",
        help="Prompt before executing any process during install",
    )
    parser_install.add_argument(
        "--skip-downloads",
        action="store_true",
        help="Skip any actual downloads (useful for testing)",
    )
    parser_install.add_argument(
        "--skip-clean",
        action="store_true",
        help="Skip cleaning package directory before install",
    )
    parser_install.add_argument(
        "--force-version",
        metavar="VERSION",
        help="Force install a single package at the given version, overriding the source version",
    )

    parser_update = subparsers.add_parser(
        "update", help="Update cached versions of packages"
    )
    parser_update.add_argument(
        "packages",
        nargs="*",
        help="Names of packages to update (optional if using tags)",
    )
    parser_update.add_argument(
        "-t",
        "--tag",
        action="append",
        dest="tags",
        help="Filter by tag (may be specified multiple times)",
    )
    parser_update.add_argument(
        "--installed",
        action="store_true",
        help="Only update packages that are currently installed",
    )

    parser_list = subparsers.add_parser("list", help="List all packages with versions")
    group = parser_list.add_mutually_exclusive_group()
    group.add_argument(
        "--installed",
        action="store_true",
        help="Only show installed packages",
    )
    group.add_argument(
        "--not-installed",
        action="store_true",
        help="Only show packages that are not installed",
    )
    parser_list.add_argument(
        "--names",
        action="store_true",
        help="Print only package names, without any formatting",
    )

    parser_docs = subparsers.add_parser(
        "docs", help="Show documentation for Package and Manager classes"
    )

    parser_clean = subparsers.add_parser(
        "clean", help="Delete all files marked for deletion (in delete_later)"
    )

    parser_edit = subparsers.add_parser("edit", help="Open the config file in $EDITOR")

    parser_list_files = subparsers.add_parser(
        "list-files", help="List installed files for given packages"
    )
    parser_list_files.add_argument(
        "packages",
        nargs="+",
        help="Names of packages to list files for",
    )

    parser_uninstall = subparsers.add_parser(
        "uninstall", help="Remove all installed files and package directory"
    )
    parser_uninstall.add_argument(
        "packages",
        nargs="+",
        help="Names of packages to uninstall",
    )
    parser_uninstall.add_argument(
        "-f",
        "--force",
        action="store_true",
        help="Force uninstall without prompting",
    )

    args = parser.parse_args()

    # Handle subcommands not requiring a config file.
    if args.subcommand == "docs":
        return run_docs()
    elif args.subcommand == "edit":
        return run_edit(args.config)

    if not args.config:
        print(
            "No config file provided. Use --config <file> to specify one.",
            file=sys.stderr,
        )
        os.exit(1)

    m._skip_downloads = getattr(args, "skip_downloads", False)
    m._skip_clean = getattr(args, "skip_clean", False)

    config_path = Path(args.config).resolve()
    config_dir = str(config_path.parent)
    sys.path.insert(0, config_dir)
    try:
        config_spec = importlib.util.spec_from_file_location("config", str(config_path))
        config_mod = importlib.util.module_from_spec(config_spec)
        sys.modules["config"] = config_mod
        config_spec.loader.exec_module(config_mod)
    finally:
        sys.path.remove(config_dir)

    # Load metadata after config is executed so packages are registered
    load_metadata()

    if args.subcommand == "install":
        run_install(
            packages=args.packages,
            tags=args.tags,
            force=args.force,
            upgrade=args.upgrade,
            interactive=args.interactive,
            force_version=args.force_version,
        )
    elif args.subcommand == "update":
        run_update(
            packages=args.packages, tags=args.tags, filter_installed=args.installed
        )
    elif args.subcommand == "list":
        filter_installed = None
        if args.installed:
            filter_installed = True
        elif args.not_installed:
            filter_installed = False
        run_list(names_only=args.names, filter_installed=filter_installed)
    elif args.subcommand == "clean":
        run_clean()
    elif args.subcommand == "list-files":
        run_list_files(args.packages)
    elif args.subcommand == "uninstall":
        run_uninstall(args.packages, force=args.force)
    else:
        if args.subcommand is None:
            print("No subcommand specified.", file=sys.stderr)
        else:
            print(f"Unknown subcommand: {args.subcommand}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
