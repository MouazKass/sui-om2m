// failover.move
//
// Trust-Gated Parent Failover (slide 10).
//
// This is a SECONDARY contribution and architecturally INDEPENDENT of
// the three-layer access control framework on slides 7-9. The framework
// runs on every access request; failover runs only when an MN-CSE
// parent dies.
//
// The flow on slide 10:
//
//   1. NORMAL OPERATION    : parent sends MQTT heartbeats (off-chain).
//   2. MQTT HEARTBEAT      : received within window -> stay in (1).
//   3. FAILURE SUSPECTED   : missed window -> eligible nodes may claim.
//   4. TRUST GATE          : claim accepted iff node registered AND
//                            trust >= threshold.
//   5. MULTIPLE CLAIMS?    : if yes, Sui's tx ordering picks one
//                            deterministically. If no, immediate elect.
//   6. NEW PARENT ELECTED  : winner becomes current_parent on-chain,
//                            lease reset, returns to (1) over MQTT.
//
// Trust check is shared with the framework's trust.move — same registry,
// two readers. That's intentional: one source of truth for "is this
// node trustworthy?".

module om2m_access::failover {
    use sui::object::{Self, UID};
    use sui::tx_context::{Self, TxContext};
    use sui::transfer;
    use sui::clock::{Self, Clock};
    use sui::event;

    use sui::dynamic_field as df;

    use om2m_access::identity::{Self, Registry as IdentityRegistry};
    use om2m_access::trust::{Self, TrustRegistry};

    // === Errors ===
    const E_NOT_REGISTERED:     u64 = 1;
    const E_TRUST_BELOW_GATE:   u64 = 2;
    const E_LEASE_STILL_VALID:  u64 = 3;
    const E_NOT_PARENT_ROLE:    u64 = 4;
    const E_SAME_PARENT:        u64 = 5;
    const E_NOT_PARENT:         u64 = 6;
    // A10: requested lease exceeds MAX_LEASE_MS.
    const E_LEASE_TOO_LONG:     u64 = 7;
    // v11: quorum early claim (claim_parent_quorum).
    const E_EARLY_CLAIM_DISABLED:  u64 = 8;  // the council has not enabled it for this cluster
    const E_CLAIM_COOLDOWN:        u64 = 9;  // the parent changed less than cooldown_ms ago
    const E_TOO_FEW_ATTESTATIONS:  u64 = 10; // fewer attestations than the quorum
    const E_BAD_ATTESTATION:       u64 = 11; // malformed, stale, from the future, or bad signature
    const E_ATTESTER_NOT_ELIGIBLE: u64 = 12; // unregistered, wrong role, below the gate, or the parent
    const E_DUPLICATE_ATTESTER:    u64 = 13;
    const E_BAD_EARLY_CLAIM_CONFIG: u64 = 14;

    // === Bounds ===
    // A10: upper bound on how far into the future a single renewal may push
    // `lease_expires_ms`. Without it the current parent could renew for
    // u64::MAX and permanently block the takeover path in `claim_parent`
    // (which requires `now >= lease_expires_ms`) — a one-transaction,
    // irreversible denial of service against the whole failover mechanism.
    //
    // Sized against the deployed heartbeat cadence: the proxy anchors a
    // renewal every failover.lease.anchor.period.ms = 600_000 (10 min) and
    // asks for 2x that (1_200_000) per renewal, while the MQTT heartbeat
    // period/timeout are 5_000/15_000 ms. One hour is ~3x the largest
    // legitimate request, so honest renewals are unaffected and a hostile
    // parent can stall a takeover by at most an hour.
    const MAX_LEASE_MS: u64 = 3_600_000;

    // === Cluster (shared object — one per failover group) ===
    // A cluster is the set of MN-CSEs that share a parent (and possibly
    // the IN-CSE itself, for top-level failover). The current_parent
    // address is updated on every successful takeover.
    public struct Cluster has key {
        id: UID,
        // Stable cluster identifier (mirrors OM2M "EE_5"-style cluster
        // labels from Hammad et al.'s prior work).
        cluster_id: vector<u8>,
        // Sui address of the currently-leading parent node.
        current_parent: address,
        // Wall-clock time the current lease expires. The proxy renews
        // by emitting MQTT heartbeats off-chain; this on-chain value is
        // only consulted when a takeover is attempted.
        lease_expires_ms: u64,
        // Trust threshold a candidate must clear. Settable per-cluster.
        trust_gate: u64,
        // Monotonic counter for tie-breaks if multiple PTBs land in the
        // same checkpoint.
        epoch: u64,
    }

