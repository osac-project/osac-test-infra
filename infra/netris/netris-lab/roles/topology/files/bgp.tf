###################################################################################################
#  NETRIS Terraform Module for 2-tier Nvidia Spectrum-X switch-fabric for GPU cluster use case    #
#  Version: 1.9.1                                                                                 #
###################################################################################################


resource "netris_allocation" "public-nat-allocation" {
  name                            = "Public NAT Allocation"
  prefix                          = var.pnap_ipam_public.netris_cloudsim_nat_cidr
  tenantid                        = data.netris_tenant.admin.id
}

resource "netris_subnet" "nat-pool" {
  name                            = "NAT pool"
  prefix                          = var.pnap_ipam_public.netris_cloudsim_nat_cidr
  tenantid                        = data.netris_tenant.admin.id
  purpose                         = "nat"
  siteids                         = [netris_site.site1.id]
  depends_on                      = [netris_allocation.public-nat-allocation]
}

resource "netris_allocation" "public-l4lb-allocation" {
  name                            = "Public L4LB Allocation"
  prefix                          = var.pnap_ipam_public.netris_cloudsim_l4lb_cidr
  tenantid                        = data.netris_tenant.admin.id
}

resource "netris_subnet" "l4lb-pool" {
  name                            = "L4LB pool"
  prefix                          = var.pnap_ipam_public.netris_cloudsim_l4lb_cidr
  tenantid                        = data.netris_tenant.admin.id
  purpose                         = "load-balancer"
  siteids                         = [netris_site.site1.id]
  depends_on                      = [netris_allocation.public-l4lb-allocation]
}

# One ISP port, VLAN and /30 per softgate: 10.10.0.0/30, 10.10.0.4/30, ...
data "netris_network_interface" "upstream" {
  count                           = var.north-south-fabric.softgate-count
  name                            = "swp51s${count.index}@ns-leaf-0"
  depends_on                      = [netris_switch.north-south-leaf]
}

resource "netris_bgp" "upstream" {
  count                           = var.north-south-fabric.softgate-count
  name                            = "upstream${count.index + 1}"
  siteid                          = netris_site.site1.id
  hardware                        = "ns-softgate-${count.index}"
  neighboras                      = 65401
  portid                          = data.netris_network_interface.upstream[count.index].id
  vlanid                          = 10 + count.index
  untagged                        = true
  localip                         = "10.10.0.${4 * count.index + 1}/30"
  remoteip                        = "10.10.0.${4 * count.index + 2}/30"
  prefixlistinbound               = null
  prefixlistoutbound              = var.north-south-fabric.bgp-prefix-list-outbound != "" ? [var.north-south-fabric.bgp-prefix-list-outbound] : null
  sendbgpcommunity                = null
  depends_on                      = [netris_softgate.north-south-softgate]
}

# Labs deployed before the sessions had a count keep theirs.
moved {
  from = netris_bgp.upstream1
  to   = netris_bgp.upstream[0]
}

moved {
  from = netris_bgp.upstream2
  to   = netris_bgp.upstream[1]
}

moved {
  from = netris_bgp.upstream3
  to   = netris_bgp.upstream[2]
}

moved {
  from = netris_bgp.upstream4
  to   = netris_bgp.upstream[3]
}
