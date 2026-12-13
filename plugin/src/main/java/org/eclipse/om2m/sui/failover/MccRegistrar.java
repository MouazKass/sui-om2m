package org.eclipse.om2m.sui.failover;

import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;
import org.apache.commons.logging.Log;
import org.apache.commons.logging.LogFactory;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.atomic.AtomicLong;

/**
 * oneM2M Mcc registration that follows the on-chain parent.
 *
 * <p>Every node keeps one fixed, unique CSE-ID. Whenever this node is not the
 * parent named by the failover cluster object, it registers at the parent over
 * Mcc: a standard CREATE of a {@code <remoteCSE>} (ty=16) at the parent's
 * CSEBase, plus the matching local {@code <remoteCSE>} for the parent, so
 * requests are retargeted both ways. When the parent changes, the node deletes
 * its registration at the old parent and registers at the new one. Nothing is
 * restarted.
 *
 * <p>Why the plugin does this and not OM2M itself: OM2M's
 * {@code CSEInitializer} registers upward only when the CSEBase is absent from
 * its database (first start), and only at the registrar fixed in config.ini.
 * The resource database is durable, so a restarted CSE never registers again,
 * and the registrar cannot follow a parent that moves. The nodes therefore run
 * with {@code org.eclipse.om2m.cseAuthentication=false} (OM2M's own
 * registration off) and this class owns the Mcc link.
 *
 * <p>Invariant kept by {@link #reconcile}: a follower holds exactly one
 * {@code <remoteCSE>}, its registrar; the parent holds one per registered
 * follower and none pointing upward.
 */
public final class MccRegistrar {

    private static final Log LOG = LogFactory.getLog(MccRegistrar.class);
    private static final ObjectMapper JSON = new ObjectMapper();

    /** CSE type codes (oneM2M cseType). */
    public static final int CST_IN = 1, CST_MN = 2;

    /** One CSE of the cluster: CSE-ID (no leading slash), CSEBase name, type, PoA. */
    public static final class Cse {
        public final String id, name, poa;
        public final int cst;
        public Cse(String id, String name, int cst, String poa) {
            this.id = strip(id); this.name = strip(name); this.cst = cst;
            this.poa = poa.endsWith("/") ? poa : poa + "/";
        }
        /** Parse "cseId|cseName|cst|poa". */
        public static Cse parse(String spec) {
            String[] f = spec.trim().split("\\|");
            if (f.length != 4) throw new IllegalArgumentException("peer spec needs cseId|cseName|cst|poa: " + spec);
            return new Cse(f[0], f[1], Integer.parseInt(f[2].trim()), f[3].trim());
        }
        @Override public String toString() { return "/" + id + " (" + name + ", " + poa + ")"; }
        @Override public boolean equals(Object o) {
            return o instanceof Cse && ((Cse) o).id.equals(id) && ((Cse) o).poa.equals(poa);
        }
        @Override public int hashCode() { return id.hashCode() * 31 + poa.hashCode(); }
        private static String strip(String s) { s = s.trim(); return s.startsWith("/") ? s.substring(1) : s; }
    }

    /** Minimal HTTP seam so the logic is testable without a CSE. */
    public interface Http {
        Resp send(String method, String url, String jsonBody, Integer ty) throws IOException;
    }
    public static final class Resp {
        public final int code; public final String body;
        public Resp(int code, String body) { this.code = code; this.body = body == null ? "" : body; }
    }

    private final Cse self;
    private final String localBase;          // e.g. http://127.0.0.1:8282/
    private final String origin;             // admin originator, e.g. admin:admin
    private final String spId;               // M2M-SP-ID, OM2M default om2m.org
    private final Map<String, Cse> byAddress; // lower-case Sui address -> CSE
    private final Http http;
    private final long verifyPeriodMs;

