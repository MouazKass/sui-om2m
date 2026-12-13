package org.eclipse.om2m.sui.failover;

import org.apache.commons.logging.Log;
import org.apache.commons.logging.LogFactory;

import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.function.Supplier;

/**
 * v11: the plugin inside a node's warm-standby /in-cse. Every node runs one,
 * kept current by the bridge replicator, so promotion needs no restart: it
 * only moves traffic. Until the chain names this node parent the standby is
 * passive: the DAS denies every consult here (no access decision is ever made
 * by a standby), nothing registers at it and the chain advertises another
 * node's address. It never runs failover or the trust engine: each node has
 * exactly one heartbeat signer, its MN-CSE.
 *
 * <p>The parent is re-read from the chain every {@code periodMs}. Until the
 * first successful read the standby counts as passive (fails closed).
 */
public final class StandbyGuard {

    private static final Log LOG = LogFactory.getLog(StandbyGuard.class);

    private final String self;
    private final Supplier<String> chainParent;   // throws or returns null on failure
    private volatile boolean active;
    private volatile String lastParent;
    private ScheduledExecutorService exec;

    public StandbyGuard(String selfAddr, Supplier<String> chainParent) {
        this.self = selfAddr;
        this.chainParent = chainParent;
    }

    /** True only while the chain names this node parent. */
    public boolean active() { return active; }

    /** One chain read; keeps the previous state if the read fails. */
    public void refresh() {
        try {
            String p = chainParent.get();
            if (p == null || p.isEmpty()) return;
            boolean now = p.equalsIgnoreCase(self);
            if (now != active || !p.equalsIgnoreCase(lastParent == null ? "" : lastParent)) {
                LOG.info("[standby] chain parent " + p + ": this /in-cse is "
                         + (now ? "ACTIVE (serving)" : "standby (passive)"));
            }
            lastParent = p;
            active = now;
        } catch (Throwable t) {
            LOG.warn("[standby] chain read failed, keeping state " + (active ? "active" : "standby") + ": " + t);
        }
    }

    public void start(long periodMs) {
        exec = Executors.newSingleThreadScheduledExecutor(r -> {
            Thread t = new Thread(r, "sui-standby");
            t.setDaemon(true);
            return t;
        });
        exec.scheduleWithFixedDelay(this::refresh, 0, periodMs, TimeUnit.MILLISECONDS);
    }

    /** Re-read now (the MQTT parent nudge). */
    public void nudge() {
        if (exec != null) exec.submit(this::refresh);
    }

    public void stop() { if (exec != null) exec.shutdownNow(); }
}