    // === Capability (admin can adjust the trust gate / lease length) ===
    public struct ClusterAdminCap has key, store {
        id: UID,
        cluster: address, // which cluster this cap administers
    }

    // === Events ===
    public struct ClusterCreated has copy, drop {
        cluster: address,
        cluster_id: vector<u8>,
        initial_parent: address,
        trust_gate: u64,
    }

    public struct LeaseRenewed has copy, drop {
        cluster: address,
        parent: address,
        new_expires_ms: u64,
    }

    public struct TakeoverAttempted has copy, drop {
        cluster: address,
        candidate: address,
        candidate_trust: u64,
        accepted: bool,
        timestamp_ms: u64,
    }

    public struct ParentChanged has copy, drop {
        cluster: address,
        old_parent: address,
        new_parent: address,
        epoch: u64,
        timestamp_ms: u64,
    }

    // === Cluster lifecycle ===
    public fun create_cluster(
        cluster_id: vector<u8>,
        initial_parent: address,
        trust_gate: u64,
        initial_lease_ms: u64,
        clock: &Clock,
        ctx: &mut TxContext,
    ) {
        // A10: `lease_expires_ms` is written here and in `renew_lease`, so the
        // bound has to hold in both places. Without it a cluster could be
        // created with an unbounded initial lease, which blocks the takeover
        // path in `claim_parent` just as effectively as an unbounded renewal.
        assert!(initial_lease_ms <= MAX_LEASE_MS, E_LEASE_TOO_LONG);
        let now = clock::timestamp_ms(clock);
        let cluster = Cluster {
            id: object::new(ctx),
            cluster_id,
            current_parent: initial_parent,
            lease_expires_ms: now + initial_lease_ms,
            trust_gate,
            epoch: 0,
        };
        let cluster_addr = object::uid_to_address(&cluster.id);

        // Issue an admin cap tied to this cluster.
        let cap = ClusterAdminCap {
            id: object::new(ctx),
            cluster: cluster_addr,
        };
        transfer::public_transfer(cap, tx_context::sender(ctx));

        event::emit(ClusterCreated {
            cluster: cluster_addr,
            cluster_id: cluster.cluster_id,
            initial_parent,
            trust_gate,
        });

        transfer::share_object(cluster);
    }

    // === Off-chain heartbeat anchor ===
    // The MQTT heartbeat lives off-chain (slide 10 OFF-CHAIN box). The
    // proxy *occasionally* anchors a renewal on-chain — say, every 10
    // minutes — to keep `lease_expires_ms` from going stale and to
    // create a public, auditable liveness trail. This is optional; the
    // takeover path also works if the chain has never seen a renewal.
    public fun renew_lease(
        cluster: &mut Cluster,
        new_lease_ms: u64,
        clock: &Clock,
        ctx: &TxContext,
    ) {
        // Only the current parent can renew its own lease.
        let sender = tx_context::sender(ctx);
        assert!(sender == cluster.current_parent, E_NOT_PARENT_ROLE);

        // A10: bounded renewal — see MAX_LEASE_MS. Also makes the
        // `now + new_lease_ms` addition below non-overflowing.
        assert!(new_lease_ms <= MAX_LEASE_MS, E_LEASE_TOO_LONG);

        let now = clock::timestamp_ms(clock);
        cluster.lease_expires_ms = now + new_lease_ms;

        event::emit(LeaseRenewed {
            cluster: object::uid_to_address(&cluster.id),
            parent: sender,
            new_expires_ms: cluster.lease_expires_ms,
        });
    }

