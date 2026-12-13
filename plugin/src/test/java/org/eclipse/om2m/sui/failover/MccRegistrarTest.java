package org.eclipse.om2m.sui.failover;

import org.junit.Before;
import org.junit.Test;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import static org.junit.Assert.*;

/** Mcc registration that follows the on-chain parent, against a fake HTTP layer. */
public class MccRegistrarTest {

    static final String A1 = "0xa1", A2 = "0xa2", A3 = "0xa3";
    static final MccRegistrar.Cse C1 = new MccRegistrar.Cse("in-cse", "in-name", 1, "http://10.0.0.1:8282/");
    static final MccRegistrar.Cse C2 = new MccRegistrar.Cse("mn-cse-1", "mn-name-1", 2, "http://10.0.0.2:8282/");
    static final MccRegistrar.Cse C3 = new MccRegistrar.Cse("mn-cse-2", "mn-name-2", 2, "http://10.0.0.3:8282");

    /** Fake cluster: per-URL-prefix responses, records every call. */
    static final class Fake implements MccRegistrar.Http {
        final List<String> calls = new ArrayList<>();
        final Map<String, Integer> next = new HashMap<>();   // "METHOD url" -> code (consumed once)
        final Map<String, String> bodies = new HashMap<>();
        final java.util.Set<String> down = new java.util.HashSet<>();
        @Override public MccRegistrar.Resp send(String m, String url, String body, Integer ty) throws java.io.IOException {
            String k = m + " " + url;
            calls.add(k);
            for (String host : down) if (url.startsWith(host)) throw new java.io.IOException("down");
            Integer code = next.remove(k);
            if (code == null) code = m.equals("POST") ? 201 : m.equals("DELETE") ? 200 : 404;
            return new MccRegistrar.Resp(code, bodies.getOrDefault(k, "{}"));
        }
        long count(String prefix) { return calls.stream().filter(c -> c.startsWith(prefix)).count(); }
    }

    Fake http;
    MccRegistrar reg;   // this node = C3 (mn-cse-2)

    @Before public void setUp() {
        http = new Fake();
        http.bodies.put("GET http://127.0.0.1:8282/~/mn-cse-2?fu=1&ty=16", "{\"m2m:uril\":[]}");
        Map<String, MccRegistrar.Cse> peers = new LinkedHashMap<>();
        peers.put(A1, C1); peers.put(A2, C2); peers.put(A3, C3);
        reg = new MccRegistrar(C3, "http://127.0.0.1:8282", "admin:admin", "om2m.org", peers, http, 60_000);
        // the list GET answers 200 with an empty list
        http.next.put("GET http://127.0.0.1:8282/~/mn-cse-2?fu=1&ty=16", 200);
    }

    @Test public void followerRegistersAtParentAndRecordsItLocally() {
        reg.reconcile(A1, A3, null, 1_000);
        assertEquals(C1, reg.registeredTo());
        assertTrue(http.calls.contains("POST http://10.0.0.1:8282/~/in-cse"));
        assertTrue(http.calls.contains("POST http://127.0.0.1:8282/~/mn-cse-2"));
    }

    @Test public void nothingHappensWithinTheVerifyPeriod() {
        reg.reconcile(A1, A3, null, 1_000);
        int n = http.calls.size();
        reg.reconcile(A1, A3, null, 30_000);
        assertEquals(n, http.calls.size());
    }

    @Test public void verifyAfterPeriodIsOneGetWhenStillRegistered() {
        reg.reconcile(A1, A3, null, 1_000);
        http.next.put("GET http://10.0.0.1:8282/~/in-cse/in-name/mn-name-2", 200);
        int n = http.calls.size();
        reg.reconcile(A1, A3, null, 70_000);
        assertEquals(n + 1, http.calls.size());
        assertEquals(C1, reg.registeredTo());
    }

    @Test public void lostRegistrationIsRecreated() {
        reg.reconcile(A1, A3, null, 1_000);
        http.next.put("GET http://127.0.0.1:8282/~/mn-cse-2?fu=1&ty=16", 200);
        reg.reconcile(A1, A3, null, 70_000);   // verify GET -> 404
        assertEquals(2, http.count("POST http://10.0.0.1:8282/~/in-cse"));
        assertEquals(C1, reg.registeredTo());
    }

    @Test public void parentChangeDeregistersOldAndRegistersNew() {
        reg.reconcile(A1, A3, null, 1_000);
        http.next.put("GET http://127.0.0.1:8282/~/mn-cse-2?fu=1&ty=16", 200);
        reg.reconcile(A2, A3, null, 2_000);
        assertTrue(http.calls.contains("DELETE http://10.0.0.1:8282/~/in-cse/in-name/mn-name-2"));
        assertTrue(http.calls.contains("POST http://10.0.0.2:8282/~/mn-cse-1"));
        assertEquals(C2, reg.registeredTo());
    }

    @Test public void deadOldParentDoesNotBlockTheNewRegistration() {
        reg.reconcile(A1, A3, null, 1_000);
        http.down.add("http://10.0.0.1");
        http.next.put("GET http://127.0.0.1:8282/~/mn-cse-2?fu=1&ty=16", 200);
        reg.reconcile(A2, A3, null, 2_000);
        assertEquals(C2, reg.registeredTo());
    }

    @Test public void conflictDeletesStaleRegistrationAndRetries() {
        http.next.put("POST http://10.0.0.1:8282/~/in-cse", 409);
        reg.reconcile(A1, A3, null, 1_000);
        assertTrue(http.calls.contains("DELETE http://10.0.0.1:8282/~/in-cse/in-name/mn-name-2"));
        assertEquals(2, http.count("POST http://10.0.0.1:8282/~/in-cse"));
        assertEquals(C1, reg.registeredTo());
    }

