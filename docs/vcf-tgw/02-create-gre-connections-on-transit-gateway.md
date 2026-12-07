# Create GRE connections on an IBM Cloud Transit Gateway

Plan the four GRE tunnel address pairs, create two redundant GRE connections on the Transit Gateway, and wait until both connections are attached.

![The Transit Gateway side: two redundant GRE connections with two tunnels each, pointing at the two NSX edge nodes](../images/vcf-tgw-02-tgw-connections.drawio.svg)

[Download the diagram](../images/vcf-tgw-02-tgw-connections.drawio.svg). Bold items are created in this page; grey items exist already or are built in later pages. The numbers match the steps.

1. You plan the outer and inner tunnel addresses (Steps 1 and 2).
2. You create one redundant GRE connection per edge node on the Transit Gateway (Step 3).
3. You wait for both connections to attach and read the Transit Gateway BGP ASN (Steps 4 and 5).

By the end of this tutorial you will have:

- Four tunnel address sets, held in shell arrays.
- Two Transit Gateway connections, `<prefix>-edge-01` and `<prefix>-edge-02`, each with two tunnels, in status `attached`.

## Terms used in this tutorial

- **Redundant GRE connection**: a Transit Gateway connection of network type `redundant_gre`. It holds two tunnels, so one connection survives the loss of a tunnel.
- **Outer address**: the source and destination IP addresses of the GRE packet on the Classic network. The Transit Gateway side is `local_gateway_ip`; the NSX side is `remote_gateway_ip`.
- **Inner address**: the IP address on each end of the tunnel itself. BGP runs between the two inner addresses. They form a `/30` pair.
- **Classic-routable address**: an address in `10.0.0.0/8` that the IBM Cloud Classic private network carries.

## Before you begin

Finish [Collect NSX-T and Transit Gateway details for a VCF link](01-collect-nsx-and-transit-gateway-details.md) and keep the same shell open. This page uses `TGW_ID`, `TGW_ZONE`, `CONNECTION_PREFIX`, `EDGE0_UPLINK_IP`, `EDGE1_UPLINK_IP` and `BGP_LOCAL_ASN`.

## Step 1: Choose the outer addresses

Each edge node needs two tunnels, so two edge nodes need four tunnels. Each tunnel needs its own `local_gateway_ip`, the address the Transit Gateway uses as the GRE source. The Transit Gateway API accepts any address, so it does not enforce these rules when you create the connection. A wrong address fails later as a BGP session stuck in `Connect`.

- The address is in `10.0.0.0/8`. Addresses in other private ranges, such as `192.168.0.0/16`, were accepted by the API and their GRE packets did not reach the destination.
- The address is outside the subnet of the edge uplinks from page 1, because NSX rejects a GRE tunnel whose destination address overlaps a T0 uplink interface subnet.
- The four addresses are all different.
- The addresses come from the same `10.x.x.x` subnet as other working GRE connections on the same Transit Gateway. Arbitrary `10.x.x.x` subnets were not routed to the Transit Gateway infrastructure. For the first GRE connection on a gateway, ask IBM Cloud support which range is routable.

Choose four addresses, `10.x.x.a` to `10.x.x.d`.

## Step 2: Choose the inner addresses and define the arrays

The inner addresses are `/30` pairs. A pair of `100.65.0.x` addresses with a stride of 4 works:

| Tunnel | Transit Gateway side | NSX side | Network |
|---|---|---|---|
| 1 | `100.65.0.1` | `100.65.0.2` | `100.65.0.0/30` |
| 2 | `100.65.0.5` | `100.65.0.6` | `100.65.0.4/30` |
| 3 | `100.65.0.9` | `100.65.0.10` | `100.65.0.8/30` |
| 4 | `100.65.0.13` | `100.65.0.14` | `100.65.0.12/30` |

Tunnels 1 and 2 end on edge node 0. Tunnels 3 and 4 end on edge node 1. Define the parallel arrays; replace the placeholders with your addresses:

