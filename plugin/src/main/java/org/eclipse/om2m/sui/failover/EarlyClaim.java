package org.eclipse.om2m.sui.failover;

import org.bouncycastle.crypto.digests.Blake2bDigest;
import org.bouncycastle.crypto.params.Ed25519PrivateKeyParameters;
import org.bouncycastle.crypto.params.Ed25519PublicKeyParameters;
import org.bouncycastle.crypto.signers.Ed25519Signer;

import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Base64;
import java.util.Collection;
import java.util.List;
import java.util.Locale;

/**
 * Off-chain half of {@code failover::claim_parent_quorum} (v11): the message
 * an attester signs, the two MQTT messages of the exchange, and the pure rules
 * that decide who claims and who may attest.
 *
 * <p>The exchange, over the broker mesh (Ethernet):
 * <pre>
 *   candidate  -> om2m/failover/attest-req/&lt;cluster&gt;   ar1|... (signed by the candidate)
 *   attester   -> om2m/failover/attest/&lt;cluster&gt;       at1|... (Ed25519 over early_claim_message)
 * </pre>
 * An attester answers only after it has confirmed the parent silent itself
 * (heartbeats missing AND direct probes failing). The parent, if it is alive
 * and sees a request naming it, renews its lease at once: every attestation
 * signs the lease value, so the renewal voids them on chain.
 *
 * <p>Java 8, BouncyCastle only, no OM2M types: unit-testable.
 */
public final class EarlyClaim {

    public static final byte[] DOMAIN = "sui-om2m/early-claim/v1".getBytes(StandardCharsets.US_ASCII);
    public static final String REQ_TAG = "ar1", ATT_TAG = "at1";

    private EarlyClaim() {}

    // ------------------------------------------------------------------ message

    /**
     * The bytes failover::early_claim_message builds: domain || cluster ||
     * epoch || parent || lease_expires_ms || candidate || signed_at_ms
     * (addresses 32 raw bytes, u64 little-endian).
     */
    public static byte[] message(String cluster, long epoch, String parent, long leaseExpiresMs,
                                 String candidate, long signedAtMs) {
        ByteArrayOutputStream b = new ByteArrayOutputStream(23 + 3 * 32 + 3 * 8);
        b.write(DOMAIN, 0, DOMAIN.length);
        addr(b, cluster); u64(b, epoch); addr(b, parent); u64(b, leaseExpiresMs);
        addr(b, candidate); u64(b, signedAtMs);
        return b.toByteArray();
    }

    static void addr(ByteArrayOutputStream b, String a) {
        byte[] x = hex32(a);
        b.write(x, 0, 32);
    }

    static void u64(ByteArrayOutputStream b, long v) {
        for (int i = 0; i < 8; i++) b.write((int) (v >>> (8 * i)) & 0xff);
    }

    static byte[] hex32(String a) {
        String h = a.startsWith("0x") || a.startsWith("0X") ? a.substring(2) : a;
        if (h.length() > 64) throw new IllegalArgumentException("address too long: " + a);
        while (h.length() < 64) h = "0" + h;
        byte[] out = new byte[32];
        for (int i = 0; i < 32; i++) out[i] = (byte) Integer.parseInt(h.substring(2 * i, 2 * i + 2), 16);
        return out;
    }

    static String hex(byte[] b) {
        StringBuilder sb = new StringBuilder(b.length * 2);
        for (byte x : b) sb.append(String.format("%02x", x & 0xff));
        return sb.toString();
    }

    static byte[] unhex(String h) {
        if (h.length() % 2 != 0) throw new IllegalArgumentException("odd hex");
        byte[] out = new byte[h.length() / 2];
        for (int i = 0; i < out.length; i++) out[i] = (byte) Integer.parseInt(h.substring(2 * i, 2 * i + 2), 16);
        return out;
    }

    /** Sui address of a raw 32-byte Ed25519 public key: blake2b256(0x00 || pk). */
    public static String addressOf(byte[] pk32) {
        Blake2bDigest d = new Blake2bDigest(256);
        d.update((byte) 0x00);
        d.update(pk32, 0, pk32.length);
        byte[] out = new byte[32];
        d.doFinal(out, 0);
        return "0x" + hex(out);
    }

    static String norm(String a) {
        String h = a.toLowerCase(Locale.ROOT);
        if (h.startsWith("0x")) h = h.substring(2);
        while (h.length() < 64) h = "0" + h;
        return "0x" + h;
    }

    // ------------------------------------------------------------------ keys