    @Test public void failedRegistrationLeavesNodeUnregisteredForRetry() {
        http.next.put("POST http://10.0.0.1:8282/~/in-cse", 500);
        reg.reconcile(A1, A3, null, 1_000);
        assertNull(reg.registeredTo());
    }

    @Test public void becomingParentDropsOwnUpwardRegistration() {
        reg.reconcile(A1, A3, null, 1_000);
        reg.reconcile(A3, A3, null, 2_000);
        assertNull(reg.registeredTo());
        assertTrue(http.calls.contains("DELETE http://10.0.0.1:8282/~/in-cse/in-name/mn-name-2"));
        assertTrue(http.calls.contains("DELETE http://127.0.0.1:8282/~/mn-cse-2/mn-name-2/in-name"));
    }

    @Test public void newParentDropsRecordOfDeadParentEvenAfterFailedReRegistration() {
        reg.reconcile(A1, A3, null, 1_000);               // follower of C1
        http.down.add("http://10.0.0.1");                 // C1 dies
        reg.reconcile(A1, A3, null, 70_000);              // verify + re-register fail
        assertNull(reg.registeredTo());
        reg.reconcile(A3, A3, null, 80_000);              // this node takes over
        assertTrue(http.calls.contains("DELETE http://127.0.0.1:8282/~/mn-cse-2/mn-name-2/in-name"));
    }

    @Test public void parentAfterRestartLeavesFollowersRegistrationsAlone() {
        http.next.put("GET http://10.0.0.2:8282/~/mn-cse-1/mn-name-1/mn-name-2", 200);
        reg.reconcile(A3, A3, null, 1_000);
        assertEquals(0, http.count("DELETE"));
    }

    @Test public void followerPurgesLocalRecordsOfOtherCses() {
        http.bodies.put("GET http://127.0.0.1:8282/~/mn-cse-2?fu=1&ty=16",
                "{\"m2m:uril\":[\"/mn-cse-2/csr-a\",\"/mn-cse-2/csr-b\"]}");
        http.next.put("GET http://127.0.0.1:8282/~/mn-cse-2/csr-a", 200);
        http.bodies.put("GET http://127.0.0.1:8282/~/mn-cse-2/csr-a", "{\"m2m:csr\":{\"rn\":\"in-name\",\"csi\":\"/in-cse\"}}");
        http.next.put("GET http://127.0.0.1:8282/~/mn-cse-2/csr-b", 200);
        http.bodies.put("GET http://127.0.0.1:8282/~/mn-cse-2/csr-b", "{\"m2m:csr\":{\"rn\":\"mn-name-1\",\"csi\":\"/mn-cse-1\"}}");
        reg.reconcile(A1, A3, null, 1_000);
        assertTrue(http.calls.contains("DELETE http://127.0.0.1:8282/~/mn-cse-2/mn-name-2/mn-name-1"));
        assertFalse(http.calls.contains("DELETE http://127.0.0.1:8282/~/mn-cse-2/mn-name-2/in-name"));
    }

    @Test public void unknownParentIsNotRegistered() {
        reg.reconcile("0xdead", A3, null, 1_000);
        assertNull(reg.registeredTo());
        assertEquals(0, http.count("POST"));
    }

    @Test public void chainPoaOverridesConfiguredAddress() {
        reg.reconcile(A1, A3, "http://192.168.1.120:8282/", 1_000);
        assertTrue(http.calls.contains("POST http://192.168.1.120:8282/~/in-cse"));
    }

    @Test public void registrationBodyIsAStandardRemoteCse() throws Exception {
        String b = MccRegistrar.csrBody(C3, "om2m.org");
        com.fasterxml.jackson.databind.JsonNode csr = new com.fasterxml.jackson.databind.ObjectMapper().readTree(b).path("m2m:csr");
        assertEquals("mn-name-2", csr.path("rn").asText());
        assertEquals("/mn-cse-2", csr.path("csi").asText());
        assertEquals("//om2m.org/mn-cse-2", csr.path("cb").asText());
        assertEquals(2, csr.path("cst").asInt());
        assertTrue(csr.path("rr").asBoolean());
        assertEquals("http://10.0.0.3:8282/", csr.path("poa").get(0).asText());
    }

    @Test public void canonicalResourceMapsOnlyThisCse() {
        assertEquals("/in-cse/Csui-dac-ae",
                MccRegistrar.canonicalResource("/mn-cse-2/Csui-dac-ae", "mn-cse-2", "mn-name-2", "in-cse", "in-name"));
        assertEquals("/in-cse/in-name/sui-protected-cnt",
                MccRegistrar.canonicalResource("/mn-cse-2/mn-name-2/sui-protected-cnt", "mn-cse-2", "mn-name-2", "in-cse", "in-name"));
        assertEquals("/mn-cse-1/Cx",
                MccRegistrar.canonicalResource("/mn-cse-1/Cx", "mn-cse-2", "mn-name-2", "in-cse", "in-name"));
        assertEquals("/in-cse/Cx",
                MccRegistrar.canonicalResource("/in-cse/Cx", "in-cse", "in-name", "in-cse", "in-name"));
        assertEquals("/mn-cse-20/Cx",
                MccRegistrar.canonicalResource("/mn-cse-20/Cx", "mn-cse-2", "mn-name-2", "in-cse", "in-name"));
    }
}
