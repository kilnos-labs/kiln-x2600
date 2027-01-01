# kiln-x2600

The Yocto build layer of [Kiln OS](https://github.com/kilnos-labs/kiln-os) for: The Ingenic X2600 and Flashforge's X2600 printers, shared by the Flashforge AD5X and the Creator 5.

- **What is here:** `meta-kiln-x2600` (the processor: kernel, boot loader, compiler settings) and `meta-flashforge-x2600` (what Flashforge's X2600 printers have in common), with its history from [kiln-yocto](https://github.com/kilnos-labs/kiln-yocto).
- **Kiln OS's own files for it:** `kiln-os/` (Klipper settings, board files, patches, packages), at the paths they have in kiln-os. They keep their own licences: kernel and U-Boot files GPL-2.0, upstream patches their project's.
- **What is not here:** the docs. They are in kiln-os.
- **Maintained by:** djvalic and jolting

Kiln OS v1.3.1 is built from the same files in kiln-yocto. Until the build
uses this repository, changes still go there.

Licence: GPL-3.0-or-later, see `LICENSE`.
