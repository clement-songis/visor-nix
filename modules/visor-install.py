#!@python3@/bin/python3 -B

import fcntl
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from ctypes import CDLL
from dataclasses import dataclass

libc = CDLL("libc.so.6")
config = json.load(open("@configPath@", "r"))

esp = config["efiMountPoint"]
visor_dir = os.path.join(esp, "EFI", "visor")
kernel_dir = os.path.join(esp, "EFI", "nixos")
entries_dir = os.path.join(esp, "loader", "entries")
platform = config["efiPlatform"]
package_share = os.path.join(config["visorPath"], "share", "visor")

# Other boot loaders may share these directories: only touch our own files.
entry_prefix = "nixos-visor-"
# Files under \EFI\visor\ this module put there, so a removed option also
# removes its file while files from Visor itself (state, screenshots) stay.
manifest_path = os.path.join(visor_dir, "nixos-managed.json")


def tool(package: str, name: str) -> str:
    return os.path.join(config[package], "bin", name)


def write_atomic(dest: str, data: bytes) -> None:
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    tmp = dest + ".tmp"
    with open(tmp, "wb") as file:
        file.write(data)
        file.flush()
        os.fsync(file.fileno())
    os.replace(tmp, dest)


def install_efi(source: str, dest: str, sign: bool) -> None:
    """Copy an EFI image, signed with the local key when signing is on."""
    if sign and config["signing"]["enable"]:
        with tempfile.TemporaryDirectory() as tmpdir:
            signed = os.path.join(tmpdir, "signed.efi")
            subprocess.run(
                [
                    tool("sbsignPath", "sbsign"),
                    "--key",
                    config["signing"]["keyFile"],
                    "--cert",
                    config["signing"]["certFile"],
                    "--output",
                    signed,
                    source,
                ],
                check=True,
                stdout=subprocess.DEVNULL,
            )
            write_atomic(dest, open(signed, "rb").read())
    else:
        write_atomic(dest, open(source, "rb").read())


def encrypt(source: str, dest: str) -> None:
    sys.path.insert(0, os.path.join(package_share, "tools"))
    import visor_encrypt

    password = open(config["encryption"]["passwordFile"], "r").read().strip()
    tmp = dest + ".tmp"
    visor_encrypt.encrypt_file(source, tmp, password, config["encryption"]["iterations"])
    os.replace(tmp, dest)


@dataclass
class BootSpec:
    init: str
    kernel: str
    kernelParams: list[str]
    label: str
    initrd: str | None
    initrdSecrets: str | None
    specialisations: dict[str, "BootSpec"]


def read_boot_spec(boot_json: dict) -> BootSpec:
    spec = boot_json["org.nixos.bootspec.v1"]
    return BootSpec(
        init=spec["init"],
        kernel=spec["kernel"],
        kernelParams=spec["kernelParams"],
        label=spec["label"],
        initrd=spec.get("initrd"),
        initrdSecrets=spec.get("initrdSecrets"),
        specialisations={
            name: read_boot_spec(sub)
            for name, sub in boot_json.get("org.nixos.specialisation.v1", {}).items()
        },
    )


def profile_path(profile: str, generation: int | None = None) -> str:
    base = profile if generation is None else f"{profile}-{generation}-link"
    if profile == "system":
        return os.path.join("/nix/var/nix/profiles", base)
    return os.path.join("/nix/var/nix/profiles/system-profiles", base)


def get_profiles() -> list[str]:
    profiles_dir = "/nix/var/nix/profiles/system-profiles"
    names = os.listdir(profiles_dir) if os.path.isdir(profiles_dir) else []
    return ["system"] + sorted(name for name in names if not name.endswith("-link"))


def get_generations(profile: str) -> list[int]:
    output = subprocess.check_output(
        [
            tool("nixPath", "nix-env"),
            "--list-generations",
            "-p",
            profile_path(profile),
            "--option",
            "build-users-group",
            "",
        ],
        universal_newlines=True,
    )
    generations = [int(line.split()[0]) for line in output.splitlines()]
    if config["configurationLimit"] is not None:
        generations = generations[-config["configurationLimit"] :]
    return generations


