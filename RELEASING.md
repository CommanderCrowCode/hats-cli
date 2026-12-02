# Preparing a public release

Build the public source archive from the checkout you intend to release.

    python3 scripts/build-public-source.py

The command writes `dist/hats-public-source.tar.gz` and prints its SHA-256 checksum. The archive contains the source, tests, public documentation, and the example rotation policy. It omits checkout history, operator backups and notes, and assets pending redistribution review. The builder uses an explicit file list and checks for private network hostnames and personal home paths.

Test the unpacked archive with the [development checks](CONTRIBUTING.md#development-checks). Run a secret scan on the unpacked tree as well. Review changes to the file list and check any additions for third-party license terms and private data.

To publish this source, initialize a fresh repository from the unpacked archive. Run CI on the target repository and enable private vulnerability reporting before announcing the release. Keep any existing operator history separate.
