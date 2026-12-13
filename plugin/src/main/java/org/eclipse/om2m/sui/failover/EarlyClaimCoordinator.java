package org.eclipse.om2m.sui.failover;

import org.apache.commons.logging.Log;
import org.apache.commons.logging.LogFactory;

import java.util.ArrayList;
import java.util.Collection;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;

/**
 * Drives the quorum early claim on one node (v11). The state machine:
 *
 * <ol>
 *   <li><b>Suspect.</b> No signed heartbeat from the chain-named parent for
 *       {@code suspectAfterMs} (heartbeats every second over Ethernet).</li>
 *   <li><b>Confirm.</b> Probe the parent directly ({@code probes} times,
 *       {@code probeGapMs} apart): its CSE over HTTP and its broker over TCP.
 *       If anything answers, the parent is alive: nothing is signed. The
 *       chain state (epoch, parent, lease) is read at this point.</li>
 *   <li><b>Claim or attest.</b> Every node computes the same candidate
 *       ({@link EarlyClaim#candidate}). The candidate asks for attestations;
 *       each other node signs only if it has confirmed the silence itself.
 *       With a quorum the candidate submits claim_parent_quorum. A candidate
 *       that stays silent loses its turn after {@code turnMs}.</li>
 *   <li><b>Veto.</b> A live parent that sees a request naming it renews its
 *       lease at once, which voids every attestation on chain.</li>
 * </ol>
 * A beat from the parent at any point clears the suspicion. No method throws.
 */
public final class EarlyClaimCoordinator {

    private static final Log LOG = LogFactory.getLog(EarlyClaimCoordinator.class);

    // Per-origin topics (<prefix><cluster>/<sender>), like the heartbeats: the
    // loop-free broker mesh forwards only each node's own subtree
    // (deploy/mosquitto/gen-mesh-conf.sh).
    public static final String REQ_TOPIC = "om2m/failover/attest-req/";
    public static final String ATT_TOPIC = "om2m/failover/attest/";

    /** What the coordinator needs from the node (FailoverManager in production). */
    public interface Host {
        String self();
        String chainParent();
        /** Fresh chain read; null if it failed. */
        EarlyClaim.View readView();
        /** True if the parent answers on any channel (CSE HTTP or broker TCP). */
        boolean parentAnswers(String parent);
        void publish(String topic, String payload);
        /** Submit claim_parent_quorum; true on success. */
        boolean submit(List<EarlyClaim.Attestation> quorum);
        /** Parent veto: renew the lease now. */
        void renewLeaseNow();
    }

    public static final class Settings {
        public long suspectAfterMs = 3_000, probeGapMs = 500, turnMs = 5_000;
        public int probes = 2, quorum = 3;
        public long maxAgeMs = 30_000, requestEveryMs = 1_000, vetoMinGapMs = 10_000;
        public boolean canClaim = true;
        public Collection<String> claimants = new ArrayList<>();
    }

    private final Host host;
    private final Settings s;
    private final EarlyClaim.Signer me;
    private final String cluster;

    private final Map<String, Long> lastBeat = new ConcurrentHashMap<>();
    private final Map<String, EarlyClaim.Attestation> got = new ConcurrentHashMap<>();
    private volatile EarlyClaim.View confirmedView;    // non-null = silence confirmed
    private volatile long confirmedAtMs;
    private volatile long lastRequestMs, lastVetoMs;
    private volatile boolean submitting;

    public EarlyClaimCoordinator(Host host, Settings s, EarlyClaim.Signer me, String cluster) {
        this.host = host; this.s = s; this.me = me; this.cluster = cluster;
    }

    public boolean silenceConfirmed() { return confirmedView != null; }

    /** Every verified heartbeat. A beat from the parent clears the suspicion. */
    public void onBeat(String sender, long nowMs) {
        String n = EarlyClaim.norm(sender);
        lastBeat.put(n, nowMs);
        String p = host.chainParent();
        if (p != null && EarlyClaim.norm(p).equals(n) && confirmedView != null) {
            LOG.info("[early-claim] parent heard again; suspicion cleared");
            reset();
        }
    }

    void reset() { confirmedView = null; got.clear(); submitting = false; }

    private volatile long standDownUntilMs;

    /**
     * Another node announced a successful claim (the new-parent nudge): stop
     * collecting and never submit for {@code ms}, even before the chain read
     * shows the new parent (the indexer can lag a landed claim by seconds; a
     * second claim then only buys an on-chain abort, seen live).
     */
    public void standDown(long nowMs, long ms) {
        standDownUntilMs = nowMs + ms;
        reset();
    }