    // === Takeover claim ===
    // This is the on-chain entry point of slide 10's failover flow.
    // Called by a candidate MN-CSE once its proxy has noticed missed
    // MQTT heartbeats. Sui's transaction ordering deterministically
    // picks one winner if multiple candidates race.
    //
    // The trust gate is checked against the *same* trust registry the
    // 6-step PTB uses, so a node's reputation has consequences in both
    // hot paths.
    public fun claim_parent(
        cluster: &mut Cluster,
        identity_reg: &IdentityRegistry,
        trust_reg: &TrustRegistry,
        clock: &Clock,
        ctx: &TxContext,
    ) {
        let candidate = tx_context::sender(ctx);
        let now = clock::timestamp_ms(clock);

        // Lease must actually have expired. Sui's deterministic ordering
        // resolves the "multiple claims" branch on slide 10: only the
        // first PTB to clear this guard updates state; the rest see the
        // updated lease and abort.
        assert!(now >= cluster.lease_expires_ms, E_LEASE_STILL_VALID);

        // Trust Gate — Part 1: must be a known node.
        if (!identity::is_registered(identity_reg, candidate)) {
            event::emit(TakeoverAttempted {
                cluster: object::uid_to_address(&cluster.id),
                candidate,
                candidate_trust: 0,
                accepted: false,
                timestamp_ms: now,
            });
            abort E_NOT_REGISTERED
        };

        // Trust Gate — Part 1.5: must be of a parent-eligible role
        // (MN-CSE or IN-CSE, never an AE).
        let role = identity::role_of(identity_reg, candidate);
        if (role != identity::role_mn_cse() && role != identity::role_in_cse()) {
            event::emit(TakeoverAttempted {
                cluster: object::uid_to_address(&cluster.id),
                candidate,
                candidate_trust: 0,
                accepted: false,
                timestamp_ms: now,
            });
            abort E_NOT_PARENT_ROLE
        };

        // Trust Gate — Part 2: score >= threshold.
        let score = trust::score_of(trust_reg, candidate, clock);
        if (score < cluster.trust_gate) {
            event::emit(TakeoverAttempted {
                cluster: object::uid_to_address(&cluster.id),
                candidate,
                candidate_trust: score,
                accepted: false,
                timestamp_ms: now,
            });
            abort E_TRUST_BELOW_GATE
        };

        // No-op if somehow the same node is reclaiming itself
        // (shouldn't happen but guards against PTB replay glitches).
        assert!(candidate != cluster.current_parent, E_SAME_PARENT);

        let old_parent = cluster.current_parent;
        cluster.current_parent = candidate;
        cluster.epoch = cluster.epoch + 1;
        // Fresh lease — short, since the new parent will renew via MQTT
        // anchor shortly. 60_000 ms = one minute.
        cluster.lease_expires_ms = now + 60_000;

        // v9 (F2): the stored PoA belonged to the OLD parent. Before v9 it
        // survived the takeover, so followers kept connecting to the dead
        // parent until the new one happened to overwrite it. Clear it here,
        // atomically with the parent change; the new parent re-advertises via
        // set_parent_poa. Body-only change (compatible).
        clear_poa(cluster);
        // v11: the cooldown of claim_parent_quorum counts from every parent change.
        set_last_change(cluster, now);

        event::emit(TakeoverAttempted {
            cluster: object::uid_to_address(&cluster.id),
            candidate,
            candidate_trust: score,
            accepted: true,
            timestamp_ms: now,
        });

        event::emit(ParentChanged {
            cluster: object::uid_to_address(&cluster.id),
            old_parent,
            new_parent: candidate,
            epoch: cluster.epoch,
            timestamp_ms: now,
        });
    }

    // === Admin: adjust the trust gate ===
    public fun set_trust_gate(
        cap: &ClusterAdminCap,
        cluster: &mut Cluster,
        new_gate: u64,
    ) {
        // Cap must be for this cluster.
        assert!(cap.cluster == object::uid_to_address(&cluster.id), E_NOT_REGISTERED);
        cluster.trust_gate = new_gate;
    }

    // === Reads ===
    /// v9: which cluster a ClusterAdminCap administers (lets quorum.move key
    /// a deposited cap by its cluster). New function; compatible.
    public fun cap_cluster(cap: &ClusterAdminCap): address { cap.cluster }
    public fun current_parent(cluster: &Cluster): address { cluster.current_parent }
    public fun lease_expires_ms(cluster: &Cluster): u64   { cluster.lease_expires_ms }
    public fun trust_gate(cluster: &Cluster): u64         { cluster.trust_gate }
    public fun epoch(cluster: &Cluster): u64              { cluster.epoch }


    /// Dynamic field key for storing the parent's advertised PoA on
    /// the Cluster object. Using a dynamic field lets us extend the
    /// cluster's state without breaking upgrade compatibility on the
    /// Cluster struct. This is the same Layer 3 mechanism (Dynamic
    /// Fields) used for CapToken use-counter accounting.
    public struct ParentPoaKey has copy, drop, store {}

