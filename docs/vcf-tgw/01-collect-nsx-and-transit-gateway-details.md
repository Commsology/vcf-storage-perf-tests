# Collect NSX-T and Transit Gateway details for a VCF link

Set the variables, sign in to NSX Manager with a session, and read the T0 gateway, edge nodes and BGP settings that the GRE connection to Transit Gateway needs.

![Where the details in this page come from: the NSX Manager of a VCF instance and an existing Transit Gateway](../images/vcf-tgw-01-collect-details.drawio.svg)

[Download the diagram](../images/vcf-tgw-01-collect-details.drawio.svg). Bold items are what this page reads or sets; grey items are built in later pages. The numbers match the steps.

1. You set the variables for NSX Manager and the Transit Gateway (Step 1).
2. You sign in to NSX Manager with a session (Step 2).
3. You read the T0 gateway, its locale service, edge nodes, BGP settings and uplinks (Steps 3 to 8).

By the end of this tutorial you will have:

- A shell with the variables that pages 2 to 5 use.
- A working `nsx_session` and `nsx_curl` pair of helper functions.
- The T0 gateway name, edge node uplink IP addresses, BGP ASN and public uplink paths of your VCF instance.

## Terms used in this tutorial

- **VCF**: VMware Cloud Foundation. The VMware software bundle that IBM Cloud Classic deploys for you, including NSX-T.
- **NSX-T**: VMware's network virtualization software. Its Manager has the API this series calls.
- **T0 gateway**: the tier-0 gateway. It connects the NSX overlay networks to the physical network. An IBM Cloud VCF instance has a workload T0 and a service T0.
- **Locale service**: the object on a T0 gateway that holds its edge cluster, interfaces, BGP and tunnels. IBM Cloud names it `<T0 name>-SR`, not `default`.
- **Edge node**: a virtual machine that carries traffic between the overlay and the physical network. A VCF instance here has two.
- **ASN**: autonomous system number. The number that identifies a BGP speaker.
- **Transit Gateway**: the IBM Cloud service that connects VPCs and Classic networks. The series shortens it to TGW.
- **GRE**: generic routing encapsulation. A tunnel protocol that wraps packets so they cross a network that does not route them.

## Before you begin

- The IBM Cloud CLI with the `tg` and `is` plug-ins: `ibmcloud plugin install tg is`.
- `curl` and `jq` on your workstation.
- A bash shell for every page of this series. The helpers and loops do not work in zsh, the default shell on macOS.
- For the optional DNS step on page 4, the DNS Services CLI plug-in.
- A VCF instance on IBM Cloud Classic, and network access to its NSX Manager through a VPN or a direct network.
- A Transit Gateway. List yours with `ibmcloud tg gateways`.

## Step 1: Set the variables you provide

These values describe your NSX Manager, your Transit Gateway and the overlay subnet. Copy them from the IBM Cloud VCF console and the IBM Cloud portal. `NSX_PASS_URLENCODED` is the password with special characters percent-encoded, because it travels in a form body: `!` becomes `%21`, `@` becomes `%40` and `#` becomes `%23`.

```bash
NSX_MANAGER="nsx-manager.example.ibmcloud.priv"
NSX_USER="admin"
NSX_PASS_URLENCODED="password"
TGW_ID="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
TGW_ZONE="eu-de-1"
OVERLAY_SUBNET="172.16.x.0/24"
CONNECTION_PREFIX="vcf"
NSX_COOKIE="/tmp/nsx-session-$$.txt"
```

- `TGW_ZONE` is the zone for the GRE connections, for example `eu-de-1`.
- `OVERLAY_SUBNET` is the subnet of the NSX overlay segment that the VMs use. It must not overlap any subnet the Transit Gateway already reaches.
- `CONNECTION_PREFIX` starts the name of every Transit Gateway connection, for example `vcf-edge-01`.
- `NSX_COOKIE` is a session cookie file. The `$$` makes it unique to the shell.

The command sets shell variables and prints nothing.

## Step 2: Create an NSX session

NSX 4.2 and later do not support basic authentication (`-u user:pass`) for API access. Repeated failed basic authentication attempts lock the account. Use a session instead. Define two helper functions: `nsx_session` creates a session and keeps its XSRF token, and `nsx_curl` sends an authenticated call.

```bash
nsx_session() {
  XSRF=$(curl -isk -c "$NSX_COOKIE" -X POST \
    -d "j_username=${NSX_USER}&j_password=${NSX_PASS_URLENCODED}" \
    "https://${NSX_MANAGER}/api/session/create" 2>/dev/null \
    | grep -i 'x-xsrf-token' | tr -d '\r' | awk '{print $2}')
  if [[ -z "$XSRF" ]]; then
    echo "ERROR: Failed to create NSX session" >&2
    return 1
  fi
}

nsx_curl() {
  local method="$1" path="$2" data="$3"
  local args=(-sk -b "$NSX_COOKIE" -H "X-XSRF-TOKEN: $XSRF")
  args+=(-X "$method")
  [[ -n "$data" ]] && args+=(-H "Content-Type: application/json" -d "$data")
  curl "${args[@]}" "https://${NSX_MANAGER}${path}"
}
```

