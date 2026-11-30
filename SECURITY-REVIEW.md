# Security Review Summary

Reviewed revision: `acf439e` on `master`

## Findings

| # | Severity | File | Lines | Vulnerability | Confidence |
|---|----------|------|-------|---------------|------------|
| 1 | MEDIUM | [compose.yml](compose.yml), [src/main.rs](src/main.rs) | 5-6; 150-151 | The UI and mutation API use Basic Auth over plaintext HTTP. An on-path observer could recover credentials and modify DHCP reservations. | 10/10 |

### Recommended mitigation

Terminate TLS at a trusted reverse proxy or add native TLS, and restrict port `3000` to a trusted management network until HTTPS is in place. Basic Auth encodes credentials but does not encrypt them.

## Verified controls

- The application and installer require an HTTPS OPNsense URL.
- OPNsense certificate validation is enabled; no insecure certificate-verification override is configured.
- The README pins the installer to a commit and verifies its SHA-256. The installer verifies the Rust bootstrap checksum and pins the application source revision.
- The installer prompts for credentials without echo and writes its systemd environment file with root-only permissions.
- Arcane's image is pinned by digest.

## Accepted risk

The Arcane connector mounts the host Docker socket to provide full Docker management. This grants effective host-root control. The user explicitly chose to retain this capability; run the connector only in a trusted environment.

## Additional hardening considerations

- Basic Auth credentials and API environment values may be visible through Docker runtime inspection or a compromised Arcane management plane.
- Debian template/package versions and some Docker base-image tags are not fully pinned. Pinning them would improve reproducibility and reduce supply-chain drift.