    /** Called every heartbeat period with how long the parent has been silent. */
    public void tick(long nowMs, long parentSilentMs) {
        try {
            String parent = host.chainParent();
            if (parent == null || EarlyClaim.norm(parent).equals(me.address)) { reset(); return; }
            if (parentSilentMs < s.suspectAfterMs) { if (confirmedView != null) reset(); return; }
            if (confirmedView == null) { confirm(parent, nowMs); return; }
            if (!EarlyClaim.norm(parent).equals(confirmedView.parent)) { reset(); return; }
            if (nowMs - confirmedAtMs > s.maxAgeMs) { reset(); return; }  // start over with a fresh view
            int turn = (int) ((nowMs - confirmedAtMs) / s.turnMs);
            String cand = EarlyClaim.candidate(s.claimants, heard(nowMs), confirmedView.parent, turn);
            if (cand == null || !cand.equals(me.address) || !s.canClaim) return;
            if (nowMs < standDownUntilMs) return;
            collect(nowMs);
        } catch (Throwable t) {
            LOG.warn("[early-claim] tick failed: " + t);
        }
    }

    private void confirm(String parent, long nowMs) throws InterruptedException {
        for (int i = 0; i < s.probes; i++) {
            if (i > 0) Thread.sleep(s.probeGapMs);
            if (host.parentAnswers(parent)) {
                LOG.info("[early-claim] parent " + parent + " missed heartbeats but answers probes: not signing");
                return;
            }
        }
        EarlyClaim.View v = host.readView();
        if (v == null || !v.parent.equals(EarlyClaim.norm(parent))) return;
        confirmedView = v;
        confirmedAtMs = nowMs;
        got.clear();
        LOG.warn("[early-claim] parent " + parent + " confirmed silent (heartbeats + " + s.probes
                 + " probes); epoch " + v.epoch + ", lease " + v.leaseExpiresMs);
    }

    /** Nodes heard within the suspect window (they are the live ones). */
    List<String> heard(long nowMs) {
        List<String> out = new ArrayList<>();
        for (Map.Entry<String, Long> e : lastBeat.entrySet())
            if (nowMs - e.getValue() < s.suspectAfterMs) out.add(e.getKey());
        if (!out.contains(me.address)) out.add(me.address);
        return out;
    }

    private void collect(long nowMs) {
        EarlyClaim.View v = confirmedView;
        if (v == null || submitting) return;
        got.putIfAbsent(me.address, EarlyClaim.attest(me, v, me.address, nowMs));   // our own
        List<EarlyClaim.Attestation> q = EarlyClaim.usable(new ArrayList<>(got.values()), v, me.address, nowMs, s.maxAgeMs);
        if (q.size() >= s.quorum) {
            // A free re-read first: if another candidate's claim already landed (or
            // the parent renewed), submitting would only buy an on-chain abort.
            EarlyClaim.View fresh = host.readView();
            if (fresh == null || !fresh.same(v)) {
                LOG.info("[early-claim] chain changed before our claim (another node claimed or the parent renewed); not submitting");
                reset();
                return;
            }
            submitting = true;
            List<EarlyClaim.Attestation> use = q.subList(0, s.quorum);
            LOG.warn("[early-claim] quorum of " + use.size() + " attestations; claiming parent (epoch " + v.epoch + ")");
            boolean ok = host.submit(new ArrayList<>(use));
            if (!ok) { LOG.warn("[early-claim] claim failed; starting over"); reset(); }
            return;
        }
        if (nowMs - lastRequestMs >= s.requestEveryMs) {
            lastRequestMs = nowMs;
            host.publish(REQ_TOPIC + cluster + "/" + me.address, EarlyClaim.request(me, v, nowMs));
        }
    }

    /** A request from a candidate. Attest, or (as the named parent) veto by renewing. */
    public void onRequest(String payload, long nowMs) {
        try {
            EarlyClaim.Request r = EarlyClaim.parseRequest(payload);
            if (r == null || r.candidate.equals(me.address)) return;
            String parent = host.chainParent();
            if (parent != null && EarlyClaim.norm(parent).equals(me.address) && r.view.parent.equals(me.address)) {
                if (nowMs - lastVetoMs >= s.vetoMinGapMs) {
                    lastVetoMs = nowMs;
                    LOG.warn("[early-claim] " + r.candidate + " asks to replace us but we are alive: renewing the lease (veto)");
                    host.renewLeaseNow();
                }
                return;
            }
            if (!EarlyClaim.shouldAttest(r, confirmedView, confirmedView != null, s.claimants, nowMs, s.maxAgeMs)) return;
            EarlyClaim.Attestation a = EarlyClaim.attest(me, confirmedView, r.candidate, nowMs);
            host.publish(ATT_TOPIC + cluster + "/" + me.address, EarlyClaim.wire(a));
            LOG.info("[early-claim] attested parent silence for candidate " + r.candidate);
        } catch (Throwable t) {
            LOG.warn("[early-claim] request handling failed: " + t);
        }
    }

    /** An attestation from another node: kept if it is for us. */
    public void onAttestation(String payload, long nowMs) {
        EarlyClaim.Attestation a = EarlyClaim.parseAttestation(payload);
        if (a == null || !a.candidate.equals(me.address) || confirmedView == null) return;
        if (!a.view.same(confirmedView)) return;
        got.put(a.attester, a);
    }
}
