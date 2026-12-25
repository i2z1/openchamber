# OpenChamber fork build for the servers running this fork.
#
# pkgver, source and sha256sums are placeholders filled by the arch-package
# job in web-bundle.yml before makepkg runs; the built package, the filled
# PKGBUILD and its .SRCINFO land on the `pkgrepo` branch, which serves as a
# pacman repository:
#   Server = https://raw.githubusercontent.com/i2z1/openchamber/pkgrepo/x86_64
# Not published to AUR.

pkgname=openchamber-fork
pkgver=2.11.1_fork.20261225.10
pkgrel=1
pkgdesc="OpenChamber web interface for the OpenCode AI coding agent (i2z1 fork build)"
arch=('x86_64')
options=('!debug')
url="https://github.com/i2z1/openchamber"
license=('MIT')
depends=('nodejs' 'bash')
conflicts=('openchamber')
source=("$pkgname.tar.gz::https://github.com/i2z1/openchamber/releases/download/fork-builds/openchamber-web-2.11.1-fork.20261225.10-53b9796.tgz")
sha256sums=('5c9bfc2fd5aba6b12b9fda4c60dc1d332751c90a90826c3f3f4792ef9aec1965')

package() {
    # The upstream npm package ships prebuilt native modules, so install
    # scripts stay off; the same install path the CI packed-install check
    # validates.
    npm install -g --prefix "${pkgdir}/usr" --ignore-scripts \
        --cache "${srcdir}/npm-cache" "${srcdir}/$pkgname.tar.gz"

    # npm metadata the pacman manifest does not need (recipe from the AUR
    # openchamber package).
    find "${pkgdir}/usr" -type d -exec chmod 755 {} +
    find "${pkgdir}/usr" -name package.json -print0 | xargs -r -0 sed -i '/_where/d'
    find "${pkgdir}/usr/lib/node_modules" -type f \
        -exec sed -i 's|\$srcdir||g;s|\$pkgdir||g' {} +
}