    /** A node's own signing key (from its Sui keystore entry). */
    public static final class Signer {
        final Ed25519PrivateKeyParameters key;
        public final byte[] pk;
        public final String address;
        public Signer(byte[] seed32) {
            this.key = new Ed25519PrivateKeyParameters(seed32, 0);
            this.pk = key.generatePublicKey().getEncoded();
            this.address = addressOf(pk);
        }
        /** From a Sui keystore entry: base64(0x00 || 32-byte seed). */
        public static Signer fromKeystoreEntry(String b64) {
            byte[] raw = Base64.getDecoder().decode(b64);
            if (raw.length != 33 || raw[0] != 0x00) throw new IllegalArgumentException("not an ed25519 keystore entry");
            byte[] seed = new byte[32];
            System.arraycopy(raw, 1, seed, 0, 32);
            return new Signer(seed);
        }
        /** The first keystore entry that derives to {@code address}, or null. */
        public static Signer fromKeystore(String path, String address) {
            try {
                com.fasterxml.jackson.databind.JsonNode arr =
                    new com.fasterxml.jackson.databind.ObjectMapper().readTree(new java.io.File(path));
                for (com.fasterxml.jackson.databind.JsonNode e : arr) {
                    try {
                        Signer s = fromKeystoreEntry(e.asText());
                        if (s.address.equalsIgnoreCase(norm(address))) return s;
                    } catch (RuntimeException ignored) { /* not ed25519 */ }
                }
            } catch (Exception ignored) { /* no keystore: cannot sign, fails safe */ }
            return null;
        }
        byte[] sign(byte[] msg) {
            Ed25519Signer s = new Ed25519Signer();
            s.init(true, key);
            s.update(msg, 0, msg.length);
            return s.generateSignature();
        }
    }

    static boolean verify(byte[] pk, byte[] msg, byte[] sig) {
        try {
            if (pk.length != 32 || sig.length != 64) return false;
            Ed25519Signer s = new Ed25519Signer();
            s.init(false, new Ed25519PublicKeyParameters(pk, 0));
            s.update(msg, 0, msg.length);
            return s.verifySignature(sig);
        } catch (RuntimeException e) {
            return false;
        }
    }

    // ------------------------------------------------------------------ the state a claim is about

    /** What the chain said when the silence was confirmed. */
    public static final class View {
        public final String cluster, parent;
        public final long epoch, leaseExpiresMs;
        public View(String cluster, long epoch, String parent, long leaseExpiresMs) {
            this.cluster = norm(cluster); this.epoch = epoch; this.parent = norm(parent);
            this.leaseExpiresMs = leaseExpiresMs;
        }
        boolean same(View o) {
            return o != null && cluster.equals(o.cluster) && epoch == o.epoch
                && parent.equals(o.parent) && leaseExpiresMs == o.leaseExpiresMs;
        }
        String fields() { return cluster + "|" + epoch + "|" + parent + "|" + leaseExpiresMs; }
    }

    // ------------------------------------------------------------------ request (candidate -> all)

    public static final class Request {
        public final String candidate;
        public final View view;
        public final long tsMs;
        Request(String candidate, View view, long tsMs) {
            this.candidate = norm(candidate); this.view = view; this.tsMs = tsMs;
        }
    }

    /** ar1|candidate|cluster|epoch|parent|lease|ts|pkHex|sigHex (sig over everything before pkHex). */
    public static String request(Signer me, View v, long tsMs) {
        String unsigned = REQ_TAG + "|" + me.address + "|" + v.fields() + "|" + tsMs;
        byte[] sig = me.sign(unsigned.getBytes(StandardCharsets.UTF_8));
        return unsigned + "|" + hex(me.pk) + "|" + hex(sig);
    }

    /** Parse and verify a request; null unless well formed and signed by the candidate it names. */
    public static Request parseRequest(String payload) {
        try {
            String[] p = payload.split("\\|", -1);
            if (p.length != 9 || !REQ_TAG.equals(p[0])) return null;
            byte[] pk = unhex(p[7]), sig = unhex(p[8]);
            if (!addressOf(pk).equalsIgnoreCase(norm(p[1]))) return null;
            String unsigned = String.join("|", java.util.Arrays.copyOfRange(p, 0, 7));
            if (!verify(pk, unsigned.getBytes(StandardCharsets.UTF_8), sig)) return null;
            View v = new View(p[2], Long.parseLong(p[3]), p[4], Long.parseLong(p[5]));
            return new Request(p[1], v, Long.parseLong(p[6]));
        } catch (RuntimeException e) {
            return null;
        }
    }

    // ------------------------------------------------------------------ attestation (attester -> candidate)

