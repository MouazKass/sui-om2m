package org.eclipse.om2m.sui.failover;

import org.junit.Test;

import java.util.Arrays;
import java.util.Collections;
import java.util.List;

import static org.junit.Assert.*;

/**
 * The plugin's half of the quorum early claim. The first test pins the exact
 * bytes and signature to the vectors in move/tests/early_claim_tests.move, so
 * what the plugin signs is what claim_parent_quorum verifies.
 */
public class EarlyClaimTest {

    static final String CLUSTER = "0xd726ecf6f7036ee3557cd6c7b93a49b231070e8eecada9cfa157e40e3f02e5d3";
    static final String PARENT = "0xbeef", CANDIDATE = "0xc0ffee";
    static final long LEASE = 2_200_000, SIGNED_AT = 1_010_000;

    static EarlyClaim.Signer key(int k) {
        byte[] seed = new byte[32];
        Arrays.fill(seed, (byte) k);
        return new EarlyClaim.Signer(seed);
    }

    static final EarlyClaim.View VIEW = new EarlyClaim.View(CLUSTER, 0, PARENT, LEASE);

    @Test public void messageAndSignatureMatchTheMoveVectors() {
        byte[] m = EarlyClaim.message(CLUSTER, 0, PARENT, LEASE, CANDIDATE, SIGNED_AT);
        assertEquals("7375692d6f6d326d2f6561726c792d636c61696d2f7631d726ecf6f7036ee3557cd6c7b93a49b231070e8eecada9cfa157e40e3f02e5d3"
                + "0000000000000000" + "000000000000000000000000000000000000000000000000000000000000beef"
                + "c091210000000000" + "0000000000000000000000000000000000000000000000000000000000c0ffee"
                + "50690f0000000000", EarlyClaim.hex(m));
        EarlyClaim.Attestation a = EarlyClaim.attest(key(1), VIEW, CANDIDATE, SIGNED_AT);
        assertEquals("81af0479fb2c6a478f339f5010e05ae109ac7d6fc9eb95db3c88dd14fc6c4d9918fa9759c1c44dd740377941927dfca87c2e321c9da64c68d3e936676706290a",
                EarlyClaim.hex(a.sig));
        assertEquals("0x29dfbf688abce7ab43bb8e70cae158ae961196e721440f515482f8ba1684390f", key(1).address);
    }

    @Test public void attestationSurvivesTheWire() {
        EarlyClaim.Attestation a = EarlyClaim.attest(key(2), VIEW, CANDIDATE, SIGNED_AT);
        EarlyClaim.Attestation b = EarlyClaim.parseAttestation(EarlyClaim.wire(a));
        assertNotNull(b);
        assertEquals(a.attester, b.attester);
        assertArrayEquals(a.sig, b.sig);
    }

    @Test public void tamperedAttestationIsDropped() {
        String w = EarlyClaim.wire(EarlyClaim.attest(key(2), VIEW, CANDIDATE, SIGNED_AT));
        assertNull(EarlyClaim.parseAttestation(w.replace("|" + SIGNED_AT + "|", "|" + (SIGNED_AT + 1) + "|")));
        // claiming to be another attester
        assertNull(EarlyClaim.parseAttestation(w.replace(key(2).address, key(3).address)));
    }

    @Test public void requestIsSignedByTheCandidate() {
        EarlyClaim.Signer c = key(3);
        EarlyClaim.Request r = EarlyClaim.parseRequest(EarlyClaim.request(c, VIEW, 5_000));
        assertNotNull(r);
        assertEquals(c.address, r.candidate);
        String forged = EarlyClaim.request(c, VIEW, 5_000).replaceFirst("\\|0x[0-9a-f]+\\|", "|" + key(4).address + "|");
        assertNull(EarlyClaim.parseRequest(forged));
    }

    @Test public void onlyAConfirmedSilenceIsAttested() {
        EarlyClaim.Request r = EarlyClaim.parseRequest(EarlyClaim.request(key(3), VIEW, 10_000));
        List<String> elig = Arrays.asList(key(3).address, key(4).address);
        assertTrue(EarlyClaim.shouldAttest(r, VIEW, true, elig, 10_500, 5_000));
        assertFalse("not confirmed by our own probes", EarlyClaim.shouldAttest(r, VIEW, false, elig, 10_500, 5_000));
        assertFalse("lease renewed since", EarlyClaim.shouldAttest(r,
                new EarlyClaim.View(CLUSTER, 0, PARENT, LEASE + 1), true, elig, 10_500, 5_000));
        assertFalse("candidate may not claim", EarlyClaim.shouldAttest(r, VIEW, true,
                Collections.singletonList(key(4).address), 10_500, 5_000));
        assertFalse("stale request", EarlyClaim.shouldAttest(r, VIEW, true, elig, 16_000, 5_000));
    }

    @Test public void everyNodePicksTheSameCandidate() {
        List<String> elig = Arrays.asList(key(1).address, key(2).address, key(3).address);
        List<String> heard = Arrays.asList(key(3).address, key(2).address);
        String first = EarlyClaim.candidate(elig, heard, PARENT, 0);
        assertEquals(EarlyClaim.candidate(elig, Arrays.asList(key(2).address, key(3).address), PARENT, 0), first);
        assertNotEquals(key(1).address, first);                    // not heard -> not picked
        assertNotEquals(first, EarlyClaim.candidate(elig, heard, PARENT, 1)); // next turn
        assertNull(EarlyClaim.candidate(elig, Collections.<String>emptyList(), PARENT, 0));
    }

    @Test public void usableKeepsOneFreshAttestationPerNonParentNode() {
        EarlyClaim.Attestation a1 = EarlyClaim.attest(key(1), VIEW, CANDIDATE, SIGNED_AT);
        EarlyClaim.Attestation a1b = EarlyClaim.attest(key(1), VIEW, CANDIDATE, SIGNED_AT + 100);
        EarlyClaim.Attestation a2 = EarlyClaim.attest(key(2), VIEW, CANDIDATE, SIGNED_AT);
        EarlyClaim.Attestation old = EarlyClaim.attest(key(3), VIEW, CANDIDATE, SIGNED_AT - 60_000);
        EarlyClaim.Attestation other = EarlyClaim.attest(key(4), VIEW, "0x1234", SIGNED_AT);
        List<EarlyClaim.Attestation> u = EarlyClaim.usable(Arrays.asList(a1, a1b, a2, old, other),
                VIEW, CANDIDATE, SIGNED_AT + 1_000, 30_000);
        assertEquals(2, u.size());
    }
}
