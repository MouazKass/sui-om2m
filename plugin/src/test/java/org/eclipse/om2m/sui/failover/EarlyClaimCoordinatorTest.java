package org.eclipse.om2m.sui.failover;

import org.junit.Before;
import org.junit.Test;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

import static org.junit.Assert.*;

/**
 * Four nodes on an in-memory bus run the whole exchange: suspect, confirm by
 * probing, pick one candidate, attest, claim with a quorum of 3. The chain
 * check itself (claim_parent_quorum) is covered by the Move tests; here the
 * fake chain only records what would be submitted.
 */
public class EarlyClaimCoordinatorTest {

    static final String CLUSTER = "0xc1";
    static EarlyClaim.Signer key(int k) {
        byte[] seed = new byte[32];
        Arrays.fill(seed, (byte) k);
        return new EarlyClaim.Signer(seed);
    }

    final EarlyClaim.Signer P = key(9);                       // the parent
    final List<EarlyClaim.Signer> F = Arrays.asList(key(1), key(2), key(3), key(4));
    final List<Node> nodes = new ArrayList<>();
    boolean parentAlive;            // answers probes
    long lease = 5_000_000;
    int renewals;
    final List<List<EarlyClaim.Attestation>> submitted = new ArrayList<>();
    long now = 100_000;

    final class Node implements EarlyClaimCoordinator.Host {
        final EarlyClaim.Signer me;
        EarlyClaimCoordinator c;
        Node(EarlyClaim.Signer me) { this.me = me; }
        @Override public String self() { return me.address; }
        @Override public String chainParent() { return P.address; }
        @Override public EarlyClaim.View readView() { return new EarlyClaim.View(CLUSTER, 7, P.address, lease); }
        @Override public boolean parentAnswers(String p) { return parentAlive; }
        @Override public void publish(String topic, String payload) {
            for (Node n : nodes) {
                if (n == this) continue;
                if (topic.startsWith(EarlyClaimCoordinator.REQ_TOPIC)) n.c.onRequest(payload, now);
                else n.c.onAttestation(payload, now);
            }
            if (topic.startsWith(EarlyClaimCoordinator.REQ_TOPIC)) parentSees(payload);
        }
        @Override public boolean submit(List<EarlyClaim.Attestation> q) { submitted.add(q); return true; }
        @Override public void renewLeaseNow() { renewals++; lease += 60_000; }
    }

    /** The parent's own coordinator, alive, sees requests naming it. */
    EarlyClaimCoordinator parentCoord;
    void parentSees(String payload) { if (parentAlive && parentCoord != null) parentCoord.onRequest(payload, now); }

    EarlyClaimCoordinator.Settings settings(boolean canClaim) {
        EarlyClaimCoordinator.Settings s = new EarlyClaimCoordinator.Settings();
        s.probeGapMs = 0;
        s.claimants = Arrays.asList(F.get(0).address, F.get(1).address, F.get(2).address, F.get(3).address, P.address);
        s.canClaim = canClaim;
        return s;
    }

    @Before public void setUp() {
        nodes.clear();
        for (EarlyClaim.Signer k : F) {
            Node n = new Node(k);
            n.c = new EarlyClaimCoordinator(n, settings(true), k, CLUSTER);
            nodes.add(n);
        }
        Node pn = new Node(P);
        parentCoord = new EarlyClaimCoordinator(pn, settings(true), P, CLUSTER);
    }

    void beatsAmongFollowers() { for (Node a : nodes) for (Node b : nodes) a.c.onBeat(b.me.address, now); }

    void round(long silentMs) {
        beatsAmongFollowers();
        for (Node n : nodes) n.c.tick(now, silentMs);
        now += 1_000;
    }

    @Test public void deadParentIsReplacedWithAQuorumOfThree() {
        parentAlive = false;
        round(3_000);              // suspect + confirm on every node
        round(4_000);              // candidate asks, others attest
        round(5_000);              // candidate has the quorum and claims
        assertEquals(1, submitted.size());
        List<EarlyClaim.Attestation> q = submitted.get(0);
        assertEquals(3, q.size());
        String claimant = q.get(0).candidate;
        for (EarlyClaim.Attestation a : q) {
            assertEquals(claimant, a.candidate);
            assertNotEquals(P.address, a.attester);
        }
        assertEquals("one candidate, chosen the same way everywhere",
                EarlyClaim.candidate(settings(true).claimants, Arrays.asList(
                        F.get(0).address, F.get(1).address, F.get(2).address, F.get(3).address), P.address, 0), claimant);
    }

    @Test public void parentThatAnswersProbesIsNeverAttested() {
        parentAlive = true;           // heartbeats lost (e.g. broker hiccup) but the parent is up
        for (int i = 0; i < 5; i++) round(3_000 + i * 1_000);
        assertTrue(submitted.isEmpty());
        for (Node n : nodes) assertFalse(n.c.silenceConfirmed());
    }

    @Test public void oneNodeLosingTheParentCannotCauseAFailover() {
        parentAlive = false;
        // only node 0 stops hearing the parent; the others keep hearing it
        for (int i = 0; i < 6; i++) {
            beatsAmongFollowers();
            nodes.get(0).c.tick(now, 3_000 + i * 1_000);
            for (int k = 1; k < 4; k++) nodes.get(k).c.tick(now, 0);
            now += 1_000;
        }
        assertTrue(submitted.isEmpty());
    }

    @Test public void liveParentVetoesByRenewing() {
        // the followers' view of the parent is broken, but the parent itself is up and on the mesh
        parentAlive = false;
        round(3_000);
        parentAlive = true;           // it receives the requests
        round(4_000);
        assertTrue("parent renewed its lease", renewals >= 1);
    }

    @Test public void beatFromTheParentClearsTheSuspicion() {
        parentAlive = false;
        round(3_000);
        for (Node n : nodes) assertTrue(n.c.silenceConfirmed());
        for (Node n : nodes) n.c.onBeat(P.address, now);
        for (Node n : nodes) assertFalse(n.c.silenceConfirmed());
    }

    @Test public void nodeThatMayNotClaimStillAttests() {
        nodes.clear();
        for (int i = 0; i < 4; i++) {
            Node n = new Node(F.get(i));
            // the first in address order may not claim
            n.c = new EarlyClaimCoordinator(n, settings(i != 0), F.get(i), CLUSTER);
            nodes.add(n);
        }
        parentAlive = false;
        String first = EarlyClaim.candidate(settings(true).claimants, Arrays.asList(
                F.get(0).address, F.get(1).address, F.get(2).address, F.get(3).address), P.address, 0);
        int blocked = -1;
        for (int i = 0; i < 4; i++) if (F.get(i).address.equals(first)) blocked = i;
        nodes.clear();
        for (int i = 0; i < 4; i++) {
            Node n = new Node(F.get(i));
            n.c = new EarlyClaimCoordinator(n, settings(i != blocked), F.get(i), CLUSTER);
            nodes.add(n);
        }
        for (int i = 0; i < 12; i++) round(3_000 + i * 1_000);   // first candidate's turn passes
        assertFalse(submitted.isEmpty());
        assertNotEquals(first, submitted.get(0).get(0).candidate);
    }
}