    public static final class Attestation {
        public final String attester, candidate;
        public final View view;
        public final long signedAtMs;
        public final byte[] pk, sig;
        Attestation(String attester, String candidate, View view, long signedAtMs, byte[] pk, byte[] sig) {
            this.attester = norm(attester); this.candidate = norm(candidate); this.view = view;
            this.signedAtMs = signedAtMs; this.pk = pk; this.sig = sig;
        }
    }

    /** Sign "the parent of view v is silent; I support candidate c". */
    public static Attestation attest(Signer me, View v, String candidate, long signedAtMs) {
        byte[] sig = me.sign(message(v.cluster, v.epoch, v.parent, v.leaseExpiresMs, candidate, signedAtMs));
        return new Attestation(me.address, candidate, v, signedAtMs, me.pk, sig);
    }

    /** at1|attester|candidate|cluster|epoch|parent|lease|signedAt|pkHex|sigHex */
    public static String wire(Attestation a) {
        return ATT_TAG + "|" + a.attester + "|" + a.candidate + "|" + a.view.fields() + "|"
            + a.signedAtMs + "|" + hex(a.pk) + "|" + hex(a.sig);
    }

    /** Parse an attestation; null unless its signature verifies exactly as the chain will check it. */
    public static Attestation parseAttestation(String payload) {
        try {
            String[] p = payload.split("\\|", -1);
            if (p.length != 10 || !ATT_TAG.equals(p[0])) return null;
            byte[] pk = unhex(p[8]), sig = unhex(p[9]);
            if (!addressOf(pk).equalsIgnoreCase(norm(p[1]))) return null;
            View v = new View(p[3], Long.parseLong(p[4]), p[5], Long.parseLong(p[6]));
            long at = Long.parseLong(p[7]);
            if (!verify(pk, message(v.cluster, v.epoch, v.parent, v.leaseExpiresMs, p[2], at), sig)) return null;
            return new Attestation(p[1], p[2], v, at, pk, sig);
        } catch (RuntimeException e) {
            return null;
        }
    }

    // ------------------------------------------------------------------ pure rules

    /**
     * The node that should claim: the first of the claim-eligible nodes, in
     * address order, that is not the parent and is still heard. Every node
     * computes the same answer from the same heartbeats, so only one node
     * collects attestations; if it stays silent, the next one in order takes
     * its turn ({@code turn} = how many candidates have been passed over).
     */
    public static String candidate(Collection<String> claimEligible, Collection<String> heard,
                                   String parent, int turn) {
        List<String> order = new ArrayList<>();
        for (String a : claimEligible) {
            String n = norm(a);
            if (n.equals(norm(parent))) continue;
            boolean live = false;
            for (String h : heard) if (norm(h).equals(n)) live = true;
            if (live && !order.contains(n)) order.add(n);
        }
        java.util.Collections.sort(order);
        if (order.isEmpty()) return null;
        return order.get(Math.min(turn, order.size() - 1));
    }

    /**
     * Should this node sign the candidate's request? Only if it has itself
     * confirmed the parent silent (heartbeats AND direct probes), the request
     * is about the chain state it saw, the candidate is allowed to claim and is
     * not the parent, and the request is fresh.
     */
    public static boolean shouldAttest(Request r, View mine, boolean silenceConfirmed,
                                       Collection<String> claimEligible, long nowMs, long maxAgeMs) {
        if (r == null || mine == null || !silenceConfirmed) return false;
        if (!r.view.same(mine)) return false;
        if (r.candidate.equals(mine.parent)) return false;
        boolean eligible = false;
        for (String a : claimEligible) if (norm(a).equals(r.candidate)) eligible = true;
        return eligible && Math.abs(nowMs - r.tsMs) <= maxAgeMs;
    }

    /**
     * Keep the attestations that count for this candidate and chain state: one
     * per attester, never the parent's, signed within {@code maxAgeMs}.
     */
    public static List<Attestation> usable(Collection<Attestation> got, View v, String candidate,
                                           long nowMs, long maxAgeMs) {
        List<Attestation> out = new ArrayList<>();
        java.util.Set<String> seen = new java.util.HashSet<>();
        for (Attestation a : got) {
            if (a == null || !a.view.same(v) || !a.candidate.equals(norm(candidate))) continue;
            if (a.attester.equals(v.parent) || !seen.add(a.attester)) continue;
            if (nowMs > a.signedAtMs + maxAgeMs || a.signedAtMs > nowMs + 5_000) continue;
            out.add(a);
        }
        return out;
    }
}
