# visor-nix

NixOS module and packages for [Visor](https://github.com/IO-ZetZor/Visor-BootManager),
a small graphical UEFI boot manager.

## Usage

```nix
{
  inputs.visor-nix.url = "github:clement-songis/visor-nix";

  outputs = { nixpkgs, visor-nix, ... }: {
    nixosConfigurations.my-host = nixpkgs.lib.nixosSystem {
      modules = [
        visor-nix.nixosModules.default
        {
          boot.loader.visor.enable = true;
          boot.loader.efi.canTouchEfiVariables = true;
        }
      ];
    };
  };
}
```

On every switch the module installs Visor to `\EFI\visor\`, copies each
generation's kernel and initrd to `\EFI\nixos\`, writes one
[BLS](https://uapi-group.org/specifications/specs/boot_loader_specification/)
entry per generation and specialisation to `\loader\entries\`, and creates a
`Visor` firmware boot entry. Visor folds the generations into a single NixOS
entry; `V` or Ctrl+arrow cycles through them. Windows and other systems are
auto-detected.

The `visor` command is installed too: `visor status`, `visor doctor`,
`visor features`, `visor config validate`, `visor convert`. Leave `install`,
`update`, `uninstall`, `sign` and `encrypt` to NixOS.

## Configuration

### `boot.conf`

`settings` holds the global keys of `boot.conf`, named as in the file:

```nix
boot.loader.visor.settings = {
  timeout = 5;
  remember_last = true;
  background = "\\EFI\\visor\\backgrounds\\wall.png";
  clock = true;
  clock_format = "24h";
};
```

Every key is documented in Visor's
[`boot.conf.example`](https://github.com/IO-ZetZor/Visor-BootManager/blob/main/boot.conf.example)
and described by its JSON schema (`share/visor/boot.conf.schema.json` in the
package). An unknown key fails the evaluation. Booleans are written as `1`/`0`;
`timeout` defaults to `boot.loader.timeout`.

`entries` adds `entry { }` blocks, with the keys of the entry format.
Any entry turns off Visor's auto-detection, so list Windows there too:

```nix
boot.loader.visor.entries.windows = {
  name = "Windows 11";
  kernel = "\\EFI\\Microsoft\\Boot\\bootmgfw.efi";
  uuid = "81155795-e3ba-45fe-bc06-c3ffa4e404a2"; # Windows on another ESP
};
```

`extraConfig` is appended verbatim.

`default` is an index into the menu. To pick an entry by name from Linux,
Visor honours systemd's Boot Loader Interface: `bootctl set-default` and
`systemctl reboot --boot-loader-entry=nixos-visor-system-42.conf` work.

### Themes and files

```nix
boot.loader.visor = {
  themes.dusk = { accent = "primary"; blur = true; };  # or ./dusk.conf
  settings.theme = "dusk";                              # or "random", "cycle"

  # Installed under \EFI\visor\, replacing bundled files of the same name.
  files = {
    "backgrounds/wall.png" = ./wall.png;
    "logo.png" = ./logo.png;
  };
};
```

Animated backgrounds are GIF or MJPEG MP4; `visor convert video.mp4` makes the
smaller VBG format. The package adds a NixOS icon, used by the NixOS entry.

### Build

```nix
boot.loader.visor.build = {
  profile = "standard";              # minimal, standard, hardened, ricer, full
  features = [ "-capture" "+audio" ];
  font = "${pkgs.maple-mono.NF}/share/fonts/truetype/MapleMono-NF-Regular.ttf";
};
```

### Generations

- `configurationLimit` keeps only the latest generations in the menu.
- `bootCounting.enable` gives a new generation `bootCounting.tries` attempts;
  Visor falls back to the previous one when they are used up, and a boot that
  reaches `boot-complete.target` marks the generation good.

### Filesystem drivers

For kernels on a non-FAT partition (an ext4 or btrfs XBOOTLDR), install
[EfiFs](https://github.com/IO-ZetZor/EfiFs) drivers:

```nix
boot.loader.visor.drivers.names = [ "ext2" "btrfs" ];  # ext2 reads ext3/ext4
```

### Secure Boot with shim and a MOK

```nix
boot.loader.visor = {
  shim = ./shimx64.efi;
  signing = {
    enable = true;
    keyFile = "/etc/secureboot/MOK.key";
    certFile = "/etc/secureboot/MOK.crt";
  };
  additionalFiles."EFI/visor/mmx64.efi" = ./mmx64.efi;
};
```

Visor is installed as `grubx64.efi` next to shim; Visor, the drivers and every
kernel are signed. Enroll the certificate once with `mokutil --import`. With a
key in `db` instead of a MOK, leave `shim` unset. See upstream's
[shim + MOK guide](https://github.com/IO-ZetZor/Visor-BootManager/blob/main/docs/secure-boot-shim-mok.md).

### Encrypted kernels and LUKS

```nix
boot.loader.visor = {
  encryption = {
    enable = true;
    passwordFile = "/etc/secureboot/visor-password";
  };
  luks.enable = true;
};
```

`encryption` stores kernels and initrds on the ESP in Visor's VISORENC format;
Visor asks for the password before booting. `luks` asks for the LUKS
passphrase in Visor and hands it to the initrd as a keyfile, so one prompt
unlocks everything. Both need per-entry keys BLS cannot carry, so the
generations are then written as `entry { }` blocks in `boot.conf`, which also
turns auto-detection off and rules out boot counting.

### TPM

Visor measures `boot.conf` into PCR 5 and the kernel command line into PCR 12
(`tpm_pcr_config`, `tpm_pcr_cmdline` in `settings`). Booting through shim and
Visor changes PCR 7: enroll `systemd-cryptenroll --tpm2-device=auto` while
booted through Visor.

### Btrfs snapshots

```nix
boot.loader.visor.snapshots.enable = true;
```

Rewrites `\EFI\visor\snapshots.conf` from snapper whenever `/.snapshots`
changes. A snapshot boots with the current generation's kernel and command
line, so it only makes sense if `/nix` is inside the snapshotted subvolume.

## Updating Visor

Bump `version` and `hash` in `pkgs/visor/package.nix`, copy the new
`docs/boot.conf.schema.json` to `modules/`, then run `nix flake check`: it
compares both schemas and boots a VM with Visor.
