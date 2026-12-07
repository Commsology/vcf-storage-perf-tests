# Create GRE tunnels and BGP neighbors in NSX-T for VCF

Create four native GRE tunnels on the VCF workload T0 gateway that mirror the Transit Gateway connections, then add one BGP neighbor for each tunnel.

![The NSX side: four GRE tunnels from two edge nodes on the T0 gateway, each with a BGP neighbor, matching the Transit Gateway connections](../images/vcf-tgw-03-nsx-tunnels-bgp.drawio.svg)

[Download the diagram](../images/vcf-tgw-03-nsx-tunnels-bgp.drawio.svg). Bold items are created in this page; grey items come from earlier pages. The numbers match the steps.

1. You create the four GRE tunnels on the T0 gateway (Step 1) and check them (Step 2).
2. You create one BGP neighbor per tunnel (Step 3) and check them (Step 4).

By the end of this tutorial you will have:

- Four `GreTunnel` objects on the workload T0 gateway, two on each edge node.
- Four BGP neighbors with remote ASN `65521`, one per tunnel.

## Terms used in this tutorial

- **Native GRE tunnel**: the `GreTunnel` resource of NSX 4.x. It needs no IPsec configuration.
- **BGP neighbor**: the NSX configuration of one BGP peer. Here each peer is the Transit Gateway end of one tunnel.
- **Keepalive and hold-down time**: BGP sends a keepalive message every `keep_alive_time` seconds. It declares the peer dead after `hold_down_time` seconds without one.

## Before you begin

Finish [Create GRE connections on an IBM Cloud Transit Gateway](02-create-gre-connections-on-transit-gateway.md) in the same shell. This page uses the arrays from page 2 and the NSX helpers from page 1.

## Step 1: Create the four GRE tunnels

Each tunnel is pinned to one edge node through `edge_path`. The field names differ between NSX and the Transit Gateway. NSX `destination_address` is the Transit Gateway `local_gateway_ip`, and NSX `source_address` is the Transit Gateway `remote_gateway_ip`. The [reference page](06-gre-and-bgp-field-mapping.md) lists every pair. The MTU of the tunnel is 9000, and tunnel keepalive is off.

```bash
nsx_session

for i in "${!TUNNEL_NAMES[@]}"; do
  name="${TUNNEL_NAMES[$i]}"
  edge_path="/infra/sites/default/enforcement-points/default/edge-clusters/${EDGE_CLUSTER_ID}/edge-nodes/${EDGE_INDICES[$i]}"

  payload=$(jq -n \
    --arg name "$name" \
    --arg dest "${LOCAL_GW_IPS[$i]}" \
    --arg src "${REMOTE_GW_IPS[$i]}" \
    --arg tunnel_ip "${NSX_TUNNEL_IPS[$i]}" \
    --arg edge_path "$edge_path" \
    '{
      resource_type: "GreTunnel",
      display_name: $name,
      destination_address: $dest,
      tunnel_address: [{
        edge_path: $edge_path,
        tunnel_interface_subnet: [{ip_addresses: [$tunnel_ip], prefix_len: 30}],
        source_address: $src
      }],
      mtu: 9000,
      tunnel_keepalive: {
        enabled: false,
        enable_keepalive_ack: true,
        keepalive_interval: 10,
        dead_time_multiplier: 3
      }
    }')

  echo "Creating GRE tunnel: ${name}"
  nsx_curl PATCH "${T0_LS_PATH}/tunnels/${name}" "$payload" | jq '{id, display_name}'
done
```

Each iteration prints the `id` and `display_name` of the tunnel.

## Step 2: Check the tunnels

```bash
nsx_session
nsx_curl GET "${T0_LS_PATH}/tunnels" \
  | jq '.results[] | {id, display_name, destination_address,
    tunnel_ip: .tunnel_address[0].tunnel_interface_subnet[0].ip_addresses[0],
    source: .tunnel_address[0].source_address}'
```

Four tunnels are listed. Each `destination_address` equals the matching `local_gateway_ip` of page 2.

## Step 3: Create the four BGP neighbors

Create the BGP neighbors after the tunnels. The neighbor's source address is the NSX inner tunnel address, and that address exists only once the tunnel exists. The neighbor address is the Transit Gateway inner address. The Transit Gateway ASN is `65521`.

```bash
nsx_session

TGW_BGP_ASN=65521

for i in "${!TUNNEL_NAMES[@]}"; do
  name="tgw-${TUNNEL_NAMES[$i]}"

  payload=$(jq -n \
    --arg name "$name" \
    --arg neighbor "${TGW_TUNNEL_IPS[$i]}" \
    --arg source "${NSX_TUNNEL_IPS[$i]}" \
    --argjson remote_asn $TGW_BGP_ASN \
    '{
      resource_type: "BgpNeighborConfig",
      display_name: $name,
      neighbor_address: $neighbor,
      remote_as_num: ($remote_asn | tostring),
      source_addresses: [$source],
      keep_alive_time: 60,
      hold_down_time: 180,
      maximum_hop_limit: 1,
      allow_as_in: false,
      route_filtering: [{enabled: true, address_family: "IPV4"}]
    }')

  echo "Creating BGP neighbor: ${name}"
  nsx_curl PATCH "${T0_LS_PATH}/bgp/neighbors/${name}" "$payload" | jq '{id, neighbor_address}'
done
```

Each iteration prints the `id` and `neighbor_address` of the neighbor.

## Step 4: Check the neighbors

```bash
nsx_curl GET "${T0_LS_PATH}/bgp/neighbors" \
  | jq '.results[] | {id, neighbor_address, remote_as_num, source_addresses}'
```

Four neighbors are listed, each with `remote_as_num` `65521`. The sessions do not establish yet: the T0 gateway firewall drops the traffic until page 4.

## Next steps

To undo this page, delete the BGP neighbors first and the GRE tunnels second, in NSX Manager or with the same API paths. Continue with [Open the T0 firewall and advertise overlay routes](04-open-the-t0-firewall-and-advertise-routes.md).
