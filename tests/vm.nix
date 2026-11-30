{ pkgs, module }:

pkgs.testers.runNixOSTest {
  name = "visor";

  nodes.machine = {
    imports = [ module ];

    virtualisation = {
      useBootLoader = true;
      useEFIBoot = true;
    };

    boot.loader = {
      efi.canTouchEfiVariables = true;
      timeout = 1;
      visor = {
        enable = true;
        settings.quiet = true;
        themes.test = {
          accent = "primary";
        };
        bootCounting.enable = true;
      };
    };

    environment.systemPackages = [ pkgs.efibootmgr ];

    specialisation.alt.configuration.environment.etc."visor-specialisation".text = "alt";
  };

  testScript = ''
    machine.start()
    machine.wait_for_unit("multi-user.target")

    with subtest("Visor and its files are on the ESP"):
        machine.succeed("test -f /boot/EFI/visor/visor_x64.efi")
        machine.succeed("test -f /boot/EFI/visor/icons/nixos.png")
        machine.succeed("grep -q '^quiet = 1$' /boot/EFI/visor/boot.conf")
        machine.succeed("grep -q '^accent = primary$' /boot/EFI/visor/themes/test.conf")
        machine.succeed("command -v visor")

    with subtest("Visor is the boot loader that started the system"):
        loader = machine.succeed("cat /sys/firmware/efi/efivars/LoaderInfo-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f | tail -c +5 | tr -d '\\0'")
        assert "Visor" in loader, f"LoaderInfo is {loader!r}"

    with subtest("Each generation and specialisation has a BLS entry"):
        machine.succeed("ls /boot/loader/entries/ | grep -q '^nixos-visor-system-1'")
        machine.succeed("ls /boot/loader/entries/ | grep -q '^nixos-visor-system-1-alt'")

    with subtest("The booted generation is blessed"):
        machine.wait_for_unit("visor-bless-boot.service")
        machine.succeed("test -f /boot/loader/entries/nixos-visor-system-1.conf")
        machine.fail("ls /boot/loader/entries/ | grep -q '^nixos-visor-system-1+'")

    with subtest("A reinstall is idempotent and keeps the blessed entry"):
        machine.succeed("/run/current-system/bin/switch-to-configuration boot")
        machine.succeed("test -f /boot/loader/entries/nixos-visor-system-1.conf")

    with subtest("The firmware boot entry exists once EFI variables are reachable"):
        machine.succeed("efibootmgr | grep -q Visor")

    with subtest("Visor boots the system again"):
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
  '';
}
