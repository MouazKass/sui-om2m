package org.eclipse.om2m.sui.config;

import java.io.IOException;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.Paths;
import java.util.Properties;

/**
 * Reads runtime config from $OM2M_HOME/configuration/sui.properties.
 *
 * <p>The file is created on first install by the deploy script and
 * holds the Sui package ID (assigned by `sui client publish`), the
 * IDs of the shared registry objects, the path to the Sui CLI binary,
 * and the MQTT broker URL.
 */
public final class SuiConfig {

    public final String suiCliPath;
    public final String suiEnv;          // "testnet" by deployment choice
    public final String packageId;       // 0x... package ID after publish: the CALL target
    /**
     * Type-origin ("original") package id, used ONLY to spell Move type names
     * (dynamic-field keys). After a compatible upgrade, call targets move to the
     * new package id but every type keeps the id of the package that first
     * defined it (here the v8 publish). Key sui.package.original.id; defaults to
     * sui.package.id, which is exactly right before any upgrade.
     */
    public final String packageOriginalId;
    public final String identityRegistryId;
    public final String trustRegistryId;
    public final String policyRegistryId;
    public final String auditTrailId;
    public final String clusterId;       // failover cluster shared obj
    public final String suiClockId;      // always 0x6 on Sui
    public final String nodeAddress;     // this CSE's Sui address
    public final long   gasBudget;       // mist
    /** sui.gas.source: auto (coin, else address balance) | coin | address. */
    public final org.eclipse.om2m.sui.sdk.GasPlan.Mode gasSource;
    public final String mqttBrokerUrl;   // tcp://10.25.96.200:1883
    public final String trustAdminCapId; // per-node AdminCap, for trust engine writes
    public final long   heartbeatPeriodMs;
    public final long   heartbeatTimeoutMs;
    public final long   leaseAnchorPeriodMs;
    public final long   parentSelfCheckPeriodMs;
    public final String dasApocPath;     // CSE NOTIFY dispatch path for this DAS
    public final long   minTrust;        // trust gate fed into the PTB
    public final boolean useNativeRpc;   // true = bypass CLI, use BCS+RPC
    public final long    cacheTtlMs;       // decision-cache TTL in ms; 0 = disabled (default)
    public final String  rpcUrl;          // legacy fullnode JSON-RPC endpoint (kept for compatibility; no longer used for on-chain reads/writes)
    public final String  graphqlUrl;      // Sui GraphQL endpoint used for all on-chain reads, simulate and execute
    public final String  keystorePath;    // path to sui.keystore file
    public final String  parentPoa;        // this node's HTTP PoA when acting as parent
    public final String  poaFilePath;      // where to persist the current parent PoA for followers
    // F3: DENY handling (see das.DenyGuard / das.DenyLog / NativePtbBuilder.precheckThenSubmit)
    public final boolean precheckEnabled;      // simulate before paying; DENYs cost no gas
    public final long    denyCacheTtlMs;       // repeat DENY served locally within this TTL; 0 = off
    public final int     denyCacheMax;         // LRU bound on cached DENY keys
    public final int     denyRateMax;          // verdict DENYs per originator per window before throttling; 0 = off
    public final long    denyRateWindowMs;
    public final String  denyLogPath;          // JSON-lines DENY log; empty = no file
    public final long    denyLogMaxBytes;
    public final int     denyLogKeep;
    public final boolean denyAuditFlushEnabled; // v9 only: anchor DENY batches on-chain
    public final long    denyAuditFlushIntervalMs;
    public final boolean policyDeviceBinding;   // v10: step 4 = policy::evaluate_with_device
    // Mcc registration that follows the on-chain parent (failover.MccRegistrar).
    public final boolean mccEnabled;            // sui.mcc.enabled
    public final String  cseId;                 // this node's CSE-ID, e.g. mn-cse-1
    public final String  cseName;               // this node's CSEBase name, e.g. mn-name-1
    public final int     cseType;               // 1 = IN-CSE, 2 = MN-CSE (CSEBase cst)
    public final String  canonicalCseId;        // cluster-wide resource key prefix (on-chain), in-cse
    public final String  canonicalCseName;      // in-name
    public final String  localCseBase;          // this CSE over HTTP from inside the container
    public final String  mccOrigin;             // originator for Mcc requests (OM2M admin)
    public final String  mccSpId;               // M2M-SP-ID (OM2M default om2m.org)
    public final long    mccVerifyPeriodMs;     // re-check the registration at the parent this often
    /** sui.mcc.peer.<sui address> = cseId|cseName|cst|poa, one per cluster node (self included). */
    public final java.util.Map<String, String> mccPeers;
    // v11: quorum early claim (failover.EarlyClaimCoordinator).
    public final boolean earlyClaimEnabled;     // failover.early.claim.enabled
    public final long    suspectAfterMs;        // parent silence before probing
    public final int     earlyQuorum;           // must equal the cluster's on-chain quorum
    public final long    earlyMaxAgeMs;         // must not exceed the on-chain max_age_ms
    public final boolean canClaim;              // this node may become parent
    /** Addresses allowed to claim (the same list on every node). */
    public final java.util.List<String> claimants;
    // v11: warm-standby IN-CSE.
    /** This plugin runs inside a node's standby /in-cse: no failover, no Mcc; DAS only while parent. */
    public final boolean standbyMode;
    public final long    standbyCheckPeriodMs;  // how often the standby re-reads the chain parent
    /** This CSE's own PoA as advertised in its Mcc registration (default: sui.parent.poa). */
    public final String  csePoa;
    /** The parent node's MN-CSE also registers at the (local) /in-cse. */
    public final boolean mccRegisterWhenParent;
    // Provisioning maps: populated by the IN-CSE when tokens are minted.
    private final java.util.Map<String,String> addrIndex =
        new java.util.concurrent.ConcurrentHashMap<>();
    private final java.util.Map<String,String> tokenIndex =
        new java.util.concurrent.ConcurrentHashMap<>();

