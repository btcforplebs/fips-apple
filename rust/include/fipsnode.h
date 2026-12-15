// fipsnode: one whole FIPS node for an iOS packet tunnel. C ABI.
//
// One node per process (the tunnel extension). The tunnel owns the TUN:
// packets the node has for the phone arrive on the packet callback; packets
// the phone sends go in with FipsNodeSendPacket.
//
// The mesh key is the node's own key, generated or imported in the app, and
// is NEVER a Nostr account key. It is passed beside the config, never in it.
//
// Return codes:
//    0 ok
//   -1 config: bad key, bad YAML, missing callback, bad params JSON
//   -2 already running (stop first; a new config needs a restart)
//   -3 not running
//   -4 the node would not start (*error_out says why)
//   -5 control command not allowed (only show_* and connect pass)
//   -6 the node answered a control request with an error, or timed out
//   -7 the node's queue is full; the packet was dropped
//   -8 not an IPv6 packet
//   -9 internal error (a caught panic)
//
// Every char* returned, or written to an out slot, is the caller's: free it
// with FipsNodeFreeString. Out slots may be NULL when the text is not wanted.

#ifndef FIPSNODE_H
#define FIPSNODE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// One IPv6 packet from the mesh for the phone: write it to the TUN
// (packetFlow.writePackets). Called on the node's own threads, one packet at
// a time, and must not block: while it runs the node's queue fills and the
// node drops packets. The bytes are valid only during the call.
typedef void (*FipsNodePacketFn)(void *ctx, const uint8_t *packet, size_t len);

// One log line, no trailing newline. Any thread. Valid only during the call.
typedef void (*FipsNodeLogFn)(void *ctx, const char *line);

// Send the node's log to cb (NULL: stderr). filter is a tracing filter such
// as "info" or "info,fips=debug" (NULL: "info"); only the first call's
// filter takes effect. Call before FipsNodeStart to see its log.
void FipsNodeSetLogCallback(FipsNodeLogFn cb, void *ctx, const char *filter);

// Start the node as nsec (bech32 nsec1...) with config_yaml (the node YAML;
// NULL or "" is the default node). Blocks until the node is up (at most
// ~30 s): call it off the main thread. ctx is passed back to on_packet and
// must stay valid until FipsNodeStop returns.
// The config may not hold a key (node.identity.nsec is refused). The control
// socket (node.control) is forced off; use FipsNodeControl. No system TUN is
// created whatever tun.* says. dns.port is 0 (any free port) unless set. If node.rendezvous.nostr.advert_relays or
// dm_relays is not set, it is set to wss://relay.primal.net and
// wss://relay.btcforplebs.com (never upstream's damus/nos.lol defaults).
// On a failure, *error_out (if not NULL) is set to a message for the user.
int32_t FipsNodeStart(const char *nsec, const char *config_yaml,
                      FipsNodePacketFn on_packet, void *ctx, char **error_out);

// One IPv6 packet from the phone (packetFlow.readPackets) into the mesh.
// Never blocks. Push only packets from the node's own address to fd00::/8;
// the node answers anything else with ICMPv6 on the packet callback.
int32_t FipsNodeSendPacket(const uint8_t *packet, size_t len);

// Status as JSON. Never blocks: safe on the main thread.
// {"running":true,"npub":"npub1...","address":"fd..","mtu":1280,
//  "dns_server":"fd00::53",
//  "uptime_s":12,"packets_to_mesh":0,"bytes_to_mesh":0,"dropped_to_mesh":0,
//  "rejected_to_mesh":0,"packets_from_mesh":0,"bytes_from_mesh":0}
// Stopped: {"running":false,...}. Mid start/stop: {"running":false,"busy":true}.
// "dns_server" is there only while .fips names resolve (dns.enabled, the
// default). Give it to iOS as the tunnel's DNS server for the match domain
// "fips" (NEDNSSettings, matchDomains ["fips"]): lookups then arrive in
// FipsNodeSendPacket and are answered on the packet callback, <npub>.fips
// with the npub's fd address and any other name with NXDOMAIN. A query is
// never sent off the phone.
char *FipsNodeStatusJSON(void);

// Ask the node. command is "show_<name>" (show_status, show_peers,
// show_sessions, show_tree, show_transports, ...) or "connect";
// params_json is a JSON object or NULL. Blocks up to timeout_ms (capped at
// 30 s): call it off the main thread. On 0, *result_out is the answer's data
// as JSON; on -5/-6/-1 it is an error message.
int32_t FipsNodeControl(const char *command, const char *params_json,
                        uint32_t timeout_ms, char **result_out);

// The ports apps listen on through the bridge (op "listen"): new TCP and UDP
// flows to them pass the inbound filter from ANY mesh source; every other port
// keeps the inbound_from rule. Replaces the earlier set (count 0 clears it).
// A started node has none. Any thread. 0, or -3 when no node runs, -1 when
// ports is NULL with count > 0.
int32_t FipsNodeSetListenPorts(const uint16_t *ports, size_t count);

// A one-use 127.0.0.1 TCP port spliced to npub:port over the mesh (bridge op
// "stream"). *result_out gets {"port":P,"token":T,"proof":R} (free it with
// FipsNodeFreeString). Connect to P within 10 s, send T and a newline, and
// read R and a newline before sending anything else; a wrong or missing token
// closes that connection and the port keeps waiting (8 tries). The far side
// sees this node's npub and checks it itself. 0, -3 when no node runs, -1 for
// a bad npub or too many open streams (*result_out says which).
int32_t FipsNodeStream(const char *npub, uint16_t port, char **result_out);

// The network changed (NWPathMonitor update): re-check paths now. Cheap,
// any thread, a no-op when stopped.
void FipsNodeNetworkChanged(void);

// Stop the node and wait for it. Idempotent. No packet callback runs after
// it returns.
void FipsNodeStop(void);

// Key helpers, usable without a running node. NULL on a bad key.
char *FipsNodeGenerateNsec(void);
char *FipsNodeNpub(const char *nsec);
// The node's mesh address (fd...) for a key: the tunnel's own address,
// known before the node starts.
char *FipsNodeAddress(const char *nsec);

// Check a config the way FipsNodeStart would, without starting anything.
// 0, or -1 and *error_out set to a message for the user.
int32_t FipsNodeValidateConfig(const char *config_yaml, char **error_out);

// Free a string from this library. NULL is ignored.
void FipsNodeFreeString(char *s);

#ifdef __cplusplus
}
#endif

#endif