    private volatile Cse registeredTo;       // registrar we are registered at, null if none
    // The CSE our local <remoteCSE> record points at. Kept separately from
    // registeredTo, which is cleared when a re-registration fails: if the
    // registrar then dies and this node becomes parent, the record must still
    // be removed (seen live 2026-12-09: the new parent kept the dead parent's record).
    private volatile Cse localRecordFor;
    private volatile long lastVerifiedMs;

    public MccRegistrar(Cse self, String localBase, String origin, String spId,
                        Map<String, Cse> byAddress, Http http, long verifyPeriodMs) {
        this.self = self;
        this.localBase = localBase.endsWith("/") ? localBase : localBase + "/";
        this.origin = origin;
        this.spId = spId;
        Map<String, Cse> m = new LinkedHashMap<>();
        for (Map.Entry<String, Cse> e : byAddress.entrySet()) m.put(e.getKey().toLowerCase(Locale.ROOT), e.getValue());
        this.byAddress = Collections.unmodifiableMap(m);
        this.http = http;
        this.verifyPeriodMs = verifyPeriodMs;
    }

    /**
     * v11 (warm-standby IN-CSE): every node's MN-CSE registers at the one
     * /in-cse, which runs on the parent node next to that node's own MN-CSE.
     * So the parent node's MN-CSE registers too (at its local standby that is
     * now active) instead of dropping its registration.
     */
    private volatile boolean registerWhenParent;
    public MccRegistrar registerWhenParent(boolean on) { this.registerWhenParent = on; return this;
    }

    public Cse self() { return self; }
    public Cse registeredTo() { return registeredTo; }

    /**
     * Bring the Mcc link in line with the chain. Idempotent and cheap when
     * nothing changed (one GET per verify period). Never throws.
     *
     * @param parentAddr current_parent from the cluster object (may be null)
     * @param selfAddr   this node's Sui address
     * @param chainPoa   the parent's PoA read from the chain, or null; when
     *                   present it overrides the configured address of the parent
     */
    public synchronized void reconcile(String parentAddr, String selfAddr, String chainPoa, long nowMs) {
        try {
            if (parentAddr == null || parentAddr.isEmpty()) return;
            if (parentAddr.equalsIgnoreCase(selfAddr) && !registerWhenParent) { becomeRegistrar(); return; }
            Cse target = targetFor(parentAddr, chainPoa);
            if (target == null) {
                LOG.warn("[mcc] parent " + parentAddr + " is not in sui.mcc.peer.*; cannot register");
                return;
            }
            if (target.equals(registeredTo) && nowMs - lastVerifiedMs < verifyPeriodMs) return;
            if (target.equals(registeredTo) && registrationPresent(target)) { lastVerifiedMs = nowMs; return; }
            Cse old = registeredTo;
            if (old != null && !old.equals(target)) deregisterAt(old);
            registeredTo = null;
            purgeLocal(target.id);
            if (localRecordFor != null && !localRecordFor.id.equals(target.id)) localRecordFor = null;
            if (!registerAt(target)) return;           // retried on the next sync
            if (!ensureLocalRecord(target)) return;
            localRecordFor = target;
            registeredTo = target;
            lastVerifiedMs = nowMs;
            LOG.info("[mcc] registered /" + self.id + " at parent " + target
                     + (old != null && !old.equals(target) ? " (was " + old + ")" : ""));
        } catch (Throwable t) {
            LOG.warn("[mcc] reconcile failed (retry next sync): " + t);
        }
    }

    /** Pure: which CSE the follower must register at. */
    Cse targetFor(String parentAddr, String chainPoa) {
        Cse c = byAddress.get(parentAddr.toLowerCase(Locale.ROOT));
        if (c == null) return null;
        if (chainPoa != null && !chainPoa.trim().isEmpty()) {
            Cse fromChain = new Cse(c.id, c.name, c.cst, chainPoa.trim());
            return fromChain;
        }
        return c;
    }

