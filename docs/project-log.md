# ReticulumKit — project log

## Notes

- `CBZip2` vendors bzip2 1.0.8 under `Sources/CBZip2/bzip2/` so Linux builds work without `libbz2-dev`.
- Linux: `import Crypto` + `CryptoExtras` from swift-crypto; POSIX `TCPInterface`; Apple-only BLE/AutoInterface/Keychain gated with `canImport`.
