// early_claim_tests.move
//
// v11: claim_parent_quorum, the 3-of-n early takeover that does not wait for
// the parent's lease. Each attestation is a real Ed25519 signature, made off
// chain (scripts/v11/early_claim_vectors.py) with fixed test keys over
// failover::early_claim_message(...); the attester's address is derived on
// chain from its public key.
//
// Abort codes (failover.move):
//   2 E_TRUST_BELOW_GATE   8 E_EARLY_CLAIM_DISABLED   9 E_CLAIM_COOLDOWN
//  10 E_TOO_FEW_ATTESTATIONS  11 E_BAD_ATTESTATION  12 E_ATTESTER_NOT_ELIGIBLE
//  13 E_DUPLICATE_ATTESTER    14 E_BAD_EARLY_CLAIM_CONFIG
//
// The vectors are tied to the cluster object id that test_scenario assigns in
// setup() (printed by early_claim_print_cluster_id). Changing the transaction
// sequence in setup() changes that id: regenerate the vectors then.

#[test_only]
module om2m_access::early_claim_tests {
    use std::string;
    use sui::test_scenario::{Self as ts, Scenario};
    use sui::clock::{Self, Clock};

    use om2m_access::identity::{Self, Registry as IdRegistry, AdminCap as IdAdminCap};
    use om2m_access::trust::{Self, TrustRegistry, AdminCap as TrustAdminCap};
    use om2m_access::failover::{Self, Cluster, ClusterAdminCap};

    const ADMIN: address     = @0xA11CE;
    const PARENT: address    = @0xBEEF;
    const CANDIDATE: address = @0xC0FFEE;
    const LOWTRUST: address  = @0x10;

    // Attester keys 1..4 (private key = 32 bytes of the key number).
    const PK1: vector<u8> = x"8a88e3dd7409f195fd52db2d3cba5d72ca6709bf1d94121bf3748801b40f6f5c";
    const PK2: vector<u8> = x"8139770ea87d175f56a35466c34c7ecccb8d8a91b4ee37a25df60f5b8fc9b394";
    const PK3: vector<u8> = x"ed4928c628d1c2c6eae90338905995612959273a5c63f93636c14614ac8737d1";
    const PK4: vector<u8> = x"ca93ac1705187071d67b83c7ff0efe8108e8ec4530575d7726879333dbdabe7c";
    const A1: address = @0x29dfbf688abce7ab43bb8e70cae158ae961196e721440f515482f8ba1684390f;
    const A2: address = @0x7799ea80594c35644321148485238c7a7a1c6549809e1795e6747c6d4da2504c;
    const A3: address = @0xd64fe64522169a8a26fed5ae2f9a3c76363a18650a580379f23ddf64c2587066;
    const A4: address = @0xa6ab0f1337bdb36bfd9733866e28f4aa0eec865a2bd8a4632f25456e5f02f0c7;

    const GATE: u64 = 50;
    const T0: u64 = 1_000_000;          // clock at cluster creation
    const LEASE: u64 = 1_200_000;       // initial lease (deployed renewal asks for this)
    const SIGNED_AT: u64 = 1_010_000;   // when the vectors were signed
    const NOW: u64 = 1_012_000;         // claim time: 2 s later, lease still valid

    // ---- vectors (generated) -------------------------------------------
    // SIG<k>: key k over early_claim_message(cluster, 0, PARENT, T0+LEASE, CANDIDATE, SIGNED_AT)
    const SIG1: vector<u8> = x"81af0479fb2c6a478f339f5010e05ae109ac7d6fc9eb95db3c88dd14fc6c4d9918fa9759c1c44dd740377941927dfca87c2e321c9da64c68d3e936676706290a";
    const SIG2: vector<u8> = x"98cafe4396d89f790bf388fb43afa57a280ea10c740b4419328a61f452d2adf2dedd614cbe98b2e19cf75409ccc680d305696aa2626ceb2968ecda3e434cc808";
    const SIG3: vector<u8> = x"5dc65915774ee32fef7e3851c38464357b8287d255f193416acf050ac4a6506a6939dec3379f55408d1b0ab06a70f20cacbf45e1d8732e6a75fb266f2434b703";
    const SIG4: vector<u8> = x"aa263df01b8ee20836df2d5e4c76fa1c83ceb892ed6cde03605452ac75a33e3cb0e1241f606c92f28783965767bae3f960936d272ed120fd0a3a33ec07f8220f";
    // SIG1_OTHER_CAND: key 1, same message but candidate = A4
    const SIG1_OTHER_CAND: vector<u8> = x"9ac4012ded9e0292b9a2c41fb78b67fdfa635bcd9ce02be6dc686daa910eb7d27c4cfa82e7152f75aa32b8d25de0f768eb1f7b4203b7a8f59049b8977142110c";
    // ---------------------------------------------------------------------