```bash
TUNNEL_NAMES=(
  "${CONNECTION_PREFIX}-e01-t1"
  "${CONNECTION_PREFIX}-e01-t2"
  "${CONNECTION_PREFIX}-e02-t1"
  "${CONNECTION_PREFIX}-e02-t2"
)
LOCAL_GW_IPS=("10.x.x.a" "10.x.x.b" "10.x.x.c" "10.x.x.d")
REMOTE_GW_IPS=("${EDGE0_UPLINK_IP}" "${EDGE0_UPLINK_IP}" "${EDGE1_UPLINK_IP}" "${EDGE1_UPLINK_IP}")
TGW_TUNNEL_IPS=("100.65.0.1" "100.65.0.5" "100.65.0.9" "100.65.0.13")
NSX_TUNNEL_IPS=("100.65.0.2" "100.65.0.6" "100.65.0.10" "100.65.0.14")
EDGE_INDICES=(0 0 1 1)
```

## Step 3: Create the two redundant GRE connections

The loop builds one JSON file per edge node, with two tunnels each, and creates the connection from it. `remote_bgp_asn` is the ASN of your NSX T0 gateway.

```bash
for edge_idx in 0 1; do
  conn_name="${CONNECTION_PREFIX}-edge-0$((edge_idx + 1))"
  tunnels="[]"
  for i in $(seq $((edge_idx * 2)) $((edge_idx * 2 + 1))); do
    tunnels=$(echo "$tunnels" | jq \
      --arg name "${TUNNEL_NAMES[$i]}" \
      --arg zone "$TGW_ZONE" \
      --arg lgw "${LOCAL_GW_IPS[$i]}" \
      --arg rgw "${REMOTE_GW_IPS[$i]}" \
      --argjson asn "$BGP_LOCAL_ASN" \
      --arg ltip "${TGW_TUNNEL_IPS[$i]}" \
      --arg rtip "${NSX_TUNNEL_IPS[$i]}" \
      '. + [{
        name: $name,
        zone: {name: $zone},
        local_gateway_ip: $lgw,
        remote_gateway_ip: $rgw,
        remote_bgp_asn: ($asn | tonumber),
        local_tunnel_ip: $ltip,
        remote_tunnel_ip: $rtip
      }]')
  done

  payload=$(jq -n \
    --arg gw_id "$TGW_ID" \
    --arg name "$conn_name" \
    --argjson tunnels "$tunnels" \
    '{
      gateway_id: $gw_id,
      name: $name,
      network_type: "redundant_gre",
      base_network_type: "classic",
      tunnels: $tunnels
    }')

  echo "Creating connection: ${conn_name}"
  echo "$payload" > "/tmp/${conn_name}.json"
  ibmcloud tg connection-rgre-create --file "/tmp/${conn_name}.json" --output json
done
```

Each iteration prints the connection that the Transit Gateway created.

## Step 4: Wait until both connections are attached

A connection moves from `pending` to `attached`, usually in 10 to 60 seconds. Capture the connection IDs first, because cleanup needs them. Then poll the status.

```bash
CONN_IDS=($(ibmcloud tg connections "$TGW_ID" --output json \
  | jq -r ".[] | select(.name | startswith(\"${CONNECTION_PREFIX}-edge\")) | .id"))
echo "Connection IDs: ${CONN_IDS[*]}"

while true; do
  statuses=$(ibmcloud tg connections "$TGW_ID" --output json \
    | jq -r ".[] | select(.name | startswith(\"${CONNECTION_PREFIX}-edge\")) | .status")
  if echo "$statuses" | grep -qv "attached"; then
    echo "  Still pending..."; sleep 10
  else
    echo "All connections attached."; break
  fi
done
```

The loop ends with `All connections attached.`

## Step 5: Read the Transit Gateway BGP ASN

The Transit Gateway assigns its own BGP ASN, `65521`, to the connections. The CLI does not show it, so read it from the Transit Gateway REST API:

```bash
TOKEN=$(ibmcloud iam oauth-tokens | awk '/IAM/{print $4}')
curl -sk -H "Authorization: Bearer $TOKEN" \
  "https://transit.cloud.ibm.com/v1/transit_gateways/${TGW_ID}/connections?version=2024-03-01" \
  | jq ".connections[] | select(.name | startswith(\"${CONNECTION_PREFIX}\")) |
    {name, status, tunnels: [.tunnels[] | {name, local_bgp_asn, status}]}"
```

The `local_bgp_asn` field of each tunnel shows `65521`. Page 3 uses this value as the remote ASN of the NSX BGP neighbors.

## Next steps

To undo this page, follow the connection deletion step in [Verify BGP sessions and fix a stuck connection](05-verify-bgp-and-fix-a-stuck-connection.md). Continue with [Create GRE tunnels and BGP neighbors in NSX-T](03-create-gre-tunnels-and-bgp-neighbors-in-nsx.md).