    /** This node is parent: drop its own upward registration, keep the followers'. */
    private void becomeRegistrar() throws IOException {
        Cse old = registeredTo != null ? registeredTo : localRecordFor;
        if (old != null) {
            deregisterAt(old);
            deleteLocal(old.name);
            registeredTo = null;
            localRecordFor = null;
            LOG.info("[mcc] this node is parent: deregistered from " + old);
        }
        // After a restart a parent cannot tell an old upward registration of its
        // own from a follower's registration: at the other node both are a
        // <remoteCSE> with this node's name, at the same path (seen live
        // 2026-12-09: probing them deleted a live follower's link). So it leaves
        // them; every follower re-verifies its own registration each period.
    }

    /** URL of our <remoteCSE> at the registrar: /~/{rid}/{rname}/{selfName}. */
    String regUrl(Cse registrar) {
        return registrar.poa + "~/" + registrar.id + "/" + registrar.name + "/" + self.name;
    }

    boolean registrationPresent(Cse registrar) {
        Resp r = safe("GET", regUrl(registrar), null, null);
        return r != null && r.code == 200;
    }

    /** CREATE <remoteCSE> for this node at the registrar; 409 = stale one, delete and recreate. */
    boolean registerAt(Cse registrar) throws IOException {
        String url = registrar.poa + "~/" + registrar.id;
        String body = csrBody(self, spId);
        for (int attempt = 0; attempt < 2; attempt++) {
            Resp r = http.send("POST", url, body, 16);
            if (r.code == 201) return true;
            if (r.code == 409 && attempt == 0) {
                LOG.info("[mcc] stale registration at " + registrar + "; deleting and recreating");
                http.send("DELETE", regUrl(registrar), null, null);
                continue;
            }
            LOG.warn("[mcc] registration at " + registrar + " failed: HTTP " + r.code + " " + abbrev(r.body));
            return false;
        }
        return false;
    }

    /** Local <remoteCSE> for the registrar, so this CSE can retarget to it. */
    boolean ensureLocalRecord(Cse registrar) throws IOException {
        String url = localBase + "~/" + self.id;
        String body = csrBody(registrar, spId);
        for (int attempt = 0; attempt < 2; attempt++) {
            Resp r = http.send("POST", url, body, 16);
            if (r.code == 201) return true;
            if (r.code == 409 && attempt == 0) { deleteLocal(registrar.name); continue; }
            LOG.warn("[mcc] local record for " + registrar + " failed: HTTP " + r.code + " " + abbrev(r.body));
            return false;
        }
        return false;
    }

    /** Best-effort DELETE of our registration at a registrar (it may be down). */
    void deregisterAt(Cse registrar) {
        Resp r = safe("DELETE", regUrl(registrar), null, null);
        LOG.info("[mcc] deregister at " + registrar + ": " + (r == null ? "unreachable" : "HTTP " + r.code));
    }

    private void deleteLocal(String rn) {
        safe("DELETE", localBase + "~/" + self.id + "/" + self.name + "/" + rn, null, null);
    }

    /**
     * Remove every local <remoteCSE> except the one for {@code keepId}: a
     * follower must not keep records of followers that registered while it was
     * parent, nor of an earlier registrar.
     */
    void purgeLocal(String keepId) throws IOException {
        Resp list = http.send("GET", localBase + "~/" + self.id + "?fu=1&ty=16", null, null);
        if (list.code != 200) return;
        for (String uri : uris(list.body)) {
            Resp one = safe("GET", localBase + "~" + (uri.startsWith("/") ? uri : "/" + uri), null, null);
            if (one == null || one.code != 200) continue;
            JsonNode csr = JSON.readTree(one.body).path("m2m:csr");
            String csi = csr.path("csi").asText("");
            String rn = csr.path("rn").asText("");
            if (csi.replaceFirst("^/", "").equals(keepId) || rn.isEmpty()) continue;
            deleteLocal(rn);
            LOG.info("[mcc] removed local remoteCSE " + rn + " (" + csi + ")");
        }
    }