    fun setup(): (Scenario, Clock) {
        let mut sc = ts::begin(ADMIN);
        {
            let ctx = ts::ctx(&mut sc);
            identity::init_for_testing(ctx);
            trust::init_for_testing(ctx);
        };
        let mut clk = clock::create_for_testing(ts::ctx(&mut sc));
        clock::set_for_testing(&mut clk, T0);
        ts::next_tx(&mut sc, ADMIN);
        failover::create_cluster(b"EE_5", PARENT, GATE, LEASE, &clk, ts::ctx(&mut sc));
        register(&mut sc, PARENT, b"in-cse", identity::role_in_cse());
        register(&mut sc, CANDIDATE, b"mn-cse-1", identity::role_mn_cse());
        register(&mut sc, A1, b"mn-cse-2", identity::role_mn_cse());
        register(&mut sc, A2, b"mn-cse-3", identity::role_mn_cse());
        register(&mut sc, A3, b"mn-cse-4", identity::role_mn_cse());
        register(&mut sc, A4, b"mn-cse-5", identity::role_mn_cse());
        register(&mut sc, LOWTRUST, b"mn-cse-6", identity::role_mn_cse());
        trust_of(&mut sc, &clk, PARENT, 80);
        trust_of(&mut sc, &clk, CANDIDATE, 80);
        trust_of(&mut sc, &clk, A1, 80);
        trust_of(&mut sc, &clk, A2, 80);
        trust_of(&mut sc, &clk, A3, 80);
        trust_of(&mut sc, &clk, A4, 20);   // A4 below the gate
        trust_of(&mut sc, &clk, LOWTRUST, 20);
        (sc, clk)
    }

    fun register(sc: &mut Scenario, who: address, cse: vector<u8>, role: u8) {
        ts::next_tx(sc, ADMIN);
        let cap = ts::take_from_sender<IdAdminCap>(sc);
        let mut reg = ts::take_shared<IdRegistry>(sc);
        identity::register(&cap, &mut reg, who, string::utf8(cse), role, 0);
        ts::return_shared(reg);
        ts::return_to_sender(sc, cap);
    }

    fun trust_of(sc: &mut Scenario, clk: &Clock, who: address, score: u64) {
        ts::next_tx(sc, ADMIN);
        let cap = ts::take_from_sender<TrustAdminCap>(sc);
        let mut reg = ts::take_shared<TrustRegistry>(sc);
        trust::add_node(&cap, &mut reg, who, score, clk);
        ts::return_shared(reg);
        ts::return_to_sender(sc, cap);
    }

    fun enable(sc: &mut Scenario, quorum: u64, cooldown_ms: u64, max_age_ms: u64) {
        ts::next_tx(sc, ADMIN);
        let cap = ts::take_from_sender<ClusterAdminCap>(sc);
        let mut c = ts::take_shared<Cluster>(sc);
        failover::set_early_claim_config(&cap, &mut c, quorum, cooldown_ms, max_age_ms);
        ts::return_shared(c);
        ts::return_to_sender(sc, cap);
    }

    fun claim(sc: &mut Scenario, clk: &Clock, who: address,
              pks: vector<vector<u8>>, sigs: vector<vector<u8>>, ats: vector<u64>) {
        ts::next_tx(sc, who);
        let mut c = ts::take_shared<Cluster>(sc);
        let id = ts::take_shared<IdRegistry>(sc);
        let tr = ts::take_shared<TrustRegistry>(sc);
        failover::claim_parent_quorum(&mut c, &id, &tr, pks, sigs, ats, clk, ts::ctx(sc));
        ts::return_shared(c);
        ts::return_shared(id);
        ts::return_shared(tr);
    }

    fun parent(sc: &mut Scenario): address {
        ts::next_tx(sc, ADMIN);
        let c = ts::take_shared<Cluster>(sc);
        let p = failover::current_parent(&c);
        ts::return_shared(c);
        p
    }

    fun done(sc: Scenario, clk: Clock) { clock::destroy_for_testing(clk); ts::end(sc); }

    // ---- helper checks ---------------------------------------------------

    #[test]
    fun early_claim_print_cluster_id() {
        let (mut sc, clk) = setup();
        ts::next_tx(&mut sc, ADMIN);
        let c = ts::take_shared<Cluster>(&sc);
        std::debug::print(&sui::object::id_address(&c));
        ts::return_shared(c);
        done(sc, clk);
    }

    #[test]
    fun address_is_derived_from_the_public_key() {
        assert!(failover::ed25519_address(&PK1) == A1, 0);
        assert!(failover::ed25519_address(&PK4) == A4, 1);
    }

    // ---- the happy path --------------------------------------------------