@dataclass
class Generation:
    profile: str
    number: int
    specialisation: str | None
    spec: BootSpec

    @property
    def stem(self) -> str:
        name = f"{entry_prefix}{self.profile}-{self.number}"
        if self.specialisation is not None:
            name += f"-{self.specialisation}"
        return re.sub(r"[^A-Za-z0-9._-]", "_", name)

    @property
    def title(self) -> str:
        title = "NixOS"
        if self.profile != "system":
            title += f" [{self.profile}]"
        if self.specialisation is not None:
            title += f" ({self.specialisation})"
        return title


def collect_generations() -> list[Generation]:
    """Every generation to list, newest first."""
    result = []
    for profile in get_profiles():
        for number in reversed(get_generations(profile)):
            path = os.path.join(profile_path(profile, number), "boot.json")
            spec = read_boot_spec(json.load(open(path, "r")))
            result.append(Generation(profile, number, None, spec))
            for name, sub in spec.specialisations.items():
                result.append(Generation(profile, number, name, sub))
    return result


def copy_boot_file(store_path: str, kind: str, wanted: set[str]) -> str:
    """Copy a kernel or initrd to the ESP once; return its ESP path."""
    name = f"{os.path.basename(os.path.dirname(store_path))}-{os.path.basename(store_path)}"
    encrypted = config["encryption"]["enable"]
    if encrypted:
        name += ".venc"
    dest = os.path.join(kernel_dir, name)
    if not os.path.exists(dest):
        if encrypted:
            with tempfile.TemporaryDirectory() as tmpdir:
                plain = os.path.join(tmpdir, "plain")
                install_efi(store_path, plain, kind == "kernel")
                encrypt(plain, dest)
        else:
            install_efi(store_path, dest, kind == "kernel")
    wanted.add(name)
    return f"/EFI/nixos/{name}"


def boot_files(gen: Generation, wanted: set[str]) -> tuple[str, str | None]:
    spec = gen.spec
    linux = copy_boot_file(spec.kernel, "kernel", wanted)
    if spec.initrd is None:
        return linux, None
    initrd = copy_boot_file(spec.initrd, "initrd", wanted)
    if spec.initrdSecrets is not None:
        if config["encryption"]["enable"]:
            raise SystemExit("visor: initrd secrets cannot be appended to an encrypted initrd")
        # Secrets are appended to a private copy, never to a shared initrd.
        name = f"{os.path.basename(initrd)}-secrets-{gen.stem}"
        dest = os.path.join(kernel_dir, name)
        shutil.copyfile(os.path.join(kernel_dir, os.path.basename(initrd)), dest)
        subprocess.run([spec.initrdSecrets, dest], check=True)
        wanted.add(name)
        initrd = f"/EFI/nixos/{name}"
    return linux, initrd


def options(gen: Generation) -> str:
    return " ".join([f"init={gen.spec.init}"] + gen.spec.kernelParams)


def existing_entry(stem: str) -> str | None:
    """The current file of an entry, keeping its boot counter if it has one."""
    for name in os.listdir(entries_dir):
        if name == f"{stem}.conf" or (name.startswith(f"{stem}+") and name.endswith(".conf")):
            return name
    return None


def write_bls_entries(generations: list[Generation], wanted_files: set[str]) -> None:
    wanted_entries: set[str] = set()
    for gen in generations:
        linux, initrd = boot_files(gen, wanted_files)
        lines = [
            f"title {gen.title}",
            f"version Generation {gen.number} {gen.spec.label}",
            f"linux {linux}",
        ]
        if initrd is not None:
            lines.append(f"initrd {initrd}")
        lines += [f"options {options(gen)}", "sort-key nixos"]

        name = existing_entry(gen.stem)
        if name is None:
            counter = f"+{config['bootCounting']['tries']}" if config["bootCounting"]["enable"] else ""
            name = f"{gen.stem}{counter}.conf"
        write_atomic(os.path.join(entries_dir, name), ("\n".join(lines) + "\n").encode())
        wanted_entries.add(name)

    for name in os.listdir(entries_dir):
        if name.startswith(entry_prefix) and name not in wanted_entries:
            os.remove(os.path.join(entries_dir, name))


