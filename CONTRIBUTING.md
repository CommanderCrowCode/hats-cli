# Contributing to Hats

Use GitHub Issues for bugs and feature requests. For a bug, include the Hats version or commit, your operating system and shell, the relevant harness version, and the smallest command sequence that reproduces it. Use dummy accounts and redact credentials, account archives, and private paths. For security reports, follow [SECURITY.md](SECURITY.md).

## Development checks

Use Python 3.12 for development to match CI. With a Python virtual environment activated, run these commands from the repository root:

```bash
python3 -m pip install -r requirements-dev.txt
bash -n hats
bash -n install.sh
bash -n tests/smoke.sh
shellcheck -S info hats install.sh tests/smoke.sh
python3 -m unittest discover -s tests
./tests/smoke.sh
```

The development requirements include PyYAML for manifest tests. The encrypted archive test uses the `openssl` executable. The tests isolate account state and use fixture credentials for authentication. Add a regression test when behavior changes and mention the checks you ran in your pull request.

Keep shared changes portable across Linux and macOS. Exercise terminal flows and scripted flows when changing account setup. The public documentation uses generic account names, example endpoints, and fixture credentials.

See [Preparing a public release](RELEASING.md) for the source archive and its verification steps.
