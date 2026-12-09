# otter-panel-gui

The window is not in this repository. It lives in
[charliemartin0/otter-desktop](https://github.com/charliemartin0/otter-desktop),
and this PKGBUILD pins tag `panel-0.1.0` (commit `98db6641813418925fa4cba0e6cdac2a705e5907`).

`scripts/build-repo.sh` skips this package. It is not in
`profiles/otter/packages.x86_64`. A Rune release build is minutes, and the ISO
does not install the window. Build it here with `makepkg` when you want the
package. Do not move the crate back into the distro.