    private SuiConfig(Properties p) {
        this.suiCliPath          = req(p, "sui.cli.path");
        this.suiEnv              = p.getProperty("sui.env", "testnet");
        this.packageId           = req(p, "sui.package.id");
        this.packageOriginalId   = resolveOriginalId(p.getProperty("sui.package.original.id"), this.packageId);
        this.identityRegistryId  = req(p, "sui.identity.registry.id");
        this.trustRegistryId     = req(p, "sui.trust.registry.id");
        this.policyRegistryId    = req(p, "sui.policy.registry.id");
        this.auditTrailId        = req(p, "sui.audit.trail.id");
        this.clusterId           = p.getProperty("sui.failover.cluster.id", "");
        this.suiClockId          = p.getProperty("sui.clock.id", "0x6");
        this.nodeAddress         = req(p, "sui.node.address");
        this.gasBudget           = Long.parseLong(p.getProperty("sui.gas.budget", "20000000"));
        this.gasSource           = org.eclipse.om2m.sui.sdk.GasPlan.Mode.parse(p.getProperty("sui.gas.source", "auto"));
        this.mqttBrokerUrl       = req(p, "mqtt.broker.url");
        this.trustAdminCapId     = p.getProperty("trust.admin.cap.id", "").trim();
        this.heartbeatPeriodMs   = Long.parseLong(p.getProperty("failover.heartbeat.period.ms",  "5000"));
        this.heartbeatTimeoutMs  = Long.parseLong(p.getProperty("failover.heartbeat.timeout.ms","15000"));
        this.leaseAnchorPeriodMs = Long.parseLong(p.getProperty("failover.lease.anchor.period.ms","600000"));
        this.parentSelfCheckPeriodMs = Long.parseLong(p.getProperty("failover.parent.selfcheck.period.ms","15000"));
        this.dasApocPath         = p.getProperty("sui.das.apoc.path", "sui-das");
        this.minTrust            = Long.parseLong(p.getProperty("sui.min.trust", "50"));
        this.useNativeRpc        = Boolean.parseBoolean(p.getProperty("sui.use.native.rpc", "false"));
        this.cacheTtlMs          = Long.parseLong(p.getProperty("sui.das.cache.ttl.ms", "0"));
        this.rpcUrl              = p.getProperty("sui.rpc.url", "https://fullnode.testnet.sui.io:443");
        // Public fullnodes no longer serve JSON-RPC. sui.graphql.url wins; if
        // unset it is derived from sui.rpc.url for the public Sui hosts, and
        // otherwise defaults to testnet GraphQL.
        String gq = p.getProperty("sui.graphql.url", "").trim();
        this.graphqlUrl          = !gq.isEmpty() ? gq
                                 : org.eclipse.om2m.sui.sdk.SuiGraphQlClient.deriveFromRpcUrl(this.rpcUrl);
        this.keystorePath        = p.getProperty("sui.keystore.path",
                                     System.getProperty("user.home") + "/.sui/sui_config/sui.keystore");
        this.parentPoa           = p.getProperty("sui.parent.poa", "");
        this.poaFilePath         = p.getProperty("sui.poa.file.path", "/etc/sui-cluster/current-parent-poa");
        this.precheckEnabled     = Boolean.parseBoolean(p.getProperty("sui.das.precheck.enabled", "true").trim());
        this.denyCacheTtlMs      = Long.parseLong(p.getProperty("sui.das.deny.cache.ttl.ms", "10000").trim());
        this.denyCacheMax        = Integer.parseInt(p.getProperty("sui.das.deny.cache.max", "1024").trim());
        this.denyRateMax         = Integer.parseInt(p.getProperty("sui.das.deny.rate.max", "30").trim());
        this.denyRateWindowMs    = Long.parseLong(p.getProperty("sui.das.deny.rate.window.ms", "60000").trim());
        this.denyLogPath         = p.getProperty("sui.das.deny.log.path", "/var/lib/sui-om2m/deny-log.jsonl").trim();
        this.denyLogMaxBytes     = Long.parseLong(p.getProperty("sui.das.deny.log.max.bytes", "5242880").trim());
        this.denyLogKeep         = Integer.parseInt(p.getProperty("sui.das.deny.log.keep", "3").trim());
        this.denyAuditFlushEnabled = Boolean.parseBoolean(p.getProperty("sui.das.deny.audit.flush.enabled", "false").trim());
        // Floor at the contract's minimum batch interval (5 min): a faster flush would only abort.
        this.denyAuditFlushIntervalMs = Math.max(300_000L,
            60_000L * Long.parseLong(p.getProperty("sui.das.deny.audit.flush.interval.min", "15").trim()));
        // v10 only: the function does not exist in v8/v9 packages. Off by default;
        // a bound resource then fails closed (E_DEVICE_BOUND), never open.
        this.policyDeviceBinding = Boolean.parseBoolean(p.getProperty("sui.policy.device.binding", "false").trim());
        this.mccEnabled          = Boolean.parseBoolean(p.getProperty("sui.mcc.enabled", "false").trim());
        this.cseId               = p.getProperty("sui.cse.id", "in-cse").trim().replaceFirst("^/", "");
        this.cseName             = p.getProperty("sui.cse.name", "in-name").trim();
        this.cseType             = Integer.parseInt(p.getProperty("sui.cse.type", "1").trim());
        this.canonicalCseId      = p.getProperty("sui.resource.canonical.cse.id", "in-cse").trim().replaceFirst("^/", "");
        this.canonicalCseName    = p.getProperty("sui.resource.canonical.cse.name", "in-name").trim();
        this.localCseBase        = p.getProperty("sui.cse.local.base", "http://127.0.0.1:8282/").trim();
        this.mccOrigin           = p.getProperty("sui.mcc.origin", "admin:admin").trim();
        this.mccSpId             = p.getProperty("sui.mcc.sp.id", "om2m.org").trim();
        this.mccVerifyPeriodMs   = Long.parseLong(p.getProperty("sui.mcc.verify.period.ms", "60000").trim());
        java.util.Map<String, String> peers = new java.util.LinkedHashMap<>();
        for (String k : p.stringPropertyNames()) {
            if (k.startsWith("sui.mcc.peer.")) peers.put(k.substring("sui.mcc.peer.".length()).trim(), p.getProperty(k).trim());
        }
        this.mccPeers            = java.util.Collections.unmodifiableMap(peers);
        this.earlyClaimEnabled   = Boolean.parseBoolean(p.getProperty("failover.early.claim.enabled", "false").trim());
        this.suspectAfterMs      = Long.parseLong(p.getProperty("failover.suspect.after.ms", "3000").trim());
        this.earlyQuorum         = Integer.parseInt(p.getProperty("failover.early.quorum", "3").trim());
        this.earlyMaxAgeMs       = Long.parseLong(p.getProperty("failover.early.max.age.ms", "30000").trim());
        this.canClaim            = Boolean.parseBoolean(p.getProperty("failover.can.claim", "true").trim());
        java.util.List<String> cl = new java.util.ArrayList<>();
        for (String a : p.getProperty("failover.claimants", "").split(",")) if (!a.trim().isEmpty()) cl.add(a.trim());
        this.claimants           = java.util.Collections.unmodifiableList(cl);
        this.standbyMode         = Boolean.parseBoolean(p.getProperty("sui.standby.mode", "false").trim());
        this.standbyCheckPeriodMs = Long.parseLong(p.getProperty("sui.standby.check.period.ms", "2000").trim());
        this.csePoa              = p.getProperty("sui.cse.poa", p.getProperty("sui.parent.poa", "")).trim();
        this.mccRegisterWhenParent = Boolean.parseBoolean(p.getProperty("sui.mcc.register.when.parent", "false").trim());
    }