    /** m2m:csr JSON describing {@code cse}, as OM2M's own CSEInitializer builds it. */
    static String csrBody(Cse cse, String spId) {
        ObjectNode csr = JSON.createObjectNode();
        csr.put("rn", cse.name);
        csr.put("cst", cse.cst);
        csr.put("csi", "/" + cse.id);
        csr.put("cb", "//" + spId + "/" + cse.id);
        csr.put("rr", true);
        ArrayNode poa = csr.putArray("poa");
        poa.add(cse.poa);
        ObjectNode root = JSON.createObjectNode();
        root.set("m2m:csr", csr);
        return root.toString();
    }

    static List<String> uris(String body) throws IOException {
        List<String> out = new ArrayList<>();
        JsonNode n = JSON.readTree(body).path("m2m:uril");
        if (n.isArray()) for (JsonNode u : n) out.add(u.asText());
        else if (n.isTextual()) for (String u : n.asText().trim().split("\\s+")) if (!u.isEmpty()) out.add(u);
        return out;
    }

    private Resp safe(String method, String url, String body, Integer ty) {
        try { return http.send(method, url, body, ty); } catch (IOException e) { return null; }
    }

    private static String abbrev(String s) { return s.length() > 200 ? s.substring(0, 200) + "..." : s; }

    /** Real HTTP: Java 8 HttpURLConnection, short timeouts. */
    public static Http urlConnection(final String origin) {
        final AtomicLong seq = new AtomicLong();
        return (method, url, jsonBody, ty) -> {
            HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
            c.setConnectTimeout(3000);
            c.setReadTimeout(5000);
            c.setRequestMethod(method);
            c.setRequestProperty("X-M2M-Origin", origin);
            c.setRequestProperty("X-M2M-RI", "mcc-" + seq.incrementAndGet());
            c.setRequestProperty("Accept", "application/json");
            if (jsonBody != null) {
                c.setDoOutput(true);
                c.setRequestProperty("Content-Type", "application/json" + (ty != null ? ";ty=" + ty : ""));
                try (OutputStream o = c.getOutputStream()) { o.write(jsonBody.getBytes(StandardCharsets.UTF_8)); }
            }
            int code = c.getResponseCode();
            InputStream in = code >= 400 ? c.getErrorStream() : c.getInputStream();
            String text = "";
            if (in != null) {
                try (InputStream i = in) {
                    ByteArrayOutputStream b = new ByteArrayOutputStream();
                    byte[] buf = new byte[4096]; int k;
                    while ((k = i.read(buf)) > 0) b.write(buf, 0, k);
                    text = new String(b.toByteArray(), StandardCharsets.UTF_8);
                }
            }
            c.disconnect();
            return new Resp(code, text);
        };
    }

    /**
     * Map this node's own resource ids onto the cluster-wide key that the
     * on-chain policy and the token index use. Non-hierarchical:
     * "/mn-cse-2/Csui-dac-ae" -> "/in-cse/Csui-dac-ae". Hierarchical:
     * "/mn-cse-2/mn-name-2/x" -> "/in-cse/in-name/x". Ids of other CSEs and
     * ids already canonical pass through unchanged.
     */
    public static String canonicalResource(String ri, String localId, String localName,
                                           String canonId, String canonName) {
        if (ri == null || localId == null || canonId == null) return ri;
        String lid = trimSlash(localId), cid = trimSlash(canonId);
        if (lid.isEmpty() || cid.isEmpty() || lid.equals(cid)) return ri;
        String lname = localName == null ? "" : trimSlash(localName);
        String cname = canonName == null ? "" : trimSlash(canonName);
        if (!lname.isEmpty() && !cname.isEmpty()) {
            String hp = "/" + lid + "/" + lname + "/";
            if (ri.startsWith(hp)) return "/" + cid + "/" + cname + "/" + ri.substring(hp.length());
        }
        String p = "/" + lid + "/";
        return ri.startsWith(p) ? "/" + cid + "/" + ri.substring(p.length()) : ri;
    }

    private static String trimSlash(String s) { return s.trim().replaceFirst("^/", ""); }
}
