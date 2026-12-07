# Open the VCF T0 firewall and advertise overlay routes

Allow GRE and BGP through the T0 gateway firewall, advertise the overlay subnet to Transit Gateway, and add an optional VPN route and DNS forwarding rule.

![The T0 gateway with its firewall allow policy and route redistribution, advertising the overlay subnet to the Transit Gateway; the VPN server and DNS resolver are optional](../images/vcf-tgw-04-firewall-routes.drawio.svg)

[Download the diagram](../images/vcf-tgw-04-firewall-routes.drawio.svg). Bold items are created in this page; grey items come from earlier pages. The numbers match the steps.

1. You advertise the overlay subnet to BGP (Step 1).
2. You add a firewall policy that allows GRE and BGP (Steps 2 and 3).
3. You optionally add the VPN server route and the DNS forwarding rule (Steps 4 and 5).

By the end of this tutorial you will have:

- Route redistribution of `TIER1_CONNECTED` routes into BGP.
- A gateway firewall policy, `Allow_Private`, in front of the drop-all policy.
- Optionally, a VPN server route and a DNS forwarding rule for the overlay subnet and zone.

## Terms used in this tutorial

- **Route redistribution**: copying routes from one source into BGP. `TIER1_CONNECTED` routes are the subnets of the overlay segments behind the T1 gateway.
- **Gateway firewall category**: NSX evaluates gateway firewall rules by category, and the first match wins. The order is Emergency, SystemRules, SharedPreRules, LocalGatewayRules, AutoServiceRules, Default.
- **Sequence number**: the position of a policy inside its category. A lower number is evaluated first.
- **VPN server route**: a route on an IBM Cloud VPN server that sends client traffic for a subnet into the VPC.
- **Forwarding rule**: a rule on an IBM Cloud DNS custom resolver that sends queries for one zone to a named DNS server.

## Before you begin

Finish [Create GRE tunnels and BGP neighbors in NSX-T for VCF](03-create-gre-tunnels-and-bgp-neighbors-in-nsx.md) in the same shell. This page uses `PUBLIC_UPLINK_PATHS` and `OVERLAY_SUBNET` from page 1.

## Step 1: Advertise the overlay subnets to the Transit Gateway

Enable redistribution of `TIER1_CONNECTED` routes to BGP on the locale service. Without it the overlay subnet, for example `${OVERLAY_SUBNET}`, is not advertised.

```bash
nsx_session
nsx_curl PATCH "${T0_LS_PATH}" '{
  "route_redistribution_config": {
    "bgp_enabled": true,
    "redistribution_rules": [{
      "name": "T1-routes",
      "route_redistribution_types": ["TIER1_CONNECTED"],
      "destinations": ["BGP"]
    }]
  }
}'
nsx_curl GET "${T0_LS_PATH}" | jq '.route_redistribution_config'
```

The second command shows `bgp_enabled` as `true` and the `TIER1_CONNECTED` rule.

## Step 2: Read the existing gateway firewall policies

IBM Cloud VCF deploys a policy named `Wkld_Drop_All_Policy_T0` on the T0 workload gateway. It sits in `LocalGatewayRules` at sequence 99 and drops all traffic. The `Default` allow-all rule, sequence 100, is never reached. GRE and BGP packets are dropped silently, and the BGP sessions stay in `Connect`. List the policies:

```bash
nsx_session
nsx_curl GET /policy/api/v1/infra/domains/default/gateway-policies \
  | jq '.results[] | {id, display_name, category, sequence_number}'
```

If only `Wkld_Drop_All_Policy_T0` is in `LocalGatewayRules`, create the allow policy in Step 3.

## Step 3: Create the Allow_Private policy

The policy goes in `LocalGatewayRules` at sequence 49, so it is evaluated before the drop-all policy at 99. It has two rules. `Internet` applies on the public uplinks and lets private source ranges reach any destination. `RFC1918` applies on the whole T0 gateway and lets private source ranges reach private ranges and the IBM service ranges `161.26.0.0/16` and `166.9.0.0/16`. Scope is set on each rule. A policy-level scope returns the error `The policy level scope is not supported for this type of policy.`

```bash
nsx_session

SCOPE_JSON=$(printf '%s\n' "${PUBLIC_UPLINK_PATHS[@]}" | jq -R . | jq -s .)

FW_PAYLOAD=$(jq -n \
  --arg t0 "/infra/tier-0s/${T0_GATEWAY}" \
  --argjson scope "$SCOPE_JSON" \
  '{
    resource_type: "GatewayPolicy",
    display_name: "Allow_Private",
    category: "LocalGatewayRules",
    sequence_number: 49,
    stateful: true,
    tcp_strict: true,
    locked: false,
    rules: [
      {
        id: "Internet",
        display_name: "Internet",
        action: "ALLOW",
        sequence_number: 5,
        source_groups: ["192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12"],
        destination_groups: ["ANY"],
        services: ["ANY"],
        profiles: ["ANY"],
        scope: $scope,
        direction: "IN_OUT",
        ip_protocol: "IPV4_IPV6",
        logged: false,
        disabled: false
      },
      {
        id: "RFC1918",
        display_name: "RFC1918",
        action: "ALLOW",
        sequence_number: 10,
        source_groups: ["192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12"],
        destination_groups: [
          "192.168.0.0/16", "161.26.0.0/16", "10.0.0.0/8",
          "166.9.0.0/16", "172.16.0.0/12"
        ],
        services: ["ANY"],
        profiles: ["ANY"],
        scope: [$t0],
        direction: "IN_OUT",
        ip_protocol: "IPV4_IPV6",
        logged: false,
        disabled: false
      }
    ]
  }')

nsx_curl PATCH /policy/api/v1/infra/domains/default/gateway-policies/Allow_Private "$FW_PAYLOAD"
```

The BGP sessions change from `Connect` to `Established` within about 30 seconds of creating this policy. Page 5 shows how to check them.

## Step 4: Add a VPN server route (optional)

If VPN clients on an IBM Cloud VPN server must reach the overlay subnet, add a route on the VPN server. Set `VPN_SERVER_ID` to the ID of your VPN server first. The `translate` action sends the client traffic into the VPC, where the Transit Gateway carries it on.

```bash
ibmcloud is vpn-server-route-create \
  "${VPN_SERVER_ID}" \
  --destination "${OVERLAY_SUBNET}" \
  --action translate \
  --name "${CONNECTION_PREFIX}-overlay-route"
```

Check that the route status in the output is `stable`.

## Step 5: Forward DNS for the VCF zone (optional)

If your VCF instance uses a private DNS zone, for example `myvcf.ibmcloud.priv`, and clients in the VPC must resolve it, add a forwarding rule to the custom resolver. Set `DNS_RESOLVER_ID` to the resolver ID, `DNS_ZONE` to the zone, `DNS_SERVER_IP` to the IP address of the DNS server for that zone, and `DNS_INSTANCE` to the name of the DNS Services instance.

```bash
ibmcloud dns custom-resolver-forwarding-rule-create \
  "${DNS_RESOLVER_ID}" \
  --type zone \
  --match "${DNS_ZONE}" \
  --dns-svcs "${DNS_SERVER_IP}" \
  --description "VCF DNS forwarding" \
  -i "${DNS_INSTANCE}"
```

The first lookup of a name in the zone can return `NXDOMAIN` for about 10 seconds after the rule is created. A second lookup resolves.

## Next steps

To undo this page, delete the `Allow_Private` policy, the VPN server route and the forwarding rule, as described in [Verify BGP sessions and fix a stuck connection](05-verify-bgp-and-fix-a-stuck-connection.md). Continue with that page to check the sessions.
