# kiln-x2600

> **Not used by the build yet.** Until the switch is done, please keep sending pull requests to [kiln-os](https://github.com/kilnos-labs/kiln-os). The text below describes how it works after the switch. The automatic check for pull requests comes with it too.

[Kiln OS](https://github.com/kilnos-labs/kiln-os) for the Ingenic X2600 and what Flashforge's printers with it (the AD5X, the Creator 5 and Creator 5 Pro) share: everything that only these printers need, in one place.

## What is here

- `meta-kiln-x2600/`: the processor: compiler settings, kernels, boot loader, chainload.
- `meta-flashforge-x2600/`: what Flashforge's X2600 printers share: start-up, users, the recovery OS.
- `kiln-os/`: their own Kiln OS files (boot loader, kernel patches, board files, bench tools), at the paths they have in kiln-os: `kiln-os/u-boot/` is `u-boot/` there. For example `kiln-os/kernel-ingenic66/patches/shared/`, `kiln-os/kernel-mainline/patches/shared/`, `kiln-os/buildroot/board/flashforge-x2600/`, `kiln-os/buildroot/platform/x2600/`, `kiln-os/tools/bench/`.
- `docs/own-boot-loader.md`: the page on Kiln's own boot loader.
- `CHANGELOG.md`: what people using the printer will notice. Its new lines go into the release notes.
- `scripts/x2600-check.sh`: checks a smoke-test build of the processor layer.
- `kas/`: the kas files from the time the layers were folders of kiln-yocto. The one a build uses is `kas/x2600.yml` in [kiln-yocto](https://github.com/kilnos-labs/kiln-yocto).

Not here:

- Kiln OS itself (Klipper and Moonraker parts, the screen, plugins, tools every printer uses): [kiln-os](https://github.com/kilnos-labs/kiln-os).
- The build's shared part (`meta-kiln`, the kas files, the release tools): [kiln-yocto](https://github.com/kilnos-labs/kiln-yocto).

## Changing something

Open a pull request against `main`. A check reads the changed files (it builds nothing), and [djvalic](https://github.com/djvalic) and [jolting](https://github.com/jolting) merge it. [CONTRIBUTING.md](CONTRIBUTING.md) has the rules and how to run the check yourself.

A change to code that other printers use too is a pull request in kiln-os (or in kiln-yocto for `meta-kiln`), not here.

## How a change gets into a release

A Kiln OS release uses one commit of this repository. That commit is named in kiln-os (`tools/printer-repos.toml`) and in kiln-yocto (`kas/printers.yml`). A merge here changes no release by itself: the next release moves the pin to a newer commit of `main`, builds all printers together and tests them. It goes to testers first as a test release, then into a stable release.

Releases are published in kiln-os only. Printers look for updates there.

## Problems and ideas

A problem with the kernel, the boot loader or the recovery OS of these printers: [open an issue here](https://github.com/kilnos-labs/kiln-x2600/issues/new/choose). A problem with one printer goes to its repository ([meta-ad5x](https://github.com/kilnos-labs/meta-ad5x), [meta-creator5](https://github.com/kilnos-labs/meta-creator5)), anything else to [kiln-os](https://github.com/kilnos-labs/kiln-os/issues). Questions: the [Kiln OS Discord](https://discord.gg/nyAj7VY9Eh).

## Maintainers

[djvalic](https://github.com/djvalic) and [jolting](https://github.com/jolting) (`.github/CODEOWNERS`). Releases: [djvalic](https://github.com/djvalic).

## Licence

GPL-3.0-or-later, see `LICENSE`. Files in `kiln-os/` keep their own licences: kernel and U-Boot files are GPL-2.0, patches to other projects have that project's licence.
