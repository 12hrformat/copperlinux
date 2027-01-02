# Copper Veil adaptive architecture

## Purpose

Copper Veil must survive host updates without confusing compatibility with security. The control plane depends on versioned contracts and declared capabilities, not on a particular kernel or desktop implementation. Enforcement remains fail-closed: an unknown or unverifiable required capability is not a grant.

## Implemented foundation (slice 1)

- `copper-veil-capabilities` exposes a versioned, deterministic key/value protocol.
- Probes report observed runtime support for Landlock, network namespaces, nftables runtime visibility, the systemd manager, and seccomp.
- Candidate adapter identifiers are explicit in a separately versioned catalogue; the catalogue does not claim that all adapters have already been implemented.
- The probe is read-only: it does not modify firewall rules, create persistent units, change sysctls, or mutate domain state.
- `copper-veil capabilities` exposes the report through the root-only CLI.
- The helper is installed and included in build-stage reuse tracking.
- A dedicated compatibility gate validates protocol shape, stable keys, help and argument behavior.

## Capability states

- `available`: a bounded runtime probe succeeded.
- `unavailable`: the mechanism is absent or a direct non-mutating probe failed.
- `unknown`: the mechanism exists but the probe cannot establish whether the requested operation is usable.
- `present`: reserved for future inventory-only observations; it must never satisfy a required enforcement capability.

A capability report is an observation, not an authorization token. The policy engine must revalidate requirements at domain preparation and enforcement time to avoid stale startup results and time-of-check/time-of-use errors.

## Adapter contract (target)

Each enforcement adapter declares a stable adapter ID and API version, capabilities and feature constraints, host prerequisites, and `validate`, `prepare`, `apply`, `verify`, `revoke`, and `cleanup` operations. Errors are classified as unsupported, unavailable, transient, invalid-policy, enforcement-failed, or cleanup-failed. Adapters must not silently substitute a weaker capability. A fallback is allowed only when it satisfies every required policy invariant and passes the same verification contract.

## Lifecycle transaction

Domain preparation is a transaction: validate policy -> resolve capabilities -> prepare resources -> apply restrictions -> verify effective state -> commit ACTIVE. Any failure before commit triggers reverse-order cleanup. Cleanup failure leaves the domain marked failed/contained and emits an audit event; it must not be reported as a successful rollback.

## Compatibility and migration

Keep API, policy schema, adapter API, and capability protocol versions separate. Persistent configuration migrations must be explicit, idempotent, validated before activation, and preserve a recoverable previous copy. Unknown future fields must be rejected for security-critical policy objects unless a schema version explicitly defines safe forward handling. Host updates must run contract and regression tests before activation; runtime verification is still required after activation. Desktop adapters are optional and must not become dependencies of core filesystem/network enforcement.

## Runtime health

Use event-driven monitoring where available plus periodic reconciliation. A monitor detects drift; the enforcement adapter verifies actual state. On security-critical drift, contain or stop the affected domain. Never auto-recover by weakening policy. Recovery must reapply and verify the original requirements before the domain returns to ACTIVE.

## Trust boundaries

The GUI and CLI are unprivileged requesters. The controller is privileged but narrow. Adapters receive only the minimum authority needed for their operation. Domain workloads are untrusted. The kernel and core system services are part of the trusted computing base. Capability reports and user-facing status are informational and cannot replace enforcement checks.

## Future implementation slices

1. Capability registry and probe protocol (implemented foundation).
2. Stable adapter interfaces and registry, initially wrapping existing Landlock, systemd, network and handoff paths without changing their behavior.
3. Declarative policy requirements and capability resolver.
4. Transactional domain lifecycle and reverse-order rollback.
5. Schema/version migration manager.
6. Runtime health/reconciliation and safe recovery.
7. Desktop adapters and staged host-update integration.

Do not perform a wholesale rewrite. Migrate one existing enforcement path at a time, preserve current CLI/config compatibility, and require existing Veil security gates plus new contract tests at every step.
