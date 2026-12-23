#!/usr/bin/env python3
"""Return an offline Arch Linux ARM root to its original init stratum."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


def require(condition, message):
    if not condition:
        raise ValueError(message)


def directory(path):
    require(not path.is_symlink() and path.is_dir(), f"expected a directory at {path}")
    return path


def regular(path):
    require(not path.is_symlink() and path.is_file(), f"expected a regular file at {path}")
    return path


def inside(root, name):
    parts = name.split("/")
    require(all(p not in ("", ".", "..") for p in parts), f"invalid relative path {name}")
    for part in parts[:-1]:
        root = root / part
        require(not root.is_symlink(), f"refusing symlink parent {root}")
    return root / parts[-1]


def offline(root):
    require(os.geteuid() == 0, "run from a Linux rescue system as root")
    require(root != Path("/"), "refusing the active root")
    require(not re.search(r"[\\\s]", str(root)), "unsafe mount path")
    device = root.stat().st_dev
    require(device != os.stat("/").st_dev, "refusing the active filesystem")
    dev = f"{os.major(device)}:{os.minor(device)}"
    mounts = [line.split() for line in Path("/proc/self/mountinfo").read_text().splitlines()]
    matches = [m for m in mounts if m[2] == dev]
    require(len(matches) == 1 and matches[0][3:5] == ["/", str(root)],
            "mount the entire offline filesystem exactly once")
    mount = matches[0]
    require(mount[mount.index("-") + 1] == "ext4", "expected ext4")
    require(not any(m[4].startswith(str(root) + "/") for m in mounts),
            "unmount all filesystems under the target, including home and EFI")
    for line in Path("/proc/swaps").read_text().splitlines()[1:]:
        require(not line.split()[0].startswith(str(root) + "/"), "target swap is active")


def config_value(text, key):
    values = re.findall(r"^" + key + r"[ \t]*=[ \t]*(.*)$", text, re.M)
    require(len(values) == 1, f"missing or ambiguous {key} in bedrock.conf")
    return values[0].strip()


def inspect(root):
    offline(root)
    br = directory(root / "bedrock")
    require(not os.path.lexists(br / "complete-hijack-install"), "hijack is incomplete")
    strata = directory(br / "strata")
    alias = strata / "hijacked"
    name = os.readlink(alias) if alias.is_symlink() else "hijacked"
    require(re.fullmatch(r"[a-zA-Z0-9_-]+", name) and name != "bedrock", "invalid hijacked alias")
    src = directory(strata / name)
    conf = regular(directory(br / "etc") / "bedrock.conf").read_text()
    require(os.getxattr(root, "user.bedrock.stratum") == b"bedrock", "not a Bedrock root")
    require(os.getxattr(src, "user.bedrock.stratum") == name.encode(), "wrong stratum identity")
    release = regular(inside(src, "usr/lib/os-release")).read_text()
    require(re.search(r'^ID="?arch"?$', release, re.M), "only Arch Linux ARM is supported")
    directory(root / "boot")
    directory(src / "etc")
    directory(root / "etc")
    for file in ("fstab", "passwd", "group"):
        regular(root / "etc" / file)
    for link in ("bin", "sbin", "lib"):
        require(os.readlink(src / link) == "usr/" + ("lib" if link == "lib" else "bin"),
                f"unsupported Arch layout at {link}")
    require(os.readlink(inside(src, "usr/bin/init")) == "../lib/systemd/systemd", "expected systemd init")
    systemd = regular(inside(src, "usr/lib/systemd/systemd"))
    require(os.access(systemd, os.X_OK), "systemd is not executable")
    modules = directory(directory(root / "lib") / "modules")
    require(any(modules.iterdir()), "missing kernel modules")
    require(not any(directory(src / "usr/lib/modules").iterdir()), "conflicting local kernel modules")
    shared = {v.strip() for v in config_value(conf, "share").split(",")}
    require(shared == set("/boot /dev /home /lib/modules /media /mnt /proc /root /run /sys /tmp".split()),
            "custom shared paths require manual recovery")
    if os.path.lexists(br / "swapfile"):
        regular(br / "swapfile")
    elif re.search(r"^\s*/(?:bedrock/)?swapfile\s", (root / "etc/fstab").read_text(), re.M):
        raise ValueError("fstab requires a missing /bedrock/swapfile")
    print(f"Restore {name} on {root}. Keep /boot, /home and shared directories in place.")
    return src, conf, modules, {p[1:] for p in shared} | {"bedrock", "swapfile"}


def copy(source, dest):
    subprocess.run(["/usr/bin/cp", "-aT", "--", source, dest], check=True)


def clean_config(stage, conf):
    etc = stage / "etc"
    for base in (etc, inside(stage, "usr/local/share/dbus-1")):
        if base.is_symlink() or not base.exists():
            continue
        for parent, dirs, files in os.walk(base):
            for name in dirs + files:
                link = Path(parent) / name
                if link.is_symlink() and os.readlink(link).startswith("/bedrock/"):
                    link.unlink()
    zone = config_value(conf, "timezone")
    if zone and not os.path.lexists(etc / "localtime"):
        zonefile = inside(stage, "usr/share/zoneinfo/" + zone)
        require(zonefile.is_file() and zonefile.resolve().is_relative_to(stage), "invalid timezone")
        (etc / "localtime").symlink_to("/usr/share/zoneinfo/" + zone)
    for name in ("fstab", "passwd", "shells", "login.defs", "sudoers", "profile", "zprofile", "zshenv",
                 "zsh/zprofile", "zsh/zshenv", "dkms/framework.conf"):
        path = inside(etc, name)
        if not os.path.lexists(path):
            continue
        old = regular(path).read_bytes()
        new = re.sub(rb"(?m)^# Automatically added by (?:Bedrock Linux|Asahi Bedrock)\n"
                     rb"(?:\. |#include )/bedrock/[^\n]+\n?", b"", old)
        if name == "fstab":
            new = re.sub(rb"(?m)^([ \t]*)/bedrock/swapfile(?=[ \t]+\S+[ \t]+swap(?:[ \t]|$))",
                         rb"\1/swapfile", new)
        if name == "passwd":
            def shell(match):
                binary = match[1].decode()
                executable = inside(stage, "usr/bin/" + binary)
                require(executable.resolve().is_relative_to(stage) and os.access(executable, os.X_OK),
                        f"missing local login shell {binary}")
                return b":/usr/bin/" + match[1]
            new = re.sub(rb"(?m):/bedrock/cross/bin/([^/\n:]+)$", shell, new)
        elif name == "shells":
            new = re.sub(rb"(?m)^/bedrock/.*\n?", b"", new)
        elif name == "login.defs":
            new = re.sub(rb"/bedrock/(?:cross/(?:pin/)?)?bin:?", b"", new)
            new = re.sub(rb"(?m)^(ENV_(?:SU)?PATH\s+.*):$", rb"\1", new)
        if old != new:
            require(path.stat().st_nlink == 1, f"unexpected hard link at {path}")
            path.write_bytes(new)


def uninstall(root):
    src, conf, modules, keep = inspect(root)
    work = Path(tempfile.mkdtemp(prefix=".asahi-removed-", dir=root))
    print(f"Retained files: {work}", flush=True)
    stage, previous = work / "new", work / "previous"
    previous.mkdir()
    try:
        copy(src, stage)
        copy(modules, stage / "usr/lib/modules")
        for entry in config_value(conf, "etc").split(","):
            name = entry.strip()
            source = inside(root / "etc", name)
            dest = inside(stage / "etc", name)
            if os.path.lexists(dest):
                require(dest.is_symlink() or dest.is_file(), f"unexpected directory at {dest}")
                dest.unlink()
            if os.path.lexists(source):
                require(source.is_symlink() or source.is_file(), f"invalid global file {source}")
                dest.parent.mkdir(parents=True, exist_ok=True)
                copy(source, dest)
        clean_config(stage, conf)
        entries = [p for p in stage.iterdir() if p.name not in keep]
        for entry in entries:
            require(entry.name not in (work.name, "bedrock") and not entry.name.startswith(".asahi-"),
                    f"unexpected root entry {entry}")
        os.sync()
    except BaseException:
        shutil.rmtree(work)
        raise

    attrs = {key: os.getxattr(root, key) for key in os.listxattr(root)
             if key.startswith("user.bedrock.")}
    moves = []

    def move(source, dest):
        require(not os.path.lexists(dest), f"destination exists: {dest}")
        source.rename(dest)
        moves.append((dest, source))

    # preserve the swap inode and all secondary strata, even on a failed switch
    try:
        for entry in sorted(entries, key=lambda p: p.name == "sbin"):
            dest = root / entry.name
            if os.path.lexists(dest):
                move(dest, previous / entry.name)
            move(entry, dest)
        if os.path.lexists(root / "swapfile"):
            move(root / "swapfile", previous / "swapfile")
        if (root / "bedrock/swapfile").exists():
            move(root / "bedrock/swapfile", root / "swapfile")
        move(root / "bedrock", previous / "bedrock")
        for key in attrs:
            os.removexattr(root, key)
        os.sync()
    except BaseException:
        for dest, source in reversed(moves):
            dest.rename(source)
        for key, value in attrs.items():
            os.setxattr(root, key, value)
        os.sync()
        raise
    print("Arch root restored. Keep the retained directory until you verify boot and login.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mount", type=Path)
    parser.add_argument("--apply", action="store_true", help="switch to the original Arch root")
    args = parser.parse_args()
    try:
        root = args.mount.resolve(strict=True)
        if args.apply:
            uninstall(root)
        else:
            inspect(root)
            print("Inspection only. No files changed.")
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"uninstall: {error}")