A session lasts about 2 to 5 minutes. Run `nsx_session` before each batch of calls. The XSRF token header must be spelled `X-XSRF-TOKEN` in capitals: the lower-case form returns HTTP 400. An empty response with HTTP code 000 means the session has expired.

Test the helpers:

```bash
nsx_session
nsx_curl GET /policy/api/v1/infra/tier-0s | jq '.results[].display_name'
```

The output lists the display names of your T0 gateways.

## Step 3: Find the workload T0 gateway

An IBM Cloud VCF instance has a workload T0 and a service T0. The GRE tunnels go on the workload T0, whose name starts with `T0-workload-`.

```bash
nsx_session
nsx_curl GET /policy/api/v1/infra/tier-0s | jq '.results[] | {id, display_name}'
```

Set the variable to the workload T0 name from the output:

```bash
T0_GATEWAY="T0-workload-YOURNAME"
```

## Step 4: Read the locale service

The locale service name on IBM Cloud VCF has the form `<T0 name>-SR`. Read it from the API and build the path that later calls use.

```bash
LOCALE_SERVICE="$(nsx_curl GET "/policy/api/v1/infra/tier-0s/${T0_GATEWAY}/locale-services" \
  | jq -r '.results[0].id')"
T0_LS_PATH="/policy/api/v1/infra/tier-0s/${T0_GATEWAY}/locale-services/${LOCALE_SERVICE}"
echo "Locale service: ${LOCALE_SERVICE}"
echo "T0 LS path:     ${T0_LS_PATH}"
```

## Step 5: Read the edge cluster and the edge uplink addresses

The locale service points at an edge cluster. Each edge node has a private uplink interface. The edge uplink IP is the outer GRE address on the NSX side of every tunnel.

```bash
EDGE_CLUSTER_ID=$(nsx_curl GET "${T0_LS_PATH}" \
  | jq -r '.edge_cluster_path' | sed 's|.*/edge-clusters/||')
echo "Edge cluster: ${EDGE_CLUSTER_ID}"

nsx_curl GET "/policy/api/v1/infra/sites/default/enforcement-points/default/edge-clusters/${EDGE_CLUSTER_ID}/edge-nodes" \
  | jq '.results[] | {display_name, member_index}'
```

The second command lists the edge nodes with their member index, 0 or 1. Now list the external interfaces of the T0 gateway:

```bash
nsx_curl GET "${T0_LS_PATH}/interfaces" \
  | jq '.results[] | select(.type == "EXTERNAL") | {id, display_name, subnets: .subnets}'
```

The private uplink interfaces have names that match `*-private-uplink-*`. Read each one's IP address from `subnets`, and set the two variables:

```bash
EDGE0_UPLINK_IP="x.x.x.x"
EDGE1_UPLINK_IP="y.y.y.y"
```

Note the subnet of these uplinks. Page 2 requires that the Transit Gateway outer addresses do not overlap it.

## Step 6: Read the BGP ASN of the T0 gateway

The Transit Gateway needs your NSX ASN as the remote BGP ASN of each tunnel.

```bash
nsx_curl GET "${T0_LS_PATH}/bgp" | jq '{enabled, local_as_num, ecmp}'
BGP_LOCAL_ASN="$(nsx_curl GET "${T0_LS_PATH}/bgp" | jq -r '.local_as_num')"
echo "BGP local ASN: ${BGP_LOCAL_ASN}"
```

## Step 7: Read the T0 management plane ID

NSX has two APIs. The policy API names the T0 gateway by its display name. The management plane API, which reports BGP session status, names it by a UUID. Read the UUID after a fresh session.

```bash
nsx_session
T0_MGMT_PLANE_ID="$(nsx_curl GET /api/v1/logical-routers?router_type=TIER0 \
  | jq -r ".results[] | select(.display_name == \"${T0_GATEWAY}\") | .id")"
echo "T0 mgmt plane ID: ${T0_MGMT_PLANE_ID}"
```

## Step 8: Read the public uplink interface paths

The gateway firewall policy in page 4 is scoped to the public uplinks. Collect their paths now.

```bash
PUBLIC_UPLINK_PATHS=($(nsx_curl GET "${T0_LS_PATH}/interfaces" \
  | jq -r '.results[] | select(.display_name | test("public")) | .path'))
echo "Public uplinks: ${PUBLIC_UPLINK_PATHS[*]}"
```

## Step 9: Print the discovered values

Print everything to confirm that no value is empty.

```bash
cat <<EOT
T0 Gateway:       ${T0_GATEWAY}
Locale Service:   ${LOCALE_SERVICE}
Edge Cluster:     ${EDGE_CLUSTER_ID}
Edge 0 Uplink:    ${EDGE0_UPLINK_IP}
Edge 1 Uplink:    ${EDGE1_UPLINK_IP}
BGP Local ASN:    ${BGP_LOCAL_ASN}
T0 Mgmt Plane ID: ${T0_MGMT_PLANE_ID}
Public Uplinks:   ${PUBLIC_UPLINK_PATHS[*]}
EOT
```

Every line shows a value. Pages 2 to 5 use the same shell. If you open a new shell, repeat Steps 1 and 2 and set the discovered values again.

## Next steps

This page created nothing in NSX or IBM Cloud, so there is nothing to clean up. Continue with [Create GRE connections on a Transit Gateway](02-create-gre-connections-on-transit-gateway.md).