    /// Called by the active parent after it has come up as IN-CSE,
    /// to advertise its HTTP(S) PoA to followers. Only the current
    /// parent may call this; any other sender aborts.
    public entry fun set_parent_poa(
        cluster: &mut Cluster,
        new_poa: vector<u8>,
        ctx: &TxContext,
    ) {
        assert!(tx_context::sender(ctx) == cluster.current_parent, E_NOT_PARENT);
        let key = ParentPoaKey {};
        if (sui::dynamic_field::exists(&cluster.id, key)) {
            let old: vector<u8> = sui::dynamic_field::remove(&mut cluster.id, key);
            let _ = old;
        };
        sui::dynamic_field::add(&mut cluster.id, key, new_poa);
        // v9 (F2): bind the PoA to the parent that published it.
        let okey = ParentPoaOwnerKey {};
        if (sui::dynamic_field::exists(&cluster.id, okey)) {
            let _: address = sui::dynamic_field::remove(&mut cluster.id, okey);
        };
        sui::dynamic_field::add(&mut cluster.id, okey, cluster.current_parent);
    }

    /// v9 (F2): dynamic-field key recording which parent published the PoA.
    /// A new struct (allowed in a compatible upgrade); the existing
    /// ParentPoaKey value type is unchanged, so off-chain readers of the raw
    /// field keep working.
    public struct ParentPoaOwnerKey has copy, drop, store {}

    fun clear_poa(cluster: &mut Cluster) {
        let key = ParentPoaKey {};
        if (sui::dynamic_field::exists(&cluster.id, key)) {
            let _: vector<u8> = sui::dynamic_field::remove(&mut cluster.id, key);
        };
        let okey = ParentPoaOwnerKey {};
        if (sui::dynamic_field::exists(&cluster.id, okey)) {
            let _: address = sui::dynamic_field::remove(&mut cluster.id, okey);
        };
    }

    /// Who published the stored PoA (@0x0 if none, or if it was written by
    /// pre-v9 code that recorded no owner).
    public fun parent_poa_owner(cluster: &Cluster): address {
        let okey = ParentPoaOwnerKey {};
        if (sui::dynamic_field::exists(&cluster.id, okey)) {
            *sui::dynamic_field::borrow<ParentPoaOwnerKey, address>(&cluster.id, okey)
        } else {
            @0x0
        }
    }

    /// Read the currently advertised PoA for the cluster (for followers).
    /// Returns empty vector if no PoA has been set yet.
    public fun parent_poa(cluster: &Cluster): vector<u8> {
        let key = ParentPoaKey {};
        let okey = ParentPoaOwnerKey {};
        if (sui::dynamic_field::exists(&cluster.id, okey)
            && *sui::dynamic_field::borrow<ParentPoaOwnerKey, address>(&cluster.id, okey) != cluster.current_parent) {
            return vector[]
        };
        if (sui::dynamic_field::exists(&cluster.id, key)) {
            *sui::dynamic_field::borrow<ParentPoaKey, vector<u8>>(&cluster.id, key)
        } else {
            vector[]
        }
    }

    // =====================================================================
    // v11: quorum early claim
    // =====================================================================
    //
    // claim_parent waits for the parent's lease to run out (up to 20 min with
    // the deployed renewal cadence). claim_parent_quorum lets a candidate take
    // over before that, when a quorum of OTHER registered middleware nodes
    // have each signed that they no longer hear the parent. The lease and its
    // renewal cadence stay as they are, so this costs no extra gas while the
    // parent is alive.
    //
    // Protections:
    //  1. The candidate passes the same gate as claim_parent (registered,
    //     IN/MN role, trust >= trust_gate, not the parent). Every attester
    //     must too.
    //  2. A live parent cancels a claim by renewing its lease: each
    //     attestation signs the cluster's lease_expires_ms, which any renewal
    //     changes, so all outstanding attestations stop verifying.
    //  3. Attestations are bound to the cluster, its epoch, the parent they
    //     report and the candidate they support: none can be replayed after a
    //     parent change, on another cluster, or for another candidate.
    //  4. A cooldown (cooldown_ms) between parent changes stops flapping.
    //  5. (Off-chain) a warm standby IN-CSE serves nothing until the chain
    //     names its node parent.
    //  Attestations also expire max_age_ms after they were signed.
    //
    // An attestation is an Ed25519 signature, made with the attester's own
    // Sui key, over early_claim_message(...). The attester's address is
    // derived on chain from its public key (blake2b256(0x00 || pk)), so a node
    // cannot sign for another. The feature is off until the council sets the
    // quorum with set_early_claim_config (ClusterAdminCap).

