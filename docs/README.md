# Connect VCF on IBM Cloud Classic to Transit Gateway

Connect the NSX-T edges of a VCF instance on IBM Cloud Classic to Transit Gateway with redundant GRE tunnels and BGP, so overlay VMs reach VPCs and VPN clients.

![The finished link: overlay segments behind a T1 and T0 gateway, two edge nodes, four GRE tunnels with BGP, and a Transit Gateway that reaches VPCs and a VPN server](images/vcf-tgw-00-overview.drawio.svg)

[Download the diagram](images/vcf-tgw-00-overview.drawio.svg). Bold items are what the series builds; grey items exist already. The numbers match the pages in the table.

## Terms used in this section

- **VCF**: VMware Cloud Foundation. IBM Cloud Classic deploys it with NSX-T.
- **Transit Gateway**: the IBM Cloud service that connects VPCs and Classic networks.
- **GRE**: generic routing encapsulation, a tunnel protocol.
- **BGP**: border gateway protocol, which the T0 gateway and the Transit Gateway use to exchange routes.

## Reading order

| Page | What it does |
|---|---|
| 1. [Collect NSX-T and Transit Gateway details for a VCF link](vcf-tgw/01-collect-nsx-and-transit-gateway-details.md) | Sets variables, signs in to NSX Manager and reads the T0 topology |
| 2. [Create GRE connections on an IBM Cloud Transit Gateway](vcf-tgw/02-create-gre-connections-on-transit-gateway.md) | Plans addresses and creates two redundant GRE connections |
| 3. [Create GRE tunnels and BGP neighbors in NSX-T for VCF](vcf-tgw/03-create-gre-tunnels-and-bgp-neighbors-in-nsx.md) | Builds the NSX end of the four tunnels and the BGP neighbors |
| 4. [Open the VCF T0 firewall and advertise overlay routes](vcf-tgw/04-open-the-t0-firewall-and-advertise-routes.md) | Allows GRE and BGP, advertises the overlay subnet, adds VPN and DNS options |
| 5. [Verify BGP sessions and fix a stuck VCF Transit Gateway link](vcf-tgw/05-verify-bgp-and-fix-a-stuck-connection.md) | Checks the sessions, fixes a session stuck in Connect, deletes the link |
| 6. [NSX-T and Transit Gateway GRE and BGP field mapping](vcf-tgw/06-gre-and-bgp-field-mapping.md) | Reference for field names and API calls |

Table 1. The pages of the VCF to Transit Gateway series.

The storage benchmark tool in this repository is described in the [project README](../README.md).