    private static String req(Properties p, String key) {
        String v = p.getProperty(key);
        if (v == null || v.trim().isEmpty()) {
            throw new IllegalStateException("Missing required config key: " + key);
        }
        return v;
    }

    /** sui.package.original.id if set, else sui.package.id (correct until the first upgrade). */
    static String resolveOriginalId(String original, String packageId) {
        return (original == null || original.trim().isEmpty()) ? packageId : original.trim();
    }

    /** For tests: build from in-memory properties (no files, no global side effects). */
    static SuiConfig fromProperties(Properties p) { return new SuiConfig(p); }

    public static SuiConfig load() {
        String home = System.getenv().getOrDefault("OM2M_HOME", ".");
        Path file = Paths.get(home, "configuration", "sui.properties");
        Properties p = new Properties();
        try (InputStream in = Files.newInputStream(file)) {
            p.load(in);
        } catch (IOException e) {
            throw new IllegalStateException("Cannot read " + file, e);
        }
        SuiConfig cfg = new SuiConfig(p);
        // Components that are handed the legacy sui.rpc.url (NativePtbBuilder
        // via SuiDasService/activator, IdentityRegistryMembers via TrustConfig)
        // resolve it through the SDK to this endpoint.
        org.eclipse.om2m.sui.sdk.SuiGraphQlClient.setConfiguredEndpoint(cfg.graphqlUrl);
        // Optionally load originator->address and originator+resource->token
        // mappings from sui.mappings.properties (siblings to sui.properties).
        // Keys:
        //   addr.<originator>=<0x sui address>
        //   token.<originator>::<resource-id>=<0x token object id>
        Path mapFile = Paths.get(home, "configuration", "sui.mappings.properties");
        if (Files.exists(mapFile)) {
            Properties mp = new Properties();
            try (InputStream min = Files.newInputStream(mapFile)) {
                mp.load(min);
                for (String key : mp.stringPropertyNames()) {
                    String value = mp.getProperty(key);
                    if (key.startsWith("addr.")) {
                        cfg.registerAddress(key.substring(5), value);
                    } else if (key.startsWith("token.")) {
                        String rest = key.substring(6);
                        int sep = rest.indexOf("::");
                        if (sep > 0) {
                            String originator = rest.substring(0, sep);
                            String resourceId = rest.substring(sep + 2);
                            cfg.registerToken(originator, resourceId, value);
                        }
                    }
                }
            } catch (IOException e) {
                throw new IllegalStateException("Cannot read " + mapFile, e);
            }
        }
        return cfg;
    }

    // --- Originator -> Sui identity provisioning ---------------------------
    public void registerAddress(String originator, String suiAddress) {
        addrIndex.put(originator, suiAddress);
    }
    public void registerToken(String originator, String resourceId, String tokenObjectId) {
        tokenIndex.put(originator + "::" + resourceId, tokenObjectId);
    }
    public String resolveAddress(String originator) {
        return addrIndex.get(originator);
    }
    public String resolveToken(String originator, String resourceId) {
        return tokenIndex.get(originator + "::" + resourceId);
    }
}