def conf_quote(value: str) -> str:
    return f'"{value}"' if " " in value else value


def conf_entries(generations: list[Generation], wanted_files: set[str]) -> str:
    """Generations as boot.conf entry blocks, for keys BLS cannot carry."""
    blocks = []
    for gen in generations:
        linux, initrd = boot_files(gen, wanted_files)
        lines = [
            f"    name = {conf_quote(f'{gen.title} - Generation {gen.number}')}",
            f"    kernel = {linux.replace('/', chr(92))}",
        ]
        if initrd is not None:
            lines.append(f"    initrd = {initrd.replace('/', chr(92))}")
        lines.append(f'    cmdline = "{options(gen)}"')
        if config["encryption"]["enable"]:
            lines.append("    encrypted = 1")
        if config["luks"]["enable"]:
            lines += [
                "    luks = 1",
                f"    luks_preset = {config['luks']['preset']}",
                f"    luks_confirm = {int(config['luks']['confirm'])}",
                f"    luks_verbose = {int(config['luks']['verbose'])}",
            ]
        blocks.append("entry {\n" + "\n".join(lines) + "\n}\n")
    return "\n".join(blocks)


def install_entries() -> str:
    """Install the generations; return the boot.conf entry blocks, if any."""
    os.makedirs(kernel_dir, exist_ok=True)
    os.makedirs(entries_dir, exist_ok=True)
    wanted_files: set[str] = set()
    generations = collect_generations()

    if config["entryFormat"] == "bls":
        write_bls_entries(generations, wanted_files)
        blocks = ""
    else:
        write_bls_entries([], wanted_files)
        blocks = conf_entries(generations, wanted_files)

    # \EFI\nixos is shared with other NixOS boot loaders: drop only what no
    # loader entry left on the ESP points at.
    referenced = set(wanted_files)
    for name in os.listdir(entries_dir):
        if name.endswith(".conf"):
            for line in open(os.path.join(entries_dir, name), "r", errors="replace"):
                match = re.match(r"\s*(linux|initrd|efi)\s+/EFI/nixos/(\S+)", line, re.I)
                if match:
                    referenced.add(match.group(2))
    for name in os.listdir(kernel_dir):
        path = os.path.join(kernel_dir, name)
        if os.path.isfile(path) and name not in referenced and "-" in name:
            os.remove(path)
    return blocks


def install_loader() -> str:
    """Install Visor; return the loader path for the boot entry."""
    visor_efi = os.path.join(config["visorPath"], config["efiFile"])

    if config["shim"] is not None:
        install_efi(visor_efi, os.path.join(visor_dir, f"grub{platform}.efi"), True)
        install_efi(config["shim"], os.path.join(visor_dir, f"shim{platform}.efi"), False)
        loader = f"shim{platform}.efi"
        stale = [f"visor_{platform}.efi"]
    else:
        install_efi(visor_efi, os.path.join(visor_dir, f"visor_{platform}.efi"), True)
        loader = f"visor_{platform}.efi"
        stale = [f"shim{platform}.efi", f"grub{platform}.efi"]
    for name in stale:
        if os.path.exists(os.path.join(visor_dir, name)):
            os.remove(os.path.join(visor_dir, name))

    if config["efiInstallAsRemovable"]:
        boot_dir = os.path.join(esp, "EFI", "BOOT")
        removable = f"BOOT{platform.upper()}.EFI"
        if config["shim"] is not None:
            install_efi(config["shim"], os.path.join(boot_dir, removable), False)
            install_efi(visor_efi, os.path.join(boot_dir, f"grub{platform}.efi"), True)
        else:
            install_efi(visor_efi, os.path.join(boot_dir, removable), True)

    return loader


