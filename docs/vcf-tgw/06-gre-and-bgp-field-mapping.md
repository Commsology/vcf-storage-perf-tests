# NSX-T and Transit Gateway GRE and BGP field mapping

Look up which NSX-T field matches which Transit Gateway field for a GRE tunnel and a BGP neighbor, and which NSX API calls the series uses.

![Which address and ASN fields on the NSX T0 gateway and the Transit Gateway describe the same tunnel end](../images/vcf-tgw-06-field-mapping.drawio.svg)

[Download the diagram](../images/vcf-tgw-06-field-mapping.drawio.svg). Both ends of one tunnel are bold; the numbers match the rows of the first table.

## Terms used in this page

- **Locale-service path**: `/policy/api/v1/infra/tier-0s/<T0 name>/locale-services/<locale service>`. In the API table it is written `{locale-service-path}`.
- **Management plane ID**: the UUID that the NSX management plane API uses for the T0 gateway.

## GRE tunnel fields

Table 1. GRE tunnel fields in NSX-T and Transit Gateway.

| NSX field | Transit Gateway field | Description |
|---|---|---|
| `destination_address` | `local_gateway_ip` | Outer GRE destination on the NSX side, outer source on the Transit Gateway side |
| `source_address` | `remote_gateway_ip` | Outer GRE source on the NSX side: the edge private uplink IP |
| `tunnel_interface_subnet.ip_addresses[0]` | `remote_tunnel_ip` | Inner tunnel IP on the NSX side |
| BGP `neighbor_address` | `local_tunnel_ip` | Inner tunnel IP on the Transit Gateway side |
| `edge_path` | none | Pins the tunnel to one edge node |

## BGP neighbor fields

Table 2. BGP neighbor fields in NSX-T and Transit Gateway.

| NSX field | Transit Gateway field | Description |
|---|---|---|
| `neighbor_address` | `local_tunnel_ip` | The Transit Gateway inner tunnel IP, which is the BGP peer |
| `source_addresses[0]` | `remote_tunnel_ip` | The NSX inner tunnel IP, which is your side |
| `remote_as_num` | `local_bgp_asn` | Always `65521` for the Transit Gateway |
| local ASN of the BGP configuration | `remote_bgp_asn` | Your NSX BGP ASN |

## NSX API calls used in the series

Table 3. NSX API calls.

| Purpose | Method | Path |
|---|---|---|
| T0 gateways | GET | `/policy/api/v1/infra/tier-0s` |
| Locale services | GET | `/policy/api/v1/infra/tier-0s/{t0}/locale-services` |
| Uplink interfaces | GET | `{locale-service-path}/interfaces` |
| BGP configuration | GET | `{locale-service-path}/bgp` |
| Edge cluster nodes | GET | `/policy/api/v1/infra/sites/default/enforcement-points/default/edge-clusters/{id}/edge-nodes` |
| GRE tunnels | PATCH | `{locale-service-path}/tunnels/{id}` |
| BGP neighbors | PATCH | `{locale-service-path}/bgp/neighbors/{id}` |
| Route redistribution | PATCH | `{locale-service-path}` |
| Gateway firewall | PATCH | `/policy/api/v1/infra/domains/default/gateway-policies/{id}` |
| BGP status | GET | `/api/v1/logical-routers/{mgmt-id}/routing/bgp/neighbors/status?source=realtime` |
| T0 management plane IDs | GET | `/api/v1/logical-routers?router_type=TIER0` |

## Next steps

Return to the series start, [Connect VCF on IBM Cloud Classic to Transit Gateway](../README.md).