    /// Domain tag at the start of every attestation message.
    const EARLY_CLAIM_DOMAIN: vector<u8> = b"sui-om2m/early-claim/v1";
    /// How far an attestation's signing time may run ahead of the chain clock.
    const MAX_CLOCK_SKEW_MS: u64 = 5_000;

    public struct EarlyClaimConfigKey has copy, drop, store {}
    public struct EarlyClaimConfig has copy, drop, store {
        quorum: u64,       // attestations needed (>= 2)
        cooldown_ms: u64,  // minimum time between two parent changes
        max_age_ms: u64,   // an attestation is valid this long after signing
    }
    public struct LastChangeKey has copy, drop, store {}

    public struct EarlyClaimConfigured has copy, drop {
        cluster: address, quorum: u64, cooldown_ms: u64, max_age_ms: u64,
    }
    public struct EarlyClaimAccepted has copy, drop {
        cluster: address,
        old_parent: address,
        new_parent: address,
        attesters: vector<address>,
        epoch: u64,
        timestamp_ms: u64,
    }

    /// Council (ClusterAdminCap holder): enable or retune the early claim.
    /// quorum 0 disables it again.
    public fun set_early_claim_config(
        cap: &ClusterAdminCap,
        cluster: &mut Cluster,
        quorum: u64,
        cooldown_ms: u64,
        max_age_ms: u64,
    ) {
        assert!(cap.cluster == object::uid_to_address(&cluster.id), E_NOT_REGISTERED);
        assert!(quorum == 0 || quorum >= 2, E_BAD_EARLY_CLAIM_CONFIG);
        assert!(max_age_ms > 0 && max_age_ms <= MAX_LEASE_MS, E_BAD_EARLY_CLAIM_CONFIG);
        assert!(cooldown_ms <= MAX_LEASE_MS, E_BAD_EARLY_CLAIM_CONFIG);
        let key = EarlyClaimConfigKey {};
        if (df::exists(&cluster.id, key)) {
            let _: EarlyClaimConfig = df::remove(&mut cluster.id, key);
        };
        df::add(&mut cluster.id, key, EarlyClaimConfig { quorum, cooldown_ms, max_age_ms });
        event::emit(EarlyClaimConfigured {
            cluster: object::uid_to_address(&cluster.id), quorum, cooldown_ms, max_age_ms,
        });
    }

    /// (quorum, cooldown_ms, max_age_ms); quorum 0 = disabled.
    public fun early_claim_config(cluster: &Cluster): (u64, u64, u64) {
        let key = EarlyClaimConfigKey {};
        if (!df::exists(&cluster.id, key)) return (0, 0, 0);
        let c = df::borrow<EarlyClaimConfigKey, EarlyClaimConfig>(&cluster.id, key);
        (c.quorum, c.cooldown_ms, c.max_age_ms)
    }

    /// Time of the last parent change (0 if none recorded).
    public fun last_change_ms(cluster: &Cluster): u64 {
        let key = LastChangeKey {};
        if (df::exists(&cluster.id, key)) *df::borrow<LastChangeKey, u64>(&cluster.id, key) else 0
    }

    fun set_last_change(cluster: &mut Cluster, now: u64) {
        let key = LastChangeKey {};
        if (df::exists(&cluster.id, key)) {
            let _: u64 = df::remove(&mut cluster.id, key);
        };
        df::add(&mut cluster.id, key, now);
    }

    /// The exact bytes an attester signs:
    /// domain || cluster || epoch || parent || lease_expires_ms || candidate || signed_at_ms
    /// (addresses as 32 raw bytes, u64 little-endian, i.e. BCS).
    public fun early_claim_message(
        cluster: address,
        epoch: u64,
        parent: address,
        lease_expires_ms: u64,
        candidate: address,
        signed_at_ms: u64,
    ): vector<u8> {
        let mut m = EARLY_CLAIM_DOMAIN;
        m.append(sui::bcs::to_bytes(&cluster));
        m.append(sui::bcs::to_bytes(&epoch));
        m.append(sui::bcs::to_bytes(&parent));
        m.append(sui::bcs::to_bytes(&lease_expires_ms));
        m.append(sui::bcs::to_bytes(&candidate));
        m.append(sui::bcs::to_bytes(&signed_at_ms));
        m
    }

