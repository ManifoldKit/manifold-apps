# Contributing to manifold-apps

**Maintenance paused — 13 December 2026.** This project is inactive. There is no
timetable for upstream reviews, merges, fixes, releases, compatibility updates,
or security responses. Published code and documentation are historical reference,
provided as-is.

Forks and adaptations are welcome under the [MIT license](LICENSE).
Third-party components retain their own licenses and notices.
Upstream submissions should not carry an expectation of review or merge. A
maintained fork sets its own contribution and support policies.

## Build and test reference

The repository's full local gate is retained for people evaluating or adapting
the published code:

```bash
make generate
make build
make test
```

See [AGENTS.md](AGENTS.md) and [README.md](README.md) for the technical conventions,
platform requirements, and optional hardware-dependent checks. These references
do not create an ongoing upstream compatibility commitment.

## Security reports

Read [SECURITY.md](SECURITY.md) before preparing a report. There is no actively
monitored upstream reporting channel or security-response commitment during the
pause. For a maintained fork or downstream application, follow that maintainer's
current policy.
