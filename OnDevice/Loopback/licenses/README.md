boringtun 0.7.1's crates.io archive omits its workspace-root license file.
`boringtun-0.7.1.txt` is the unmodified BSD-3-Clause license from the exact
source commit named by that archive's `.cargo_vcs_info.json`:

https://github.com/cloudflare/boringtun/blob/051c9d47dc9c5cb36e461b7d36dcd673820dc98b/LICENSE.md

Git blob: `dfd871a44e50b8fe0177073111a0a1f2596eba98`.
The build copies the other dependencies' license files from their locked Cargo packages.
