# Verify BGP sessions and fix a stuck VCF Transit Gateway link

Check that all four BGP sessions are established, confirm the overlay route reaches the Transit Gateway, fix a session stuck in Connect, and delete the link.

![Where to look when a BGP session between the NSX T0 gateway and the Transit Gateway does not establish: firewall, outer address, tunnel, connection status](../images/vcf-tgw-05-verify-fix.drawio.svg)

[Download the diagram](../images/vcf-tgw-05-verify-fix.drawio.svg). Bold items are the checks this page runs; grey items were built in earlier pages. The numbers match the steps.

1. You read the BGP session state (Step 1) and the Transit Gateway routes (Step 2).
2. You check each part of a session that is stuck in `Connect` (Steps 3 to 7).
3. You delete the link (Steps 8 and 9).

By the end of this tutorial you will have:

- Four sessions in state `ESTABLISHED`, or the check that finds why not.
- A way to remove the Transit Gateway connections and NSX objects in the right order.

## Terms used in this tutorial

- **BGP session states**: `Connect` means the T0 gateway is trying to open a TCP connection to the peer. `ESTABLISHED` means the peers exchange routes.
- **Route report**: the Transit Gateway's list of the routes it learned and from which connection.

## Before you begin

Finish [Open the VCF T0 firewall and advertise overlay routes](04-open-the-t0-firewall-and-advertise-routes.md) in the same shell.

## Step 1: Read the BGP session state

The management plane API reports session status. It needs `?source=realtime`: without it the error is `Required data source parameter source=realtime is missing.`

```bash
nsx_session
nsx_curl GET "/api/v1/logical-routers/${T0_MGMT_PLANE_ID}/routing/bgp/neighbors/status?source=realtime" \
  | jq '.results[] | {
    neighbor: .neighbor_address,
    state: .connection_state,
    in_prefix: .total_in_prefix_count,
    out_prefix: .total_out_prefix_count,
    edge: .transport_node.target_display_name}'
```

All four neighbors show `state: "ESTABLISHED"`.

## Step 2: Check the Transit Gateway route report

The route report is the Transit Gateway's list of the routes it learned and from which connection. Create a report, then search it for the overlay subnet:

```bash
ibmcloud tg route-report-create "${TGW_ID}" --output json
ibmcloud tg route-reports "${TGW_ID}" --output json | grep -F "${OVERLAY_SUBNET}"
```

The search prints the lines of the report that name the overlay subnet. If it prints nothing, the Transit Gateway did not learn the route: check that page 4 Step 1 enabled route redistribution, and that the sessions in Step 1 are `ESTABLISHED`.

## Step 3: Check the T0 gateway firewall

A missing allow policy is the most common cause of a session stuck in `Connect`. List the policies.

```bash
nsx_session
nsx_curl GET /policy/api/v1/infra/domains/default/gateway-policies \
  | jq '.results[] | {id, display_name, category, sequence_number}'
```

`Allow_Private` is in `LocalGatewayRules` with a sequence number lower than 99. If it is missing, create it with Step 3 of the previous page.

## Step 4: Check the outer address of each tunnel

A non-routable `local_gateway_ip` and a firewall that drops traffic produce the same symptom, so fix both.

```bash
ibmcloud tg connections "${TGW_ID}" --output json \
  | jq ".[] | select(.name | startswith(\"${CONNECTION_PREFIX}\")) |
    {name, tunnels: [.tunnels[] | {name, local_gateway_ip, status}]}"
```

Each `local_gateway_ip` is a `10.x.x.x` address from the routable range of the Transit Gateway. Work through these questions in order:

1. Is it in `10.0.0.0/8`? The Classic backbone carries only that range.
2. Does it overlap the edge uplink subnet? Choose an address from a different subnet, because NSX rejects an overlapping destination.
3. Is it from the same subnet as other working GRE connections on the Transit Gateway? Not every `10.x.x.x` subnet is routed to the Transit Gateway infrastructure.

## Step 5: Check the GRE tunnels

```bash
nsx_session
nsx_curl GET "${T0_LS_PATH}/tunnels" \
  | jq '.results[] | {id, destination_address}'
```

Each `destination_address` matches the `local_gateway_ip` of the corresponding tunnel in the Transit Gateway.

## Step 6: Read the message counters

```bash
nsx_curl GET "/api/v1/logical-routers/${T0_MGMT_PLANE_ID}/routing/bgp/neighbors/status?source=realtime" \
  | jq '.results[] | {neighbor: .neighbor_address, state: .connection_state,
      messages_sent: .messages_sent, messages_received: .messages_received}'
```

If `messages_sent` and `messages_received` are both 0, something blocks the traffic, most likely the firewall.

## Step 7: Check the connection status

```bash
ibmcloud tg connections "${TGW_ID}" --output json \
  | jq ".[] | select(.name | startswith(\"${CONNECTION_PREFIX}\")) | {name, id, status}"
```

The status of each connection is `attached`.

## Step 8: Fix NSX sign-in errors

| Symptom | Cause | Fix |
|---|---|---|
| HTTP 403 | Basic authentication used | Use `nsx_session` and `nsx_curl` |
| Account locked | Too many basic authentication attempts | Wait for the lockout to end or unlock the account in NSX Manager |
| HTTP 400 | Lower-case `x-xsrf-token` header | Use `X-XSRF-TOKEN` |
| HTTP 000, empty response | Session expired | Run `nsx_session` again |
| Password rejected | Special characters not encoded | Encode `!` as `%21` and `@` as `%40` |

## Step 9: Delete the link

Delete in reverse order of creation. Start with the BGP neighbors, then the GRE tunnels, in NSX Manager or with an HTTP `DELETE` on the paths that page 3 used to create them (`${T0_LS_PATH}/bgp/neighbors/<name>` and `${T0_LS_PATH}/tunnels/<name>`). Then delete the Transit Gateway connections. Deletion takes about 2 minutes to finish. Creating a connection with the same name before it ends returns `A connection with the same name already exists`, so poll until the connections are gone. The commands use the `CONN_IDS` list from Step 4 of page 2; in a new shell, set it again with that command first.

```bash
for conn_id in "${CONN_IDS[@]}"; do
  ibmcloud tg connection-delete "${TGW_ID}" "${conn_id}" --force
done

while ibmcloud tg connections "${TGW_ID}" --output json 2>/dev/null \
  | jq -e ".[] | select(.name | startswith(\"${CONNECTION_PREFIX}\"))" >/dev/null 2>&1; do
  echo "Still deleting..."; sleep 15
done
echo "Connections deleted"
```

The loop ends with `Connections deleted`. Check in NSX Manager that no BGP neighbor or tunnel with the names from page 3 remains. The `Allow_Private` policy, the VPN server route and the DNS forwarding rule stay until you delete them; keep the policy if other connections use it.

## Next steps

Look up the field names in [GRE and BGP field mapping between NSX-T and Transit Gateway](06-gre-and-bgp-field-mapping.md).