    #[test]
    fun three_attestations_take_over_before_the_lease_expires() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        assert!(parent(&mut sc) == CANDIDATE, 0);
        ts::next_tx(&mut sc, ADMIN);
        {
            let c = ts::take_shared<Cluster>(&sc);
            assert!(failover::epoch(&c) == 1, 1);
            assert!(failover::last_change_ms(&c) == NOW, 2);
            assert!(failover::lease_expires_ms(&c) == NOW + 60_000, 3);
            ts::return_shared(c);
        };
        done(sc, clk);
    }

    // ---- the protections --------------------------------------------------

    #[test]
    #[expected_failure(abort_code = 8, location = om2m_access::failover)]
    fun disabled_until_the_council_enables_it() {
        let (mut sc, mut clk) = setup();
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    #[test]
    #[expected_failure(abort_code = 14, location = om2m_access::failover)]
    fun a_quorum_of_one_is_refused() {
        let (mut sc, clk) = setup();
        enable(&mut sc, 1, 60_000, 30_000);
        done(sc, clk);
    }

    #[test]
    #[expected_failure(abort_code = 10, location = om2m_access::failover)]
    fun two_attestations_are_not_a_quorum_of_three() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2], vector[SIG1, SIG2],
              vector[SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    #[test]
    #[expected_failure(abort_code = 13, location = om2m_access::failover)]
    fun one_node_cannot_count_twice() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK1, PK2], vector[SIG1, SIG1, SIG2],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    // Protection 1: an attester below the trust gate does not count.
    #[test]
    #[expected_failure(abort_code = 12, location = om2m_access::failover)]
    fun attester_below_the_gate_is_refused() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK4], vector[SIG1, SIG2, SIG4],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    // Protection 1: the candidate itself must clear the gate.
    #[test]
    #[expected_failure(abort_code = 2, location = om2m_access::failover)]
    fun candidate_below_the_gate_is_refused() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, LOWTRUST, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    // Protection 2: a renewal by the live parent voids every outstanding attestation.
    #[test]
    #[expected_failure(abort_code = 11, location = om2m_access::failover)]
    fun parent_renewal_cancels_the_claim() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, NOW - 1_000);
        ts::next_tx(&mut sc, PARENT);
        {
            let mut c = ts::take_shared<Cluster>(&sc);
            failover::renew_lease(&mut c, LEASE, &clk, ts::ctx(&mut sc));
            ts::return_shared(c);
        };
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    // Protection 3: an attestation for another candidate cannot be reused.
    #[test]
    #[expected_failure(abort_code = 11, location = om2m_access::failover)]
    fun attestation_for_another_candidate_is_refused() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK3], vector[SIG1_OTHER_CAND, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    // Protection 3: a claimed signing time that was not signed does not verify.
    #[test]
    #[expected_failure(abort_code = 11, location = om2m_access::failover)]
    fun signing_time_is_signed() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT + 1, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    // Protection 3: after a takeover the epoch moved on, so the same set of
    // attestations cannot be replayed (here: by the next candidate's turn).
    #[test]
    #[expected_failure(abort_code = 11, location = om2m_access::failover)]
    fun attestations_are_bound_to_the_epoch() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 0, 300_000);
        clock::set_for_testing(&mut clk, NOW);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        // PARENT tries to take it back with the same (epoch-0) attestations
        claim(&mut sc, &clk, PARENT, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    // Protection 4: no second change within the cooldown, whatever path made the first.
    #[test]
    #[expected_failure(abort_code = 9, location = om2m_access::failover)]
    fun cooldown_after_a_lease_takeover() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, T0 + LEASE);          // lease ran out
        ts::next_tx(&mut sc, A1);
        {
            let mut c = ts::take_shared<Cluster>(&sc);
            let id = ts::take_shared<IdRegistry>(&sc);
            let tr = ts::take_shared<TrustRegistry>(&sc);
            failover::claim_parent(&mut c, &id, &tr, &clk, ts::ctx(&mut sc));
            ts::return_shared(c); ts::return_shared(id); ts::return_shared(tr);
        };
        clock::set_for_testing(&mut clk, T0 + LEASE + 10_000); // 10 s later: in the cooldown
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    #[test]
    #[expected_failure(abort_code = 11, location = om2m_access::failover)]
    fun stale_attestation_is_refused() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, SIGNED_AT + 30_001);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }

    #[test]
    #[expected_failure(abort_code = 11, location = om2m_access::failover)]
    fun attestation_from_the_future_is_refused() {
        let (mut sc, mut clk) = setup();
        enable(&mut sc, 3, 60_000, 30_000);
        clock::set_for_testing(&mut clk, SIGNED_AT - 5_001);
        claim(&mut sc, &clk, CANDIDATE, vector[PK1, PK2, PK3], vector[SIG1, SIG2, SIG3],
              vector[SIGNED_AT, SIGNED_AT, SIGNED_AT]);
        done(sc, clk);
    }
}