def install_assets() -> None:
    """Bundled assets, then user files over them, tracked in the manifest."""
    files: dict[str, tuple[str, bool]] = {}
    for asset in ["icons", "backgrounds"]:
        for name in os.listdir(os.path.join(package_share, asset)):
            files[f"{asset}/{name}"] = (os.path.join(package_share, asset, name), False)
    files["logo.png"] = (os.path.join(package_share, "logo.png"), False)
    for dest, source in config["files"].items():
        files[dest.strip("/")] = (source, False)
    if config["drivers"] is not None:
        for name in os.listdir(config["drivers"]):
            files[f"drivers/{name}"] = (os.path.join(config["drivers"], name), True)

    previous = []
    if os.path.exists(manifest_path):
        previous = json.load(open(manifest_path, "r"))
    for rel in previous:
        if rel not in files:
            path = os.path.join(visor_dir, rel)
            if os.path.exists(path):
                os.remove(path)

    for rel, (source, is_efi) in files.items():
        dest = os.path.join(visor_dir, rel)
        if is_efi:
            install_efi(source, dest, True)
        else:
            write_atomic(dest, open(source, "rb").read())
    write_atomic(manifest_path, json.dumps(sorted(files)).encode())


def esp_disk_and_partition() -> tuple[str, str]:
    # From sysfs rather than lsblk, which needs udev data that image builders
    # and early installs lack.
    source = subprocess.check_output(
        [tool("utilLinuxPath", "findmnt"), "-no", "SOURCE", "--target", esp],
        universal_newlines=True,
    ).strip()
    name = os.path.basename(os.path.realpath(source))
    block = os.path.realpath(os.path.join("/sys/class/block", name))
    partition = open(os.path.join(block, "partition"), "r").read().strip()
    disk = os.path.basename(os.path.dirname(block))
    return f"/dev/{disk}", partition


def install_boot_entry(loader: str) -> None:
    if not config["canTouchEfiVariables"]:
        return
    if not os.path.isdir("/sys/firmware/efi/efivars"):
        print("visor: EFI variables are not available, no boot entry created", file=sys.stderr)
        return

    loader_path = f"\\EFI\\visor\\{loader}"
    efibootmgr = tool("efiBootMgrPath", "efibootmgr")
    listing = subprocess.check_output([efibootmgr, "-v"], universal_newlines=True)

    up_to_date = False
    for line in listing.splitlines():
        match = re.match(r"Boot([0-9A-Fa-f]{4})\*?\s+Visor\s", line)
        if not match:
            continue
        if loader_path.lower() in line.lower():
            up_to_date = True
        else:
            subprocess.run([efibootmgr, "-q", "-b", match.group(1), "-B"], check=True)
    if up_to_date:
        return

    disk, partition = esp_disk_and_partition()
    subprocess.run(
        [
            efibootmgr,
            "-q",
            "--create",
            "--disk",
            disk,
            "--part",
            partition,
            "--label",
            "Visor",
            "--loader",
            loader_path,
        ],
        check=True,
    )


def main() -> None:
    os.makedirs("/run/lock", exist_ok=True)
    with open("/run/lock/visor-install.lock", "w") as lock:
        # Two switches at once would interleave writes to the ESP.
        fcntl.flock(lock, fcntl.LOCK_EX)
        try:
            loader = install_loader()
            install_assets()
            blocks = install_entries()
            parts = [config["bootConf"]["settings"], blocks, config["bootConf"]["entries"]]
            boot_conf = "\n".join(part.strip("\n") + "\n" for part in parts if part.strip())
            write_atomic(os.path.join(visor_dir, "boot.conf"), boot_conf.encode())
            for dest, source in config["additionalFiles"].items():
                write_atomic(os.path.join(esp, dest), open(source, "rb").read())
            install_boot_entry(loader)
        finally:
            # FAT32 has little crash recovery: flush everything before returning.
            fd = os.open(esp, os.O_RDONLY)
            if libc.syncfs(fd) != 0:
                print(f"visor: could not sync {esp}", file=sys.stderr)
            os.close(fd)


if __name__ == "__main__":
    main()