    /// Sui address of an Ed25519 public key: blake2b256(0x00 || pk).
    public fun ed25519_address(pk: &vector<u8>): address {
        let mut b = vector[0u8];
        b.append(*pk);
        sui::address::from_bytes(sui::hash::blake2b256(&b))
    }

    /// Is `who` a registered IN/MN node at or above the cluster's trust gate?
    fun eligible(cluster: &Cluster, identity_reg: &IdentityRegistry, trust_reg: &TrustRegistry,
                 who: address, clock: &Clock): bool {
        if (!identity::is_registered(identity_reg, who)) return false;
        let role = identity::role_of(identity_reg, who);
        if (role != identity::role_mn_cse() && role != identity::role_in_cse()) return false;
        trust::score_of(trust_reg, who, clock) >= cluster.trust_gate
    }

    /// Take over before the lease expires, on the word of `quorum` other
    /// eligible nodes (see the block comment above). One attestation per
    /// entry of the three parallel vectors.
    public fun claim_parent_quorum(
        cluster: &mut Cluster,
        identity_reg: &IdentityRegistry,
        trust_reg: &TrustRegistry,
        pubkeys: vector<vector<u8>>,
        signatures: vector<vector<u8>>,
        signed_at_ms: vector<u64>,
        clock: &Clock,
        ctx: &TxContext,
    ) {
        let candidate = tx_context::sender(ctx);
        let now = clock::timestamp_ms(clock);
        let cluster_addr = object::uid_to_address(&cluster.id);
        let (quorum, cooldown_ms, max_age_ms) = early_claim_config(cluster);
        assert!(quorum >= 2, E_EARLY_CLAIM_DISABLED);
        assert!(now >= last_change_ms(cluster) + cooldown_ms, E_CLAIM_COOLDOWN);

        // (1) the candidate passes the same gate as claim_parent
        assert!(candidate != cluster.current_parent, E_SAME_PARENT);
        assert!(identity::is_registered(identity_reg, candidate), E_NOT_REGISTERED);
        let role = identity::role_of(identity_reg, candidate);
        assert!(role == identity::role_mn_cse() || role == identity::role_in_cse(), E_NOT_PARENT_ROLE);
        let score = trust::score_of(trust_reg, candidate, clock);
        assert!(score >= cluster.trust_gate, E_TRUST_BELOW_GATE);

        let n = pubkeys.length();
        assert!(signatures.length() == n && signed_at_ms.length() == n, E_BAD_ATTESTATION);
        assert!(n >= quorum, E_TOO_FEW_ATTESTATIONS);

        let parent = cluster.current_parent;
        let mut attesters = vector[];
        let mut i = 0;
        while (i < n) {
            let pk = &pubkeys[i];
            let sig = &signatures[i];
            let at = signed_at_ms[i];
            assert!(pk.length() == 32 && sig.length() == 64, E_BAD_ATTESTATION);
            // fresh: signed within max_age_ms and not ahead of the chain clock
            assert!(at <= now + MAX_CLOCK_SKEW_MS && now <= at + max_age_ms, E_BAD_ATTESTATION);
            let who = ed25519_address(pk);
            assert!(!attesters.contains(&who), E_DUPLICATE_ATTESTER);
            assert!(who != parent, E_ATTESTER_NOT_ELIGIBLE);
            assert!(eligible(cluster, identity_reg, trust_reg, who, clock), E_ATTESTER_NOT_ELIGIBLE);
            // (2)+(3) bound to this cluster, epoch, parent, lease and candidate
            let msg = early_claim_message(cluster_addr, cluster.epoch, parent,
                                          cluster.lease_expires_ms, candidate, at);
            assert!(sui::ed25519::ed25519_verify(sig, pk, &msg), E_BAD_ATTESTATION);
            attesters.push_back(who);
            i = i + 1;
        };

        cluster.current_parent = candidate;
        cluster.epoch = cluster.epoch + 1;
        cluster.lease_expires_ms = now + 60_000;
        clear_poa(cluster);
        set_last_change(cluster, now);

        event::emit(TakeoverAttempted {
            cluster: cluster_addr, candidate, candidate_trust: score, accepted: true, timestamp_ms: now,
        });
        event::emit(ParentChanged {
            cluster: cluster_addr, old_parent: parent, new_parent: candidate,
            epoch: cluster.epoch, timestamp_ms: now,
        });
        event::emit(EarlyClaimAccepted {
            cluster: cluster_addr, old_parent: parent, new_parent: candidate,
            attesters, epoch: cluster.epoch, timestamp_ms: now,
        });
    }
}
